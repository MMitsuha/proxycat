import Foundation
import Library
#if os(iOS)
import WidgetKit
#endif
// NetworkExtension predates Swift concurrency annotations;
// @preconcurrency demotes the resulting Sendable diagnostics on
// override signatures to warnings.
@preconcurrency import NetworkExtension

/// Network Extension entry point. Intentionally a thin shim — the Go
/// core owns all runtime state (YAML, settings, controller config),
/// and we only configure paths once and trigger lifecycle events. A
/// setting toggled in the host UI propagates by writing
/// runtime_settings.json and asking the command server to refresh the
/// recording level or reload the active profile.
final class PacketTunnelProvider: NEPacketTunnelProvider {
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "PTP")

    #if os(iOS)
    private var activityHandle: FileHandle?
    #endif
    private var memoryObserverToken: UUID?
    private lazy var pathMonitor = NetworkPathMonitor(logger: Self.logger)

    // MARK: - Lifecycle

    override func startTunnel(options _: [String: NSObject]?) async throws {
        LibmihomoBridge.setRuntimeSettingsPath(FilePath.runtimeSettingsFilePath)
        startProxyCatLogFile()
        do {
            try await startTunnelImpl()
            #if os(iOS)
            if #available(iOS 18.0, *), let url = TunnelActivity.fileURL {
                do {
                    activityHandle = try TunnelActivity.markRunning(at: url)
                } catch {
                    Self.logger.warning("Could not publish tunnel activity: \(error.localizedDescription)")
                }
                ControlCenter.shared.reloadControls(ofKind: TunnelActivity.controlKind)
            }
            // The host app may be dead (on-demand connect from the
            // extension); nudge WidgetKit so the Home Screen widget
            // picks the new state up instead of waiting for its next
            // opportunistic refresh.
            WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
            #endif
        } catch {
            Self.logger.error("startTunnel failed: \(error.localizedDescription)")
            // A failure can happen anywhere between "memory monitor up"
            // and "mihomo fully started". Tear down everything the
            // partial attempt created, otherwise a retry leaks the path
            // monitor / memory listener and may leave mihomo half-alive
            // with a stale TUN fd.
            tearDownTunnelResources()
            throw error
        }
    }

    private func startTunnelImpl() async throws {
        Self.logger.info("startTunnel")

        // 1. Configure tunnel network settings *before* taking the fd. iOS
        //    materializes the utun device only after this completes.
        try await configureNetworkSettings()

        // 2. Acquire file descriptor for the packet flow. NEPacketTunnelFlow
        //    doesn't expose this publicly; we try several KVC paths used by
        //    different iOS versions, then fall back to enumerating the
        //    process's file descriptors and picking out the utun control
        //    socket — the same trick libbox uses for sing-box.
        let fd = TunnelFileDescriptor.locate(in: packetFlow, logger: Self.logger)
        guard fd > 0 else {
            throw PTPError("could not obtain TUN file descriptor")
        }
        Self.logger.info("packet flow fd = \(fd)")

        // 3. Wire memory monitor *before* loading mihomo so we can already
        //    react if the bind itself spikes memory.
        startMemoryMonitor()

        // 4. Tell the Go core where every shared file lives. After this
        //    point Start / Reload re-read the active YAML and runtime
        //    settings on their own — nothing flows through this
        //    extension's options dictionary. Host commands (Reload,
        //    ControllerRequest) ride the gRPC command service.
        configureLibmihomoPaths()

        // 4a. Seed compile-time bundled geo databases and external UI
        //     into the working directory so mihomo finds them on first
        //     run before any download happens. Idempotent — already-up-
        //     to-date assets are skipped. Copied off the extension's
        //     async context so a large first-run install doesn't hold
        //     the start path.
        _ = await Task.detached(priority: .utility) {
            BundledAssets.installIfNeeded()
        }.value

        // 4b. Give the Go watchdog a system budget estimate before mihomo
        //     allocates much. Go applies the iOS cap and reports the
        //     effective budget in its watchdog log.
        let memory = MemoryMonitor.snapshot()
        #if os(macOS)
        let budget = Int64(max(256 * 1024 * 1024, memory.estimatedLimit))
        #else
        let budget = Int64(memory.estimatedLimit)
        #endif
        LibmihomoBridge.setMemoryLimit(budget)
        if budget > 0 {
            Self.logger.info("OOM budget input=\(budget) (resident=\(memory.resident) available=\(memory.available))")
        }

        // 4c. Push the iOS fd into mihomo before starting so the parsed
        //     YAML's TUN inbound binds to the kernel-supplied fd and we
        //     overwrite address fields that don't apply on iOS.
        try LibmihomoBridge.setTunFd(Int(fd))

        // 4d. Open a per-session log file and tee mihomo's log stream
        //     into it. The host app reads from FilePath.logsDirectory
        //     to surface them in the Saved Logs list. Failures here
        //     are non-fatal: the live log stream still works.
        NotificationCenter.default.addObserver(
            self, selector: #selector(systemTimeZoneDidChange(_:)),
            name: .NSSystemTimeZoneDidChange, object: nil
        )
        LibmihomoBridge.updateLogTimeZone()
        do {
            let logPath = try LibmihomoBridge.startLogFile(captureEnabled: prepareCaptureDirectory())
            Self.logger.info("mihomo session log = \(logPath)")
        } catch {
            Self.logger.warning("could not open mihomo session log: \(error.localizedDescription)")
        }

        // 5. Start mihomo. Go reads runtime_settings.json (active
        //    profile id + runtime preferences) and the active profile
        //    YAML from disk; this call returns the parser / apply
        //    error verbatim if either fails.
        ScriptNotifier.install()
        try LibmihomoBridge.start()

        // 6. Watch the OS default network path. iOS surfaces Wi-Fi ↔
        //    cellular switches and post-sleep reconnects through
        //    NWPathMonitor; mihomo's own DefaultInterfaceMonitor can't
        //    run inside the NE sandbox (AF_ROUTE is blocked). Without
        //    this, mihomo's interface cache and DNS upstream connections
        //    silently go stale across a network change and the tunnel
        //    appears alive but forwards nothing.
        pathMonitor.start()

        Self.logger.info("startTunnel done")
    }

    @objc private func systemTimeZoneDidChange(_: Notification) {
        LibmihomoBridge.updateLogTimeZone()
    }

    override func stopTunnel(with reason: NEProviderStopReason) async {
        Self.logger.info("stopTunnel reason=\(reason.rawValue)")
        tearDownTunnelResources()
    }

    /// Single teardown path shared by `stopTunnel` and a failed
    /// `startTunnel`. Every step is idempotent, so calling it after a
    /// partial start is safe.
    private func tearDownTunnelResources() {
        #if os(iOS)
        activityHandle = nil
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadControls(ofKind: TunnelActivity.controlKind)
        }
        WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
        #endif
        pathMonitor.stop()
        // Flush before mihomo shuts down so the trailing "session ended"
        // marker reflects the real reason for stopping. (Stop() also
        // calls StopLogFile defensively, but doing it here is explicit.)
        LibmihomoBridge.stopLogFile()
        NotificationCenter.default.removeObserver(self, name: .NSSystemTimeZoneDidChange, object: nil)
        ScriptNotifier.uninstall()
        LibmihomoBridge.stop()
        if let token = memoryObserverToken {
            MemoryMonitor.shared.remove(token)
            memoryObserverToken = nil
        }
        MemoryMonitor.shared.stop()
        ProxyCatLogPersistence.shared.stop()
    }

    override func sleep() async {
        // The OS asks us to quiet down. mihomo's command server keeps
        // serving so the host app can still see status if it foregrounds.
        Self.logger.info("sleep -> keeping mihomo running")
    }

    override func wake() {
        // Belt-and-suspenders for the case where iOS quietly swapped the
        // default route during deep sleep without letting our
        // NWPathMonitor witness the transition. `NetworkPathMonitor`
        // throttles the destructive close-all side so repeated wake
        // callbacks do not look like a tunnel outage.
        pathMonitor.handleWake()
    }

    // MARK: - Setup

    private func startProxyCatLogFile() {
        do {
            let logPath = try ProxyCatLogPersistence.shared.start(directory: FilePath.logsDirectory)
            Self.logger.info("proxycat session log = \(logPath)")
        } catch {
            Self.logger.warning("could not open proxycat session log: \(error.localizedDescription)")
        }
    }

    /// Sets every path the Go core needs before Start. Idempotent — safe
    /// to call again on a future startTunnel after a reconnect.
    private func configureLibmihomoPaths() {
        // Tell mihomo to keep its mutable state (cache.db, downloaded
        // providers, external-ui) inside the App Group container. The
        // default ~/.config/mihomo path is unwritable in the iOS
        // Network Extension sandbox.
        LibmihomoBridge.setHomeDir(FilePath.workingDirectory.path)

        // Tell mihomo where to expose the gRPC command server. Same
        // path the host app's CommandClient dials. mihomo's REST API
        // remains user-facing (the in-app metacubexd web view still
        // uses HTTP loopback when enabled), and native UI controller
        // requests now ride this gRPC channel too.
        LibmihomoBridge.setCommandSocketPath(FilePath.commandSocketPath)

        // Tell mihomo where to bind its REST controller's Unix-domain
        // listener. `CommandClient.ControllerRequest` executes /proxies,
        // /connections, /group/.../delay, etc. against this private socket
        // inside the extension, so the host app never depends on the
        // toggleable loopback HTTP listener.
        LibmihomoBridge.setControllerSocketPath(FilePath.controllerSocketPath)

        // The runtime settings path is already in place for early startup logging.
        LibmihomoBridge.setProfilesDir(FilePath.profilesDirectory.path)
        LibmihomoBridge.setProfileIndexPath(FilePath.profileIndexFilePath)

        // Where per-session log files land for the Saved Logs UI.
        LibmihomoBridge.setLogFileDir(FilePath.logsDirectory.path)
    }

    private func prepareCaptureDirectory() -> Bool {
        // Captured HTTP messages are local diagnostics. Exclude the entire
        // directory from device backups before the Go writer publishes files.
        do {
            var directory = FilePath.mitmCaptureDirectory
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            return true
        } catch {
            Self.logger.warning("MITM capture disabled for this session: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Network settings

    private func configureNetworkSettings() async throws {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")

        // Routing choices are fixed for this session: Network Extension
        // installs them once, when the tunnel starts.
        #if os(iOS)
        // Runtime preferences are read straight from the App Group file;
        // both switches below only take effect on the next session,
        // because routes are installed at startup.
        let runtime = RuntimeSettings.loadSnapshot(at: FilePath.runtimeSettingsFilePath)
        let plan = TunnelNetworkPlan(
            enableLocalDevVPNLoopback: runtime.enableLocalDevVPNLoopback,
            loopbackOnlyMode: runtime.loopbackOnlyMode,
            hideVPNIcon: runtime.hideVPNIcon
        )
        #else
        let plan = TunnelNetworkPlan.fullTunnel
        #endif

        // The interface keeps 198.18.0.1/16 in every scope: mihomo's
        // fd-mode stack expects that address, and the loopback rewrite
        // delivers its replies to it. iOS therefore also routes the
        // connected 198.18.0.0/16 into the tunnel, which is IANA's
        // benchmarking range and carries no real traffic.
        let ipv4 = NEIPv4Settings(
            addresses: [AppConfiguration.tunnelIPv4Address],
            subnetMasks: [AppConfiguration.tunnelIPv4SubnetMask]
        )
        // A loopback-only session leaves the default route with the
        // system, so only LocalDevVPN traffic enters the tunnel.
        var includedRoutes: [NEIPv4Route] = plan.includesDefaultIPv4Route ? [.default()] : []
        // This nonstandard address is an opt-in LocalDevVPN convention;
        // do not capture it for users whose LAN or another VPN owns it.
        if plan.includesLocalDevVPNLoopbackRoute {
            includedRoutes.insert(
                NEIPv4Route(
                    destinationAddress: TunnelNetworkPlan.localDevVPNLoopbackAddress,
                    subnetMask: TunnelNetworkPlan.localDevVPNLoopbackSubnetMask
                ),
                at: 0
            )
        }
        ipv4.includedRoutes = includedRoutes
        #if os(iOS)
        // Excluding the two unspecified addresses makes iOS drop the
        // status bar VPN badge while the tunnel keeps carrying traffic.
        // The same narrow exclusion routes Shadowrocket and the sing-box
        // for iOS client use (v2ex t/787190, SagerNet/sing-box#1216);
        // 0.0.0.0/31 and ::/127 each cover only two addresses no real
        // service listens on, so nothing else changes.
        if plan.hidesVPNBadge {
            ipv4.excludedRoutes = [
                NEIPv4Route(destinationAddress: "0.0.0.0", subnetMask: "255.255.255.254")
            ]
        }
        #endif
        settings.ipv4Settings = ipv4

        // A loopback-only session installs no IPv6 settings at all: the
        // device keeps its own IPv6 route and never reaches the tunnel's
        // fd00:7f::2 resolver.
        if plan.installsIPv6Settings {
            let ipv6 = NEIPv6Settings(addresses: ["fd00:7f::1"], networkPrefixLengths: [64])
            ipv6.includedRoutes = [NEIPv6Route.default()]
            #if os(iOS)
            if plan.hidesVPNBadge {
                ipv6.excludedRoutes = [NEIPv6Route(destinationAddress: "::", networkPrefixLength: 127)]
            }
            #endif
            settings.ipv6Settings = ipv6
        }

        // A loopback-only session leaves DNS to the system, so a resolver
        // profile or another VPN keeps answering queries.
        if plan.installsDNSSettings {
            let dns = NEDNSSettings(servers: ["198.18.0.2", "fd00:7f::2"])
            dns.matchDomains = [""]
            settings.dnsSettings = dns
        }
        settings.mtu = NSNumber(value: LibmihomoBridge.tunnelMTU)

        try await setTunnelNetworkSettings(settings)
    }

    // MARK: - Memory pressure

    private func startMemoryMonitor() {
        memoryObserverToken = MemoryMonitor.shared.observe { [weak self] snapshot in
            self?.handleMemoryPressure(snapshot)
        }
        MemoryMonitor.shared.start()
    }

    private func handleMemoryPressure(_ snapshot: MemoryMonitor.Snapshot) {
        guard snapshot.pressure != .normal else { return }
        Self.logger.warning("memory pressure=\(snapshot.pressure.description) resident=\(snapshot.resident) available=\(snapshot.available)")
        // iOS may change the process limit while the tunnel is running.
        if snapshot.estimatedLimit > 0 {
            LibmihomoBridge.setMemoryLimit(Int64(snapshot.estimatedLimit))
        }
        LibmihomoBridge.notifyMemoryPressure()
    }
}

private struct PTPError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
