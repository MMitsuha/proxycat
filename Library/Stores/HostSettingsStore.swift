import Foundation
import Observation

/// Single source of truth for host-only preferences. Persists to
/// `host_settings.json` in the App Group container.
///
/// Mirrors `RuntimeSettings`: load on init, `loaded` flag guards
/// against re-writing what we just loaded, atomic file writes, and a
/// single notification (`hostSettingsDidChange`) posted on every
/// persisted change. Subscribers — currently `ExtensionEnvironment` —
/// react by re-applying the relevant configuration to
/// NETunnelProviderManager.
@MainActor @Observable
public final class HostSettingsStore {
    public static let shared = HostSettingsStore()

    public var autoConnect: AutoConnectConfig {
        didSet {
            guard !isReplacing else { return }
            persistAndBroadcast()
        }
    }
    public var logRetention: LogRetention {
        didSet {
            guard !isReplacing else { return }
            persistAndBroadcast()
            pruneSavedLogs(logRetention)
        }
    }
    public var webEditor: WebEditorSettings {
        didSet {
            guard !isReplacing else { return }
            persistAndBroadcast()
        }
    }
    public var automaticallyUpdatesProfiles: Bool {
        didSet {
            guard !isReplacing else { return }
            persistAndBroadcast()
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

    /// `didSet` doesn't fire during the constructor's stored-property
    /// init, so this gate is technically redundant for `init`; it's
    /// here as a defense-in-depth guard for any future code path that
    /// might mutate these properties before load is complete.
    @ObservationIgnored private var loaded = false
    /// Suppresses per-property persistence/notifications while
    /// `replace(with:)` applies an iCloud snapshot as one transaction.
    @ObservationIgnored private var isReplacing = false
    @ObservationIgnored private let path: String
    @ObservationIgnored private let pruneSavedLogs: @MainActor (LogRetention) -> Void

    init(
        path: String = FilePath.hostSettingsFilePath,
        pruneSavedLogs: @escaping @MainActor (LogRetention) -> Void = { StorageMaintenance.pruneSavedLogs(policy: $0) }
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
        self.loaded = true
    }

    private func persistAndBroadcast() {
        guard loaded else { return }
        let settings = snapshot
        // Don't broadcast on failure: subscribers would re-apply from
        // in-memory state while the persisted file still holds the old
        // value, silently reverting on the next cold launch.
        guard JSONFileStore.saveOrLog(
            settings,
            to: path,
            category: "HostSettingsStore"
        ) else { return }
        NotificationCenter.default.post(name: AppConfiguration.hostSettingsDidChange, object: self)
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
