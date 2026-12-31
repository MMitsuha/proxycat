import Foundation
import Observation
#if os(iOS)
import WidgetKit
#endif
// NetworkExtension predates Swift concurrency annotations; types like
// NETunnelProviderSession aren't formally Sendable but are fine to pass
// across actors for the call patterns we use. @preconcurrency demotes
// the resulting Sendable diagnostics to warnings.
@preconcurrency import NetworkExtension

/// Wraps NEVPNManager so the rest of the app never imports
/// NetworkExtension directly. Mirrors sing-box-for-apple's
/// ExtensionProfile.
///
/// Starts and stops the tunnel and manages on-demand rules. The command
/// socket signals the extension to read updated runtime settings.
@MainActor @Observable
public final class ExtensionProfile {
    public static let shared = ExtensionProfile()

    private var observedStatus: NEVPNStatus?
    public var status: NEVPNStatus { observedStatus ?? .invalid }
    public private(set) var manager: NETunnelProviderManager?

    @ObservationIgnored private var configurationObservationTask: Task<Void, Never>?
    @ObservationIgnored private var statusObservationTask: Task<Void, Never>?

    // Main-actor methods can interleave while NetworkExtension waits for permission
    // or writes preferences. Apply queued rule changes after installation completes.
    @ObservationIgnored private var pendingUpdate: Task<Void, Error>?
    @ObservationIgnored private var connectionRequest: (id: UUID, enabled: Bool)?
    // NetworkExtension may still report disconnected just after accepting a start.
    @ObservationIgnored private var hasPendingStart = false
    private let loadManagers: @MainActor () async throws -> [NETunnelProviderManager]
    private let persist: @MainActor (NETunnelProviderManager) async throws -> Void
    private let reloadControl: @MainActor () -> Void
    private let hasActiveProfile: @MainActor () -> Bool
    private let autoConnectConfig: @MainActor () -> AutoConnectConfig
    private let transitionTimeout: Duration
    private let foregroundTransitionTimeout: Duration

    private static let defaultTransitionTimeout: Duration = .seconds(15)
    private static let defaultForegroundTransitionTimeout: Duration = .seconds(30)

    public convenience init() {
        self.init(
            loadManagers: { try await NETunnelProviderManager.loadAllFromPreferences() },
            persist: { manager in
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            },
            reloadControl: {
                #if os(iOS)
                if #available(iOS 18.0, *) {
                    ControlCenter.shared.reloadControls(ofKind: TunnelActivity.controlKind)
                }
                #endif
            }
        )
    }

    init(
        loadManagers: @escaping @MainActor () async throws -> [NETunnelProviderManager],
        persist: @escaping @MainActor (NETunnelProviderManager) async throws -> Void,
        reloadControl: @escaping @MainActor () -> Void = {},
        hasActiveProfile: @escaping @MainActor () -> Bool = { ProfileStore.shared.active != nil },
        autoConnectConfig: @escaping @MainActor () -> AutoConnectConfig = { HostSettingsStore.shared.autoConnect },
        transitionTimeout: Duration = .seconds(15),
        foregroundTransitionTimeout: Duration? = nil
    ) {
        self.loadManagers = loadManagers
        self.persist = persist
        self.reloadControl = reloadControl
        self.hasActiveProfile = hasActiveProfile
        self.autoConnectConfig = autoConnectConfig
        self.transitionTimeout = transitionTimeout
        self.foregroundTransitionTimeout = foregroundTransitionTimeout
            ?? (transitionTimeout == Self.defaultTransitionTimeout ? Self.defaultForegroundTransitionTimeout : transitionTimeout)
    }

    public var statusDescription: String {
        switch status {
        case .connected: return String(localized: "Connected")
        case .connecting: return String(localized: "Connecting")
        case .disconnecting: return String(localized: "Disconnecting")
        case .disconnected: return String(localized: "Disconnected")
        case .reasserting: return String(localized: "Reasserting")
        case .invalid: return String(localized: "Not configured")
        @unknown default: return String(localized: "Unknown")
        }
    }

    public var isConnected: Bool {
        switch status {
        case .connected: return true
        default: return false
        }
    }

    /// The tunnel's status read directly from the connection, without
    /// going through the asynchronously-updated `status` mirror.
    /// Callers that just observed a status transition (e.g. the widget
    /// toggle action after `setControlEnabled` returns) need the value
    /// the transition was detected on, not a possibly-lagging observer.
    public var currentStatus: NEVPNStatus {
        manager?.connection.status ?? .invalid
    }

    var requiresActiveProfile: Bool {
        if connectionRequest?.enabled == true || hasPendingStart { return true }
        let status = currentStatus
        return status != .invalid && status != .disconnected
    }

    public func load() async throws {
        if configurationObservationTask == nil {
            let changes = NotificationCenter.default.notifications(named: .NEVPNConfigurationChange)
            configurationObservationTask = Task { @MainActor [weak self] in
                for await _ in changes {
                    try? await self?.load()
                }
            }
        }
        try await performInOrder { [self] in
            _ = try await refreshManager()
        }
    }

    private func refreshManager() async throws -> NETunnelProviderManager? {
        let current = try await loadManagers().first
        observe(current)
        return current
    }

    public func start() async throws {
        try await setConnectionEnabled(true, mayInstall: true, timeout: foregroundTransitionTimeout)
    }

    /// Only the foreground Connect button may install the first VPN configuration.
    public func setControlEnabled(_ enabled: Bool, publishStatus: ((NEVPNStatus) -> Void)? = nil) async throws {
        try await setConnectionEnabled(
            enabled,
            mayInstall: false,
            timeout: transitionTimeout,
            publishStatus: publishStatus
        )
    }

    private func setConnectionEnabled(
        _ enabled: Bool,
        mayInstall: Bool,
        timeout: Duration,
        publishStatus: ((NEVPNStatus) -> Void)? = nil
    ) async throws {
        let request = UUID()
        connectionRequest = (request, enabled)
        defer {
            if connectionRequest?.id == request {
                let shouldReconcileStatus = hasPendingStart
                connectionRequest = nil
                hasPendingStart = false
                if shouldReconcileStatus {
                    updateStatus(currentStatus)
                }
                publishStatus?(currentStatus)
            }
        }
        publishStatus?(enabled ? .connecting : .disconnecting)

        do {
            while true {
                var waitBeforeStarting = false
                try await performInOrder(cancelWithCaller: true) { [self] in
                    try checkConnectionRequest(request)
                    let manager = try await refreshManager()
                    try checkConnectionRequest(request)
                    if enabled {
                        if !mayInstall {
                            guard manager != nil else { throw ExtensionProfileError.setupRequired }
                            guard hasActiveProfile() else { throw ExtensionProfileError.noProfile }
                        }
                        if manager?.connection.status == .disconnecting {
                            waitBeforeStarting = true
                            return
                        }
                        try await start(using: manager, request: request)
                    } else if let manager {
                        if manager.isOnDemandEnabled {
                            manager.isOnDemandEnabled = false
                            try await persist(manager)
                            try checkConnectionRequest(request)
                            observe(manager)
                        }
                        let connection = manager.connection
                        switch connection.status {
                        case .invalid, .disconnecting: break
                        case .disconnected where !hasPendingStart: break
                        default: connection.stopVPNTunnel()
                        }
                        hasPendingStart = false
                    }
                }
                // Keep system preference writes and commands serialized while
                // allowing a newer request to interrupt the terminal-state wait.
                try await waitForConnection(
                    enabled: enabled && !waitBeforeStarting,
                    request: request,
                    timeout: timeout
                )
                try checkConnectionRequest(request)
                if !waitBeforeStarting { return }
            }
        } catch {
            try checkConnectionRequest(request)
            throw error
        }
    }

    private func checkConnectionRequest(_ request: UUID) throws {
        guard connectionRequest?.id == request else { throw CancellationError() }
        try Task.checkCancellation()
    }

    private func waitForConnection(enabled: Bool, request: UUID, timeout: Duration) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while true {
            try checkConnectionRequest(request)
            let status = currentStatus
            updateStatus(status)
            switch status {
            case .connected, .reasserting:
                if enabled { return }
            case .disconnected, .invalid:
                if !enabled { return }
            default: break
            }
            guard clock.now < deadline else { throw ExtensionProfileError.transitionTimedOut }
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(100)))
        }
    }

    private func start(using existing: NETunnelProviderManager?, request: UUID) async throws {
        let autoConnect = autoConnectConfig()
        switch existing?.connection.status {
        case .connecting, .connected, .reasserting:
            if let existing, autoConnect.enabled, !Self.matchesAutoConnect(autoConnect, on: existing) {
                existing.isEnabled = true
                Self.configureAutoConnect(autoConnect, on: existing)
                try await persist(existing)
                try checkConnectionRequest(request)
                observe(existing)
            }
            return
        case .disconnected where hasPendingStart:
            return
        default:
            break
        }
        let manager = existing ?? Self.newManager()
        let needsAutoConnectRestore = autoConnect.enabled && !Self.matchesAutoConnect(autoConnect, on: manager)
        if existing == nil || !manager.isEnabled || needsAutoConnectRestore {
            if existing == nil || needsAutoConnectRestore {
                Self.configureAutoConnect(autoConnect, on: manager)
            }
            manager.isEnabled = true
            try await persist(manager)
        }
        try checkConnectionRequest(request)
        observe(manager)
        try manager.connection.startVPNTunnel(options: nil)
        hasPendingStart = true
    }

    public func stop() {
        Task { try? await setConnectionEnabled(false, mayInstall: false, timeout: transitionTimeout) }
    }

    public func applyAutoConnect(_ config: AutoConnectConfig) async throws {
        try await performInOrder { [self] in
            // The Connect button is the only entry point for first installation.
            // Local edits and iCloud restores remain in HostSettings until then.
            guard let manager = try await refreshManager() else { return }
            guard !Self.matchesAutoConnect(config, on: manager) else { return }
            if config.enabled { manager.isEnabled = true }
            Self.configureAutoConnect(config, on: manager)
            try await persist(manager)
            observe(manager)
        }
    }

    private static func newManager() -> NETunnelProviderManager {
        let manager = NETunnelProviderManager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppConfiguration.extensionBundleID
        proto.serverAddress = "ProxyCat"
        manager.protocolConfiguration = proto
        manager.localizedDescription = "ProxyCat"
        manager.isEnabled = true
        return manager
    }

    private static func matchesAutoConnect(
        _ config: AutoConnectConfig,
        on manager: NETunnelProviderManager
    ) -> Bool {
        if !config.enabled {
            return !manager.isOnDemandEnabled
        }
        guard manager.isEnabled, manager.isOnDemandEnabled else { return false }
        let current = manager.onDemandRules ?? []
        let expected = buildOnDemandRules(from: config)
        guard current.count == expected.count else { return false }
        return zip(current, expected).allSatisfy { lhs, rhs in
            lhs.action == rhs.action
                && lhs.interfaceTypeMatch == rhs.interfaceTypeMatch
                && (lhs.ssidMatch ?? []) == (rhs.ssidMatch ?? [])
        }
    }

    private static func configureAutoConnect(_ config: AutoConnectConfig, on manager: NETunnelProviderManager) {
        manager.isOnDemandEnabled = config.enabled
        manager.onDemandRules = buildOnDemandRules(from: config)
    }

    private func performInOrder(
        cancelWithCaller: Bool = false,
        _ operation: @MainActor @escaping () async throws -> Void
    ) async throws {
        let previous = pendingUpdate
        let task = Task {
            _ = await previous?.result
            do {
                try await operation()
            } catch let error as NEVPNError where error.code == .configurationStale {
                // Another preferences writer won the race after we loaded. Each
                // operation starts with a fresh read, so retry it once.
                try await operation()
            }
        }
        pendingUpdate = task
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            if cancelWithCaller { task.cancel() }
        }
    }

    private static func buildOnDemandRules(from c: AutoConnectConfig) -> [NEOnDemandRule] {
        var rules: [NEOnDemandRule] = []

        // SSID-specific rules first; first-match wins, so they always
        // override the cellular and fallback rules below.
        for r in c.ssidRules where !r.ssid.isEmpty {
            let rule = makeOnDemandRule(for: r.action)
            rule.interfaceTypeMatch = .wiFi
            rule.ssidMatch = [r.ssid]
            rules.append(rule)
        }

        #if os(iOS)
        let cell = makeOnDemandRule(for: c.cellular)
        cell.interfaceTypeMatch = .cellular
        rules.append(cell)
        #endif

        // Final fallback — `.any` matches anything not yet matched,
        // including Wi-Fi networks the user has not named.
        let fallback = makeOnDemandRule(for: c.fallback)
        fallback.interfaceTypeMatch = .any
        rules.append(fallback)

        return rules
    }

    private static func makeOnDemandRule(for action: AutoConnectAction) -> NEOnDemandRule {
        switch action {
        case .connect:    return NEOnDemandRuleConnect()
        case .disconnect: return NEOnDemandRuleDisconnect()
        case .ignore:     return NEOnDemandRuleIgnore()
        }
    }

    private func observe(_ manager: NETunnelProviderManager?) {
        statusObservationTask?.cancel()
        self.manager = manager
        guard let connection = manager?.connection else {
            updateStatus(.invalid)
            return
        }
        let changes = NotificationCenter.default.notifications(named: .NEVPNStatusDidChange, object: connection)
        updateStatus(connection.status)
        statusObservationTask = Task { @MainActor [weak self] in
            for await _ in changes {
                guard !Task.isCancelled else { return }
                self?.updateStatus(connection.status)
            }
        }
    }

    private func updateStatus(_ newStatus: NEVPNStatus) {
        // A configuration-change reload right after first-install startVPNTunnel()
        // can hand back a fresh NEVPNConnection whose status transiently reads
        // .disconnected before nesessionmanager syncs; keep .connecting until the
        // start either settles or times out/cancels.
        if newStatus == .disconnected,
           observedStatus == .connecting,
           hasPendingStart,
           connectionRequest?.enabled == true {
            return
        }
        guard observedStatus != newStatus else { return }
        observedStatus = newStatus
        // A terminated provider cannot ask WidgetKit to reread its activity lock.
        // Reconcile on the first system snapshot and when a transition settles.
        switch newStatus {
        case .connected, .reasserting, .disconnected, .invalid:
            reloadControl()
        default:
            break
        }
    }

    deinit {
        configurationObservationTask?.cancel()
        statusObservationTask?.cancel()
    }
}

public enum ExtensionProfileError: LocalizedError {
    case notLoaded
    case setupRequired
    case transitionTimedOut
    case noProfile

    public var errorDescription: String? {
        switch self {
        case .transitionTimedOut: return String(localized: "The VPN did not reach the requested state in time.")
        case .setupRequired: return String(localized: "Open ProxyCat and connect once to set up the VPN.")
        case .noProfile: return String(localized: "Pick a profile first.")
        case .notLoaded: return String(localized: "VPN configuration not loaded", bundle: .main)
        }
    }
}
