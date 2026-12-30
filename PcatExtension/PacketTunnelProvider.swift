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

    #if os(iOS)
    private let activity = TunnelActivityPublisher()
    #endif
    private var pump: PacketFlowPump?
    private var memoryObserverToken: UUID?
    private lazy var pathMonitor = NetworkPathMonitor(logger: Self.logger)

    // MARK: - Lifecycle

    override func startTunnel(options _: [String: NSObject]?) async throws {
        startProxyCatLogFile()
        do {
            try await startTunnelImpl()
            #if os(iOS)
            if #available(iOS 18.0, *) {
                await activity.start { Self.reloadWidgets() }
            }
            #endif
        } catch {
            NetworkEventStore.shared.record(.tunnelStartFailed)
            Self.logger.error("startTunnel failed: \(error.localizedDescription)")
            await tearDownTunnelResources()
            throw error
        }
    }

    #if os(iOS)
    @available(iOS 18.0, *)
    private static func reloadWidgets() {
        ControlCenter.shared.reloadControls(ofKind: TunnelActivity.controlKind)
        WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
    }
    #endif

    private func startTunnelImpl() async throws {
        Self.logger.info("startTunnel")

        startMemoryMonitor()
        let settings = RuntimeSettings.loadSnapshot(at: FilePath.runtimeSettingsFilePath)
        _ = await Task.detached(priority: .userInitiated) {
            BundledAssets.installIfNeeded(includeExternalUI: !settings.disableExternalController)
        }.value
        #if os(macOS)
        await pathMonitor.startAndWaitForPath()
        #endif

        // Resolve providers before the system changes its default routes. The
        // same immutable candidate supplies both the NE settings and lwIP.
        let plan = try await Task.detached(priority: .userInitiated) { try CoreBridge.prepare() }.value
        try Task.checkCancellation()
        try await configureNetworkSettings(plan)
        try Task.checkCancellation()
        let pump = PacketFlowPump(packetFlow)
        try pump.start()
        self.pump = pump
        TrafficAnalysisCollector.start()
        #if os(iOS)
        pathMonitor.start()
        #endif
        Self.logger.info("meow-rs packet flow started")
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        Self.logger.info("stopTunnel reason=\(reason.rawValue)")
        await tearDownTunnelResources()
    }

    /// Single teardown path shared by `stopTunnel` and a failed
    /// `startTunnel`. Every step is idempotent, so calling it after a
    /// partial start is safe.
    private func tearDownTunnelResources() async {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            await activity.stop()
            Self.reloadWidgets()
        }
        #endif
        TrafficAnalysisCollector.stop()
        pathMonitor.stop()
        pump?.stop()
        pump = nil
        await Task.detached { CoreBridge.stop() }.value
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
                ipv4.excludedRoutes = [NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "255.255.255.254")]
            }
            settings.ipv4Settings = ipv4
        }
        if !plan.ipv6.isEmpty {
            let ipv6 = NEIPv6Settings(addresses: ["fd00:7f::1"], networkPrefixLengths: [plan.scoped ? 128 : 64])
            ipv6.includedRoutes = plan.ipv6.map {
                NEIPv6Route(destinationAddress: $0.address, networkPrefixLength: NSNumber(value: $0.bits))
            }
            if plan.hideBadge {
                ipv6.excludedRoutes = [NEIPv6Route(destinationAddress: "::", networkPrefixLength: 127)]
            }
            settings.ipv6Settings = ipv6
        }
        if !plan.scoped {
            let dns = NEDNSSettings(servers: ["198.18.0.2", "fd00:7f::2"])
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
