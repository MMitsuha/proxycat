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
/// The shape is deliberately small: `start()` and `stop()` for
/// lifecycle, `applyAutoConnect` for on-demand rules. Reload and
/// log-level changes flow through `CommandClient` (gRPC) instead — the
/// extension reads runtime_settings.json on every Start / Reload, so
/// settings travel through the file system + a single gRPC nudge, not
/// through `sendProviderMessage`.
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
    private let loadManagers: @MainActor () async throws -> [NETunnelProviderManager]
    private let persist: @MainActor (NETunnelProviderManager) async throws -> Void
    private let reloadControl: @MainActor () -> Void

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
        reloadControl: @escaping @MainActor () -> Void = {}
    ) {
        self.loadManagers = loadManagers
        self.persist = persist
        self.reloadControl = reloadControl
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
        try await performInOrder { [self] in
            let existing = try await refreshManager()
            try await start(using: existing)
        }
    }

    /// Only the foreground Connect button may install the first VPN configuration.
    public func setControlEnabled(_ enabled: Bool) async throws {
        try await performInOrder { [self] in
            guard let manager = try await refreshManager() else {
                if enabled { throw ExtensionProfileError.setupRequired }
                return
            }
            if enabled {
                guard ProfileStore.shared.active != nil else { throw ExtensionProfileError.noProfile }
                if manager.connection.status == .disconnecting {
                    try await waitForConnection(manager.connection, enabled: false)
                }
                try await start(using: manager)
            } else {
                switch manager.connection.status {
                case .invalid, .disconnected: return
                case .disconnecting: break
                default: manager.connection.stopVPNTunnel()
                }
            }
            // WidgetKit reads the value as soon as the intent returns.
            try await waitForConnection(manager.connection, enabled: enabled)
        }
    }

    private func waitForConnection(_ connection: NEVPNConnection, enabled: Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while true {
            switch connection.status {
            case .connected, .reasserting:
                if enabled { return }
            case .disconnected, .invalid:
                if !enabled { return }
            default: break
            }
            guard clock.now < deadline else { throw ExtensionProfileError.transitionTimedOut }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func start(using existing: NETunnelProviderManager?) async throws {
        switch existing?.connection.status {
        case .connecting, .connected, .reasserting:
            return
        default:
            break
        }
        let manager = existing ?? Self.newManager()
        if existing == nil || !manager.isEnabled {
            if existing == nil {
                Self.configureAutoConnect(HostSettingsStore.shared.autoConnect, on: manager)
            }
            manager.isEnabled = true
            try await persist(manager)
        }
        observe(manager)
        try manager.connection.startVPNTunnel(options: nil)
    }

    public func stop() {
        manager?.connection.stopVPNTunnel()
    }

    public func applyAutoConnect(_ config: AutoConnectConfig) async throws {
        try await performInOrder { [self] in
            // The Connect button is the only entry point for first installation.
            // Local edits and iCloud restores remain in HostSettings until then.
            guard let manager = try await refreshManager() else { return }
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

    private static func configureAutoConnect(_ config: AutoConnectConfig, on manager: NETunnelProviderManager) {
        manager.isOnDemandEnabled = config.enabled
        manager.onDemandRules = buildOnDemandRules(from: config)
    }

    private func performInOrder(_ operation: @MainActor @escaping () async throws -> Void) async throws {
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
        try await task.value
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
