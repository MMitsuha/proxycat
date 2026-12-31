import Foundation
import Observation

/// Single source of truth for host-only preferences. Persists to
/// `host_settings.json` in the App Group container.
///
/// Mirrors runtime settings with a load on init, atomic writes and a
/// single notification (`hostSettingsDidChange`) posted on every
/// persisted change. Subscribers — currently `ExtensionEnvironment` —
/// react by re-applying the relevant configuration to
/// NETunnelProviderManager.
@MainActor @Observable
public final class HostSettingsStore {
    public static let shared = HostSettingsStore()

    public var autoConnect: AutoConnectConfig {
        didSet {
            guard !isReplacing, autoConnect != oldValue else { return }
            persistAndBroadcast(orRestore: { autoConnect = oldValue })
        }
    }
    public var logRetention: LogRetention {
        didSet {
            guard !isReplacing, logRetention != oldValue else { return }
            guard persistAndBroadcast(orRestore: { logRetention = oldValue }) else { return }
            pruneSavedLogs(logRetention)
        }
    }
    public var webEditor: WebEditorSettings {
        didSet {
            guard !isReplacing, webEditor != oldValue else { return }
            persistAndBroadcast(orRestore: { webEditor = oldValue })
        }
    }
    public var automaticallyUpdatesProfiles: Bool {
        didSet {
            guard !isReplacing, automaticallyUpdatesProfiles != oldValue else { return }
            persistAndBroadcast(orRestore: { automaticallyUpdatesProfiles = oldValue })
        }
    }

    public var snapshot: HostSettings {
        HostSettings(
            autoConnect: autoConnect,
            logRetention: logRetention,
            webEditor: webEditor,
            automaticallyUpdatesProfiles: automaticallyUpdatesProfiles
        )
    }

    /// Suppresses per-property persistence/notifications while
    /// `replace(with:)` applies an iCloud snapshot as one transaction.
    @ObservationIgnored private var isReplacing = false
    @ObservationIgnored private let path: String
    @ObservationIgnored private let pruneSavedLogs: @MainActor (LogRetention) -> Void

    init(
        path: String = FilePath.hostSettingsFilePath,
        pruneSavedLogs: @escaping @MainActor (LogRetention) -> Void = { StorageMaintenance.scheduleLogPruning(policy: $0) }
    ) {
        self.path = path
        self.pruneSavedLogs = pruneSavedLogs
        let stored = JSONFileStore.load(
            HostSettings.self,
            at: path,
            default: .defaults
        )
        self.autoConnect = stored.autoConnect
        self.logRetention = stored.logRetention
        self.webEditor = stored.webEditor
        self.automaticallyUpdatesProfiles = stored.automaticallyUpdatesProfiles
    }

    @discardableResult
    private func persistAndBroadcast(orRestore restore: () -> Void) -> Bool {
        // Don't broadcast on failure: subscribers would re-apply from
        // in-memory state while the persisted file still holds the old
        // value, silently reverting on the next cold launch.
        guard JSONFileStore.saveOrLog(
            snapshot,
            to: path,
            category: "HostSettingsStore"
        ) else {
            isReplacing = true
            restore()
            isReplacing = false
            return false
        }
        NotificationCenter.default.post(name: AppConfiguration.hostSettingsDidChange, object: self)
        return true
    }

    public func replace(with snapshot: HostSettings) throws {
        try replace(with: snapshot, commit: {})
    }

    func replace(with snapshot: HostSettings, commit: () throws -> Void) throws {
        guard self.snapshot != snapshot else {
            try commit()
            return
        }
        let retentionChanged = logRetention != snapshot.logRetention
        let destination = URL(fileURLWithPath: path)
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".host-settings-\(UUID().uuidString).json")
        var item = ProfileStore.StagedItem(at: staging)
        defer { item.cleanUp() }
        try JSONFileStore.save(snapshot, to: staging.path)
        try item.install(at: destination, commit: commit)

        isReplacing = true
        autoConnect = snapshot.autoConnect
        logRetention = snapshot.logRetention
        webEditor = snapshot.webEditor
        automaticallyUpdatesProfiles = snapshot.automaticallyUpdatesProfiles
        isReplacing = false

        NotificationCenter.default.post(name: AppConfiguration.hostSettingsDidChange, object: self)
        if retentionChanged {
            pruneSavedLogs(logRetention)
        }
    }
}
