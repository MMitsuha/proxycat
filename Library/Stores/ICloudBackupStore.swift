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

    public private(set) var phase: ICloudBackupPhase
    public private(set) var isSyncing = false
    public private(set) var lastBackup: ICloudBackupSummary?
    public private(set) var lastSyncedAt: Date?
    public private(set) var lastError: String?

    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var state: ICloudSyncState
    @ObservationIgnored private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var scheduledSyncTask: Task<Void, Never>?
    @ObservationIgnored private var autoSyncTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var manualWaiters: [SyncWaiter] = []
    /// Set when a sync request arrives while another is running; the
    /// active run folds it in with a follow-up reconcile instead of
    /// dropping the change until some unrelated event triggers a sync.
    @ObservationIgnored private var needsSync = false
    /// Bumped whenever `isEnabled` flips so in-flight work can detect
    /// that the user turned sync off (or off-and-on).
    @ObservationIgnored private var syncGeneration = 0
    @ObservationIgnored private var activeSyncGeneration: Int?
    /// Monotonic counter incremented whenever `runSync` starts or finishes
    /// so `refreshStatus()` never overwrites results of an interleaved sync.
    @ObservationIgnored private var syncAttempt = 0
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

    @MainActor
    private final class SyncWaiter {
        let id = UUID()
        var continuation: CheckedContinuation<Void, Never>?
        var granted = false
    }

    private enum SyncInterruption: Error {
        case disabled
        case localDataChanged
        case cloudBackupChanged(ICloudBackupSnapshot?)
    }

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

    private func reconcile() async throws {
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

    private func launchAutoSync() {
        let id = UUID()
        autoSyncTasks[id] = Task { [weak self] in
            defer { self?.autoSyncTasks[id] = nil }
            await self?.syncNow()
        }
    }

    private func cancelAutomaticSyncs() {
        scheduledSyncTask?.cancel()
        scheduledSyncTask = nil
        let tasks = autoSyncTasks.values
        autoSyncTasks.removeAll()
        for task in tasks {
            task.cancel()
        }
    }

    private func cancelManualWaiter(id: UUID) {
        guard let index = manualWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = manualWaiters.remove(at: index)
        let continuation = waiter.continuation
        waiter.continuation = nil
        continuation?.resume()
    }

    private func cancelAllManualWaiters() {
        let waiters = manualWaiters
        manualWaiters.removeAll()
        for waiter in waiters {
            let continuation = waiter.continuation
            waiter.continuation = nil
            continuation?.resume()
        }
    }

    private func acquireManualSyncTurn() async -> Bool {
        guard !Task.isCancelled, isEnabled else {
            if !isEnabled { phase = .disabled }
            return false
        }
        if !isSyncing, manualWaiters.isEmpty {
            isSyncing = true
            return true
        }
        let requestGeneration = syncGeneration
        let waiter = SyncWaiter()
        let waiterID = waiter.id
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, isEnabled, requestGeneration == syncGeneration else {
                    continuation.resume()
                    return
                }
                waiter.continuation = continuation
                manualWaiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelManualWaiter(id: waiterID)
            }
        }
        guard waiter.granted else { return false }
        guard !Task.isCancelled, isEnabled, requestGeneration == syncGeneration else {
            releaseSyncBaton(handOffQueuedSync: isEnabled && needsSync)
            return false
        }
        return true
    }

    private func releaseSyncBaton(handOffQueuedSync: Bool) {
        if isEnabled, !manualWaiters.isEmpty {
            let next = manualWaiters.removeFirst()
            next.granted = true
            let continuation = next.continuation
            next.continuation = nil
            continuation?.resume()
            return
        }
        isSyncing = false
        needsSync = false
        if !isEnabled {
            cancelAllManualWaiters()
            phase = .disabled
            return
        }
        if phase == .syncing {
            phase = .ready
        }
        if handOffQueuedSync {
            // A cancelled task cannot service another caller's request.
            // Reconcile fresh data without replaying a manual backup or restore.
            launchAutoSync()
        }
    }

    private func runSync(
        manual: Bool = false,
        retryOnLocalChange: Bool = false,
        _ operation: () async throws -> Void
    ) async {
        guard !Task.isCancelled else { return }
        guard isEnabled else {
            needsSync = false
            phase = .disabled
            return
        }
        if manual {
            // Explicit user backup/restore must supersede pending automatic syncs
            // and wait for any active sync instead of folding into reconcile().
            cancelAutomaticSyncs()
            guard await acquireManualSyncTurn() else { return }
        } else {
            guard !isSyncing, manualWaiters.isEmpty else {
                // Don't drop the request: fold it into a follow-up reconcile
                // once the current attempt finishes.
                needsSync = true
                return
            }
            isSyncing = true
        }

        syncAttempt &+= 1
        phase = .syncing
        var handOffQueuedSync = false
        defer {
            activeSyncGeneration = nil
            syncAttempt &+= 1
            releaseSyncBaton(handOffQueuedSync: handOffQueuedSync)
        }

        var firstAttempt = true
        while true {
            guard !Task.isCancelled else {
                handOffQueuedSync = needsSync
                phase = isEnabled ? .ready : .disabled
                return
            }
            needsSync = false
            activeSyncGeneration = syncGeneration
            var completed = false
            let canRetry = retryOnLocalChange || !firstAttempt
            do {
                if firstAttempt {
                    try await operation()
                } else {
                    // A request arrived while the original operation ran.
                    // Reconcile instead of repeating a user-initiated
                    // restore/backup against a newer local state.
                    try await reconcile()
                }
                completed = true
                firstAttempt = false
            } catch SyncInterruption.disabled {
                // The user disabled sync (or toggled it off and on)
                // while this attempt was in flight. Fall through so a
                // re-enable can still pick up pending work.
                firstAttempt = false
            } catch SyncInterruption.localDataChanged {
                if Task.isCancelled {
                    handOffQueuedSync = needsSync
                    phase = isEnabled ? .ready : .disabled
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    guard canRetry, manualWaiters.isEmpty else {
                        if !canRetry {
                            setFailure(ICloudBackupError.conflict)
                        }
                        return
                    }
                    firstAttempt = false
                    // A local-change retry belongs to this task, unlike a queued request.
                    continue
                }
                firstAttempt = false
            } catch SyncInterruption.cloudBackupChanged(let current) {
                if Task.isCancelled {
                    handOffQueuedSync = needsSync
                    phase = isEnabled ? .ready : .disabled
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    lastBackup = current.map(ICloudBackupSummary.init(snapshot:))
                    setFailure(ICloudBackupError.conflict)
                    return
                }
                firstAttempt = false
            } catch {
                if error.isCancellation || Task.isCancelled {
                    handOffQueuedSync = needsSync
                    phase = isEnabled ? .ready : .disabled
                    return
                }
                if isEnabled, activeSyncGeneration == syncGeneration {
                    setFailure(error)
                    return
                }
                firstAttempt = false
            }

            guard isEnabled else {
                phase = .disabled
                return
            }
            if !manualWaiters.isEmpty {
                if completed {
                    phase = .ready
                    lastError = nil
                }
                return
            }
            guard needsSync else {
                phase = .ready
                if completed {
                    lastError = nil
                }
                return
            }
            // Loop again with a fresh generation check.
        }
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
            commitSettings: { selection in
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
        state.lastCloudSnapshotID = snapshot.id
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

    private func setFailure(_ error: Error) {
        switch error as? ICloudBackupError {
        case .conflict: phase = .conflict
        case .unavailable: phase = .unavailable
        default: phase = .error(error.localizedDescription)
        }
        lastError = error.localizedDescription
    }

    private nonisolated static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    private nonisolated static func validatedContents(of snapshot: ICloudBackupSnapshot) throws -> [UUID: String] {
        guard snapshot.schemaVersion == ICloudBackupSnapshot.currentSchemaVersion else {
            throw ICloudBackupError.unsupportedVersion(snapshot.schemaVersion)
        }
        let profiles = snapshot.content.profiles.map(\.profile)
        try ProfileStore.validateProfileIdentities(profiles)
        for profile in profiles {
            try ICloudBackupProfile.validateRemoteURL(profile.remoteURL)
        }
        return Dictionary(uniqueKeysWithValues: snapshot.content.profiles.map { ($0.profile.id, $0.yaml) })
    }

    private nonisolated static func profileEntries(from profiles: [Profile], in directory: URL) async throws -> [ICloudBackupProfile] {
        try await Task.detached(priority: .userInitiated) {
            // Never follow a linked catalog or profile into private storage.
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw ICloudBackupError.unreadableProfileCatalog
            }
            return try profiles.map { profile in
                let url = directory.appendingPathComponent(profile.fileName)
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ICloudBackupError.unreadableProfileCatalog
                }
                let yaml = try String(contentsOf: url, encoding: .utf8)
                return try ICloudBackupProfile(validating: profile, yaml: yaml)
            }
        }.value
    }

    private nonisolated static func backupFileURL() async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard fm.ubiquityIdentityToken != nil else {
                throw ICloudBackupError.unavailable
            }
            guard let container = fm.url(forUbiquityContainerIdentifier: AppConfiguration.iCloudContainerID) else {
                throw ICloudBackupError.unavailable
            }
            let directory = container
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("ProxyCat", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent(AppConfiguration.iCloudBackupFileName)
        }.value
    }

    nonisolated static func readSnapshotIfExists(at url: URL) async throws -> ICloudBackupSnapshot? {
        try await Task.detached(priority: .userInitiated) {
            // A cloud-only item may have no local file until a coordinated read
            // downloads it. Only confirmed absence may trigger a first upload.
            let snapshot: ICloudBackupSnapshot?
            do {
                snapshot = try NSFileCoordinator.coordinateRead(at: url) { try readSnapshot(at: $0) }
            } catch where error.isFileNotFound {
                return nil
            }
            // Validate outside file coordination. A rejected profile must never look like an absent backup.
            return try validatedSnapshot(snapshot)
        }.value
    }

    private nonisolated static func validatedSnapshot(_ snapshot: ICloudBackupSnapshot?) throws -> ICloudBackupSnapshot? {
        guard let snapshot else { return nil }
        _ = try validatedContents(of: snapshot)
        for entry in snapshot.content.profiles {
            _ = try ProfileStore.validateYAMLSynchronously(entry.yaml)
        }
        return snapshot
    }

    private nonisolated static func readSnapshot(at url: URL) throws -> ICloudBackupSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where error.isFileNotFound {
            return nil
        }
        return try ICloudBackupSnapshot.decoder.decode(ICloudBackupSnapshot.self, from: data)
    }

    private nonisolated static func writeSnapshot(
        _ snapshot: ICloudBackupSnapshot,
        replacing expected: ICloudBackupSnapshot?,
        to url: URL,
        permit: OSAllocatedUnfairLock<Bool>
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try validatedContents(of: snapshot)
            let data = try ICloudBackupSnapshot.fileEncoder.encode(snapshot)
            do {
                try NSFileCoordinator.coordinateWrite(at: url) { locatedURL in
                    let current = try readSnapshot(at: locatedURL)
                    guard current == expected else { throw SyncInterruption.cloudBackupChanged(current) }
                    // Revocation and publication are mutually exclusive. Coordination,
                    // reading and encoding can all block without holding this lock.
                    try permit.withLock { allowed in
                        guard allowed else { throw SyncInterruption.disabled }
                        try data.write(to: locatedURL, options: .atomic)
                    }
                }
            } catch SyncInterruption.cloudBackupChanged(let current) {
                // Only offer to replace a valid backup. Release coordination before running the core.
                throw SyncInterruption.cloudBackupChanged(try validatedSnapshot(current))
            }
        }.value
    }
}

private struct ICloudSyncState: Codable, Equatable, Sendable {
    var isEnabled: Bool
    var deviceID: UUID
    var lastSyncedChecksum: String?
    var lastSyncedAt: Date?
    var lastCloudSnapshotID: UUID?

    static let defaults = ICloudSyncState(
        isEnabled: false,
        deviceID: UUID(),
        lastSyncedChecksum: nil,
        lastSyncedAt: nil,
        lastCloudSnapshotID: nil
    )
}
