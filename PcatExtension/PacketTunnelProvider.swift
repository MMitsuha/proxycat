import Foundation
import Library
#if os(iOS)
import WidgetKit
#endif
// NetworkExtension predates Swift concurrency annotations;
// @preconcurrency demotes the resulting Sendable diagnostics on
// override signatures to warnings.
@preconcurrency import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "PTP")

    private struct LoggedStartError: Error {
        let underlying: Error
    }

    #if os(iOS)
    private let activity = TunnelActivityPublisher()
    #endif
    private let lifecycle = TunnelLifecycle()
    private var pump: PacketFlowPump?
    private var approvalWatch: Task<Void, Never>?
    private var memoryObserverToken: UUID?
    private let pathMonitor = NetworkPathMonitor(logger: PacketTunnelProvider.logger)

    // MARK: - Lifecycle

    override func startTunnel(options _: [String: NSObject]?) async throws {
        do {
            try await lifecycle.start { [self] session in
                startProxyCatLogFile()
                do {
                    try await startTunnelImpl(session)
                    #if os(iOS)
                    if #available(iOS 18.0, *) {
                        try await session.step { await activity.start { Self.reloadWidgets() } }
                    }
                    #endif
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Persist startup failures before lifecycle.start runs
                    // cleanup and closes ProxyCatLogPersistence.
                    recordStartFailure(error)
                    throw LoggedStartError(underlying: error)
                }
            } cleanup: { [self] in
                await tearDownTunnelResources()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let logged as LoggedStartError {
            throw logged.underlying
        } catch {
            recordStartFailure(error)
            throw error
        }
    }

    private func recordStartFailure(_ error: Error) {
        NetworkEventStore.shared.record(.tunnelStartFailed)
        Self.logger.error("startTunnel failed: \(error.localizedDescription)")
    }

    #if os(iOS)
    @available(iOS 18.0, *)
    private static func reloadWidgets() {
        ControlCenter.shared.reloadControls(ofKind: TunnelActivity.controlKind)
        WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
    }
    #endif

    private func startTunnelImpl(_ session: TunnelLifecycle.Session) async throws {
        Self.logger.info("startTunnel")

        startMemoryMonitor()
        let settings = RuntimeSettings.loadSnapshot(at: FilePath.runtimeSettingsFilePath)
        try await session.step {
            _ = try await Task.detached(priority: .userInitiated) {
                try FilePath.prepareCaptureDirectory()
                return BundledAssets.installIfNeeded(includeExternalUI: !settings.disableExternalController)
            }.value
        }
        #if os(macOS)
        try await session.step { try await pathMonitor.startAndWaitForPath() }
        #endif

        // Resolve providers before the system changes its default routes. The
        // same immutable candidate supplies both the NE settings and lwIP.
        let plan = try await session.step {
            try await Task.detached(priority: .userInitiated) { try CoreBridge.prepare() }.value
        }
        try await session.step {
            #if os(macOS)
            try pathMonitor.requireUplink()
            #endif
            try await configureNetworkSettings(plan)
            #if os(macOS)
            pathMonitor.beginStartupSettleWindow()
            #endif
        }
        try await session.step {
            let pump = PacketFlowPump(packetFlow, session: session)
            self.pump = pump
            try pump.start()
        }
        try await session.step {
            TrafficAnalysisCollector.start()
            // If the host is suspended during revocation, do not leave an
            // obsolete policy active indefinitely. Reload owns the same lock.
            approvalWatch = Task.detached(priority: .utility) { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    guard CoreBridge.approvalsAreCurrent() else {
                        guard !Task.isCancelled, session.ifActive({}) else { return }
                        self?.revokeTunnelForOutdatedApprovals(session: session)
                        return
                    }
                }
            }
            #if os(iOS)
            pathMonitor.start()
            #endif
        }
        Self.logger.info("meow-rs packet flow started")
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        Self.logger.info("stopTunnel reason=\(reason.rawValue)")
        await lifecycle.stop()
    }

    /// Provider-initiated `cancelTunnelWithError` does not invoke `stopTunnel`.
    /// Run teardown from a separate detached task so `tearDownTunnelResources()`
    /// can join `approvalWatch` without deadlocking on itself.
    private func revokeTunnelForOutdatedApprovals(session: TunnelLifecycle.Session) {
        Task.detached(priority: .utility) { [weak self] in
            guard let self, session.ifActive({}) else { return }
            Self.logger.warning("Core approvals changed; tearing down tunnel")
            await self.lifecycle.stop()
            self.cancelTunnelWithError(URLError(.cancelled))
        }
    }

    /// Single teardown path shared by `stopTunnel` and a failed
    /// `startTunnel`. Every step is idempotent, so calling it after a
    /// partial start is safe.
    private func tearDownTunnelResources() async {
        // The lifecycle has already revoked the packet gate and joined startup.
        let watch = approvalWatch
        approvalWatch = nil
        watch?.cancel()
        await watch?.value
        pump?.stop()
        pump = nil
        TrafficAnalysisCollector.stop()
        pathMonitor.stop()
        await Task.detached { CoreBridge.stop() }.value
        #if os(iOS)
        if #available(iOS 18.0, *) {
            await activity.stop()
            Self.reloadWidgets()
        }
        #endif
        if let token = memoryObserverToken {
            MemoryMonitor.shared.remove(token)
            memoryObserverToken = nil
        }
        MemoryMonitor.shared.stop()
        ProxyCatLogPersistence.shared.stop()
    }

    override func wake() {
        pathMonitor.handleWake()
    }

    private func startProxyCatLogFile() {
        do {
            let logPath = try ProxyCatLogPersistence.shared.start(directory: FilePath.logsDirectory)
            Self.logger.info("proxycat session log = \(logPath)")
        } catch {
            Self.logger.warning("could not open proxycat session log: \(error.localizedDescription)")
        }
    }

    private func configureNetworkSettings(_ plan: TunnelNetworkPlan) async throws {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        // Host masks in scoped mode avoid installing connected subnet routes.
        if !plan.ipv4.isEmpty {
            let ipv4 = NEIPv4Settings(
                addresses: [AppConfiguration.tunnelIPv4Address],
                subnetMasks: [plan.scoped ? "255.255.255.255" : AppConfiguration.tunnelIPv4SubnetMask]
            )
            ipv4.includedRoutes = plan.ipv4.map { NEIPv4Route(destinationAddress: $0.address, subnetMask: $0.mask) }
            if plan.hideBadge {
                ipv4.excludedRoutes = [
                    NEIPv4Route(
                        destinationAddress: AppConfiguration.tunnelIPv4HideVPNSubnet,
                        subnetMask: AppConfiguration.tunnelIPv4HideVPNMask
                    ),
                ]
            }
            settings.ipv4Settings = ipv4
        }
        if !plan.ipv6.isEmpty {
            let ipv6 = NEIPv6Settings(
                addresses: [AppConfiguration.tunnelIPv6Address],
                networkPrefixLengths: [plan.scoped ? 128 : 64]
            )
            ipv6.includedRoutes = plan.ipv6.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.bits))
            }
            if plan.hideBadge {
                ipv6.excludedRoutes = [
                    NEIPv6Route(
                        destinationAddress: AppConfiguration.tunnelIPv6HideVPNPrefix,
                        networkPrefixLength: NSNumber(value: AppConfiguration.tunnelIPv6HideVPNPrefixLength)
                    ),
                ]
            }
            settings.ipv6Settings = ipv6
        }
        if plan.installDns && !plan.scoped {
            let dns = NEDNSSettings(servers: [AppConfiguration.tunnelIPv4DNS, AppConfiguration.tunnelIPv6DNS])
            dns.matchDomains = [""]
            settings.dnsSettings = dns
        }
        settings.mtu = NSNumber(value: CoreBridge.tunnelMTU)

        try await setTunnelNetworkSettings(settings)
    }

    // MARK: - Memory pressure

    private func startMemoryMonitor() {
        if let token = memoryObserverToken {
            MemoryMonitor.shared.remove(token)
        }
        memoryObserverToken = MemoryMonitor.shared.observe { [weak self] snapshot in
            self?.handleMemoryPressure(snapshot)
        }
        MemoryMonitor.shared.start()
    }

    private func handleMemoryPressure(_ snapshot: MemoryMonitor.Snapshot) {
        guard snapshot.pressure != .normal else { return }
        Self.logger.warning("memory pressure=\(snapshot.pressure.description) \(snapshot.logFields)")
        CoreBridge.notifyMemoryPressure()
    }
}
