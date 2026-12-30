import Foundation
import Observation

/// The host persists the runtime snapshot before notifying the extension.
/// Routing is defined in the selected YAML, with link-level changes applied
/// when the Network Extension creates the next tunnel session.
@MainActor @Observable
public final class RuntimeSettings {
    public static let shared = RuntimeSettings()
    static let startupPreferencesDidChange = Notification.Name("io.proxycat.RuntimeSettings.startupPreferencesDidChange")

    public private(set) var activeProfileID: UUID?

    func setActiveProfileID(_ id: UUID?) throws {
        guard id != activeProfileID else { return }
        var updated = snapshot
        updated.activeProfileID = id
        try replace(with: updated)
    }

    /// Master switch for the local Web controller and the
    /// bundled dashboard. Defaults to `true` (controller disabled) so a
    /// fresh install exposes no browser surface until the user opts in.
    public var disableExternalController: Bool {
        didSet {
            guard !isReplacing, disableExternalController != oldValue else { return }
            guard persist(orRestore: { disableExternalController = oldValue }) else { return }
            notifyRuntimeChange()
        }
    }

    /// Hides the iOS status bar VPN badge by excluding the two
    /// unspecified addresses (`0.0.0.0/31` and `::/127`) from the
    /// tunnel. The exclusion routes are installed at tunnel startup,
    /// so changes take effect after reconnecting. Defaults to `false`
    /// (the badge stays visible).
    public var hideVPNIcon: Bool {
        didSet {
            guard !isReplacing, hideVPNIcon != oldValue else { return }
            guard persist(orRestore: { hideVPNIcon = oldValue }) else { return }
            NotificationCenter.default.post(name: Self.startupPreferencesDidChange, object: self)
        }
    }

    /// Controls background and periodic tests. Manual latency tests on
    /// the Proxies page and recovery checks are unaffected.
    public var enableAutoLatencyTest: Bool {
        didSet {
            guard !isReplacing, enableAutoLatencyTest != oldValue else { return }
            guard persist(orRestore: { enableAutoLatencyTest = oldValue }) else { return }
            notifyRuntimeChange()
        }
    }

    public var logLevel: LogLevel {
        didSet {
            guard !isReplacing, logLevel != oldValue else { return }
            guard persist(orRestore: { logLevel = oldValue }) else { return }
            notifyLogLevelChange()
        }
    }

    public var snapshot: Snapshot {
        Snapshot(
            activeProfileID: activeProfileID,
            disableExternalController: disableExternalController,
            hideVPNIcon: hideVPNIcon,
            enableAutoLatencyTest: enableAutoLatencyTest,
            logLevel: logLevel
        )
    }

    /// Set while `replace(with:)` assigns every field. Suppresses the
    /// per-property didSet work so an iCloud restore writes the file once
    /// and posts one notification per affected category instead of one
    /// per field.
    @ObservationIgnored private var isReplacing = false

    @ObservationIgnored private let path: String

    /// Reads the persisted snapshot directly, including when another
    /// process changed it since this process created `shared`.
    /// Nonisolated: the packet tunnel provider reads it while setting
    /// up network settings, off the main actor.
    nonisolated public static func loadSnapshot(at path: String) -> Snapshot {
        JSONFileStore.load(Snapshot.self, at: path, default: .defaults)
    }

    init(path: String = FilePath.runtimeSettingsFilePath) {
        self.path = path
        let stored = Self.loadSnapshot(at: path)
        self.activeProfileID = stored.activeProfileID
        self.disableExternalController = stored.disableExternalController
        self.hideVPNIcon = stored.hideVPNIcon
        self.enableAutoLatencyTest = stored.enableAutoLatencyTest
        self.logLevel = stored.logLevel
    }

    /// Roll back a failed write without re-entering the property observers.
    /// Only a persisted change can safely trigger a reload from disk.
    private func persist(orRestore restore: () -> Void) -> Bool {
        if JSONFileStore.saveOrLog(snapshot, to: path, category: "RuntimeSettings") { return true }
        isReplacing = true
        restore()
        isReplacing = false
        return false
    }

    private func notifyRuntimeChange() {
        NotificationCenter.default.post(
            name: AppConfiguration.runtimeSettingsDidChange,
            object: nil
        )
    }

    private func notifyLogLevelChange() {
        NotificationCenter.default.post(
            name: AppConfiguration.runtimeLogLevelDidChange,
            object: nil,
            userInfo: ["level": logLevel.rawValue]
        )
    }

    /// Persists a whole snapshot and notifies consumers of the changed preferences.
    public func replace(with snapshot: Snapshot) throws {
        guard self.snapshot != snapshot else { return }
        let controllerChanged = disableExternalController != snapshot.disableExternalController
        let hideVPNIconChanged = hideVPNIcon != snapshot.hideVPNIcon
        let autoLatencyTestChanged = enableAutoLatencyTest != snapshot.enableAutoLatencyTest
        let logLevelChanged = logLevel != snapshot.logLevel

        try JSONFileStore.save(snapshot, to: path)
        isReplacing = true
        activeProfileID = snapshot.activeProfileID
        disableExternalController = snapshot.disableExternalController
        hideVPNIcon = snapshot.hideVPNIcon
        enableAutoLatencyTest = snapshot.enableAutoLatencyTest
        logLevel = snapshot.logLevel
        isReplacing = false

        if controllerChanged || autoLatencyTestChanged {
            notifyRuntimeChange()
        }
        if hideVPNIconChanged {
            NotificationCenter.default.post(name: Self.startupPreferencesDidChange, object: self)
        }
        if logLevelChanged {
            notifyLogLevelChange()
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public var activeProfileID: UUID?
        public var disableExternalController: Bool
        public var hideVPNIcon: Bool
        public var enableAutoLatencyTest: Bool
        public var logLevel: LogLevel

        public static let defaults = Snapshot(
            activeProfileID: nil,
            disableExternalController: true,
            hideVPNIcon: false,
            enableAutoLatencyTest: true,
            logLevel: .warning
        )
    }
}

extension RuntimeSettings.Snapshot {
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        activeProfileID = try values.decodeIfPresent(UUID.self, forKey: .activeProfileID)
        disableExternalController = try values.decode(Bool.self, forKey: .disableExternalController)
        hideVPNIcon = try values.decodeIfPresent(Bool.self, forKey: .hideVPNIcon) ?? false
        enableAutoLatencyTest = try values.decodeIfPresent(Bool.self, forKey: .enableAutoLatencyTest) ?? true
        logLevel = (try? values.decode(LogLevel.self, forKey: .logLevel)) ?? .warning
    }
}
