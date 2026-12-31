import Foundation
import Observation
import os

@MainActor @Observable
public final class ICloudBackupStore {
    public static let shared = ICloudBackupStore()

    public var isEnabled: Bool {
        didSet {
            guard loaded, isEnabled != oldValue else { return }
            pendingUpload?.withLock { $0 = false }
            state.isEnabled = isEnabled
            persistState()
            // Any in-flight sync checks this generation before every
            // side effect, so turning sync off aborts it instead of
            // letting a stale reconcile still upload or overwrite.
            syncGeneration &+= 1
            if isEnabled {
                installObserversIfNeeded()
                launchAutoSync()
            } else {
                cancelAutomaticSyncs()
                needsSync = false
                cancelAllManualWaiters()
                phase = .disabled
            }
        }
    }

    public internal(set) var phase: ICloudBackupPhase
    public internal(set) var isSyncing = false
    public internal(set) var lastBackup: ICloudBackupSummary?
    public private(set) var lastSyncedAt: Date?
    public internal(set) var lastError: String?

    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var state: ICloudSyncState
    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored var scheduledSyncTask: Task<Void, Never>?
    @ObservationIgnored var autoSyncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored var manualWaiters: [SyncWaiter] = []
    /// Set when a sync request arrives while another is running; the
    /// active run folds it in with a follow-up reconcile instead of
    /// dropping the change until some unrelated event triggers a sync.
    @ObservationIgnored var needsSync = false
    /// Bumped whenever `isEnabled` flips so in-flight work can detect
    /// that the user turned sync off (or off-and-on).
    @ObservationIgnored var syncGeneration = 0
    @ObservationIgnored var activeSyncGeneration: Int?
    /// Monotonic counter incremented whenever `runSync` starts or finishes
    /// so `refreshStatus()` never overwrites results of an interleaved sync.
    @ObservationIgnored var syncAttempt = 0
    /// Each upload gets a fresh permit. Re-enabling sync cannot revive an old writer.
    @ObservationIgnored private var pendingUpload: OSAllocatedUnfairLock<Bool>?
    @ObservationIgnored private let statePath: String
    @ObservationIgnored private let profileDirectory: URL
    @ObservationIgnored private let profiles: ProfileStore
    @ObservationIgnored private let runtime: RuntimeSettings
    @ObservationIgnored private let host: HostSettingsStore
    @ObservationIgnored private let backupURL: @MainActor () async throws -> URL
    @ObservationIgnored private let readSnapshot: @MainActor (URL) async throws -> ICloudBackupSnapshot?
    @ObservationIgnored private let validateRestoreYAML: @Sendable (String) async throws -> Void

    public struct BackupConfirmation: Equatable, Sendable {
        fileprivate let snapshot: ICloudBackupSnapshot
        fileprivate let url: URL
        fileprivate let generation: Int

        public var backup: ICloudBackupSummary { ICloudBackupSummary(snapshot: snapshot) }
    }

    private struct LocalState: Equatable {
        var profiles: [Profile]
        var runtime: RuntimeSettings.Snapshot
        var host: HostSettings
    }

    init(
        statePath: String = FilePath.iCloudSyncStateFilePath,
        profileDirectory: URL = FilePath.profilesDirectory,
        profiles: ProfileStore = .shared,
        runtime: RuntimeSettings = .shared,
        host: HostSettingsStore = .shared,
        backupURL: @escaping @MainActor () async throws -> URL = { try await ICloudBackupStore.backupFileURL() },
        readSnapshot: (@MainActor (URL) async throws -> ICloudBackupSnapshot?)? = nil,
        validateRestoreYAML: @escaping @Sendable (String) async throws -> Void = { _ = try await ProfileStore.validateYAML($0) }
    ) {
        self.statePath = statePath
        self.profileDirectory = profileDirectory
        self.profiles = profiles
        self.runtime = runtime
        self.host = host
        self.backupURL = backupURL
        self.readSnapshot = { url in
            if let readSnapshot {
                let snapshot = try await readSnapshot(url)
                return try await Task.detached(priority: .userInitiated) {
                    try Self.validatedSnapshot(snapshot)
                }.value
            }
            return try await Self.readSnapshotIfExists(at: url)
        }
        self.validateRestoreYAML = validateRestoreYAML
        let state = JSONFileStore.load(
            ICloudSyncState.self,
            at: statePath,
            default: .defaults
        )
        self.state = state
        self.isEnabled = state.isEnabled
        self.phase = state.isEnabled ? .ready : .disabled
        self.lastSyncedAt = state.lastSyncedAt
        self.loaded = true
    }

    public var hasCloudBackup: Bool {
        lastBackup != nil
    }

    public var localProfileCount: Int {
        profiles.profiles.count
    }

    public func startAutoSync() {
        installObserversIfNeeded()
        guard isEnabled else {
            phase = .disabled
            return
        }
        launchAutoSync()
    }

    public func refreshStatus() async {
        guard isEnabled else {
            phase = .disabled
            return
        }

        guard !isSyncing, phase != .conflict else { return }
        let generation = syncGeneration
        let attempt = syncAttempt
        let lastSync = lastSyncedAt
        do {
            let url = try await backupURL()
            guard generation == syncGeneration, attempt == syncAttempt, !isSyncing, phase != .conflict else { return }
            let snapshot = try await readSnapshot(url)
            guard generation == syncGeneration, attempt == syncAttempt, lastSync == lastSyncedAt, !isSyncing, phase != .conflict else { return }
            lastBackup = snapshot.map(ICloudBackupSummary.init(snapshot:))
            if case .error = phase { return }
            phase = .ready
            lastError = nil
        } catch {
            guard !error.isCancellation, !Task.isCancelled else { return }
            guard generation == syncGeneration, attempt == syncAttempt, lastSync == lastSyncedAt, !isSyncing, phase != .conflict else { return }
            setFailure(error)
        }
    }

    public func syncNow() async {
        guard isEnabled else {
            phase = .disabled
            return
        }
        await runSync(retryOnLocalChange: true) {
            try await self.reconcile()
        }
    }

    @discardableResult
    public func backUpNow(replacing confirmation: BackupConfirmation? = nil) async -> BackupConfirmation? {
        guard isEnabled else {
            phase = .disabled
            return nil
        }
        var requestedConfirmation: BackupConfirmation?
        await runSync(manual: true) {
            let (url, cloud) = try await loadCloudSnapshot()
            let local = localState
            let content = try await currentContent(basedOn: local)
            let checksum = try ICloudBackupSnapshot.checksum(for: content)
            do {
                if let confirmation {
                    guard confirmation.url == url, confirmation.generation == syncGeneration,
                          confirmation.snapshot == cloud else {
                        throw SyncInterruption.cloudBackupChanged(cloud)
                    }
                } else if let cloud {
                    let cloudChecksum = try ICloudBackupSnapshot.checksum(for: cloud.content)
                    guard cloudChecksum == checksum || state.lastSyncedChecksum == cloudChecksum else {
                        throw SyncInterruption.cloudBackupChanged(cloud)
                    }
                }
                try await upload(content, checksum: checksum, replacing: cloud, to: url)
            } catch SyncInterruption.cloudBackupChanged(let current) {
                try Task.checkCancellation()
                try ensureEnabled()
                requestedConfirmation = current.map { BackupConfirmation(snapshot: $0, url: url, generation: syncGeneration) }
                throw SyncInterruption.cloudBackupChanged(current)
            }
        }
        return requestedConfirmation
    }

    public func restoreNow() async {
        guard isEnabled else {
            phase = .disabled
            return
        }
        await runSync(manual: true) {
            try self.ensureEnabled()
            let local = self.localState
            let (_, snapshot) = try await self.loadCloudSnapshot()
            guard let snapshot else {
                throw ICloudBackupError.missingBackup
            }
            let cloudChecksum = try ICloudBackupSnapshot.checksum(for: snapshot.content)
            try await self.apply(snapshot, replacing: local)
            self.updateSyncedState(
                snapshot: snapshot,
                checksum: cloudChecksum
            )
        }
    }

    private func loadCloudSnapshot() async throws -> (url: URL, snapshot: ICloudBackupSnapshot?) {
        try ensureEnabled()
        let url = try await backupURL()
        try ensureEnabled()
        let snapshot = try await readSnapshot(url)
        try ensureEnabled()
        lastBackup = snapshot.map(ICloudBackupSummary.init(snapshot:))
        return (url, snapshot)
    }

    func reconcile() async throws {
        let (url, cloudSnapshot) = try await loadCloudSnapshot()
        let local = localState
        let localContent = try await currentContent(basedOn: local)
        let localChecksum = try ICloudBackupSnapshot.checksum(for: localContent)

        guard let cloudSnapshot else {
            try await upload(localContent, checksum: localChecksum, replacing: nil, to: url)
            return
        }

        let cloudChecksum = try ICloudBackupSnapshot.checksum(for: cloudSnapshot.content)
        if localChecksum == cloudChecksum {
            updateSyncedState(snapshot: cloudSnapshot, checksum: cloudChecksum)
            return
        }

        guard let lastSyncedChecksum = state.lastSyncedChecksum else {
            throw ICloudBackupError.conflict
        }
        if lastSyncedChecksum == localChecksum {
            try await apply(cloudSnapshot, replacing: local)
            updateSyncedState(snapshot: cloudSnapshot, checksum: cloudChecksum)
        } else if lastSyncedChecksum == cloudChecksum {
            try await upload(localContent, checksum: localChecksum, replacing: cloudSnapshot, to: url)
        } else {
            throw ICloudBackupError.conflict
        }
    }

    private func upload(
        _ content: ICloudBackupContent,
        checksum: String,
        replacing expected: ICloudBackupSnapshot?,
        to url: URL
    ) async throws {
        try ensureEnabled()
        let snapshot = ICloudBackupSnapshot(
            sourceDeviceID: state.deviceID,
            appVersion: Self.appVersion,
            content: content
        )
        let permit = OSAllocatedUnfairLock(initialState: true)
        pendingUpload = permit
        defer { pendingUpload = nil }
        try await withTaskCancellationHandler {
            try await Self.writeSnapshot(snapshot, replacing: expected, to: url, permit: permit)
        } onCancel: {
            permit.withLock { $0 = false }
        }
        try ensureEnabled()
        updateSyncedState(snapshot: snapshot, checksum: checksum)
    }

    /// Throws when sync was disabled or re-toggled since the current
    /// attempt began. Called after every await and before every cloud
    /// read/write side effect.
    private func ensureEnabled() throws {
        guard isEnabled, activeSyncGeneration == syncGeneration else {
            throw SyncInterruption.disabled
        }
    }

    private var localState: LocalState {
        LocalState(profiles: profiles.profiles, runtime: runtime.snapshot, host: host.snapshot.backupCopy)
    }

    private func ensureCurrent(_ expected: LocalState) throws {
        try ensureEnabled()
        guard localState == expected else { throw SyncInterruption.localDataChanged }
    }

    private func currentContent(basedOn local: LocalState) async throws -> ICloudBackupContent {
        guard profiles.hasReadableCatalog() else { throw ICloudBackupError.unreadableProfileCatalog }
        let entries: [ICloudBackupProfile]
        do {
            entries = try await Self.profileEntries(from: local.profiles, in: profileDirectory)
        } catch {
            try ensureCurrent(local)
            throw error
        }
        try ensureCurrent(local)
        guard profiles.hasReadableCatalog() else { throw ICloudBackupError.unreadableProfileCatalog }
        return ICloudBackupContent(runtimeSettings: local.runtime, hostSettings: local.host, profiles: entries)
    }

    private func apply(_ snapshot: ICloudBackupSnapshot, replacing local: LocalState) async throws {
        try ensureCurrent(local)
        let contentsByID = try Self.validatedContents(of: snapshot)
        try await profiles.replaceAll(
            with: snapshot.content.profiles.map(\.profile),
            contentsByID: contentsByID,
            activeProfileID: snapshot.content.runtimeSettings.activeProfileID,
            validateYAML: validateRestoreYAML,
            beforeInstall: { try ensureCurrent(local) },
            commitSettings: { [self] selection in
                var runtimeSettings = snapshot.content.runtimeSettings
                runtimeSettings.activeProfileID = selection
                var hostSettings = snapshot.content.hostSettings
                hostSettings.webEditor = host.webEditor
                hostSettings.automaticallyUpdatesProfiles = host.automaticallyUpdatesProfiles
                try host.replace(with: hostSettings) {
                    try runtime.replace(with: runtimeSettings)
                }
            }
        )
        try ensureEnabled()
    }

    private func updateSyncedState(snapshot: ICloudBackupSnapshot, checksum: String) {
        state.lastSyncedChecksum = checksum
        state.lastSyncedAt = Date()
        lastSyncedAt = state.lastSyncedAt
        lastBackup = ICloudBackupSummary(snapshot: snapshot)
        persistState()
    }

    private func persistState() {
        JSONFileStore.saveOrLog(state, to: statePath, category: "ICloudBackupStore")
    }

    private func installObserversIfNeeded() {
        guard observerTokens.isEmpty else { return }
        let center = NotificationCenter.default
        let notifications: [(Notification.Name, AnyObject?)] = [
            (ProfileStore.catalogDidChange, nil),
            (ProfileStore.activeContentDidChange, nil),
            (AppConfiguration.runtimeSettingsDidChange, nil),
            (AppConfiguration.runtimeLogLevelDidChange, nil),
            (AppConfiguration.hostSettingsDidChange, nil),
            (RuntimeSettings.startupPreferencesDidChange, runtime),
        ]
        observerTokens = notifications.map { name, object in
            center.addObserver(forName: name, object: object, queue: nil) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleSync()
                }
            }
        }
    }

    private func scheduleSync() {
        guard isEnabled else { return }
        scheduledSyncTask?.cancel()
        scheduledSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.syncNow()
        }
    }

    func setFailure(_ error: Error) {
        switch error as? ICloudBackupError {
        case .conflict: phase = .conflict
        case .unavailable: phase = .unavailable
        default: phase = .error(error.localizedDescription)
        }
        lastError = error.localizedDescription
    }
}

private struct ICloudSyncState: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var deviceID: UUID
    var lastSyncedChecksum: String?
    var lastSyncedAt: Date?

    static let defaults = ICloudSyncState(
        isEnabled: false,
        deviceID: UUID(),
        lastSyncedChecksum: nil,
        lastSyncedAt: nil
    )
}
