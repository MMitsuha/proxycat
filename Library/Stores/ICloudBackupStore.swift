import Foundation
import Observation

@MainActor @Observable
public final class ICloudBackupStore {
    public static let shared = ICloudBackupStore()

    public var isEnabled: Bool {
        didSet {
            guard loaded, isEnabled != oldValue else { return }
            state.isEnabled = isEnabled
            persistState()
            // Any in-flight sync checks this generation before every
            // side effect, so turning sync off aborts it instead of
            // letting a stale reconcile still upload or overwrite.
            syncGeneration &+= 1
            if isEnabled {
                installObserversIfNeeded()
                Task { await syncNow() }
            } else {
                scheduledSyncTask?.cancel()
                needsSync = false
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
    /// Set when a sync request arrives while another is running; the
    /// active run folds it in with a follow-up reconcile instead of
    /// dropping the change until some unrelated event triggers a sync.
    @ObservationIgnored private var needsSync = false
    /// Bumped whenever `isEnabled` flips so in-flight work can detect
    /// that the user turned sync off (or off-and-on).
    @ObservationIgnored private var syncGeneration = 0
    @ObservationIgnored private var activeSyncGeneration: Int?
    @ObservationIgnored private let statePath: String
    @ObservationIgnored private let profileDirectory: URL
    @ObservationIgnored private let profiles: ProfileStore
    @ObservationIgnored private let runtime: RuntimeSettings
    @ObservationIgnored private let host: HostSettingsStore
    @ObservationIgnored private let backupURL: @MainActor () async throws -> URL
    @ObservationIgnored private let readSnapshot: @MainActor (URL) async throws -> ICloudBackupSnapshot?
    @ObservationIgnored private let validateRestoreYAML: @Sendable (String) async throws -> Void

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
    @ObservationIgnored private let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "ICloudBackupStore")

    init(
        statePath: String = FilePath.iCloudSyncStateFilePath,
        profileDirectory: URL = FilePath.profilesDirectory,
        profiles: ProfileStore = .shared,
        runtime: RuntimeSettings = .shared,
        host: HostSettingsStore = .shared,
        backupURL: @escaping @MainActor () async throws -> URL = { try await ICloudBackupStore.backupFileURL() },
        readSnapshot: @escaping @MainActor (URL) async throws -> ICloudBackupSnapshot? = ICloudBackupStore.readSnapshotIfExists(at:),
        validateRestoreYAML: @escaping @Sendable (String) async throws -> Void = { _ = try await ProfileStore.validateYAML($0) }
    ) {
        self.statePath = statePath
        self.profileDirectory = profileDirectory
        self.profiles = profiles
        self.runtime = runtime
        self.host = host
        self.backupURL = backupURL
        self.readSnapshot = readSnapshot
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
        Task { await syncNow() }
    }

    public func refreshStatus() async {
        guard isEnabled else {
            phase = .disabled
            return
        }

        guard !isSyncing, phase != .conflict else { return }
        let generation = syncGeneration
        let lastSync = lastSyncedAt
        do {
            let url = try await backupURL()
            guard generation == syncGeneration else { return }
            let snapshot = try await readSnapshot(url)
            guard generation == syncGeneration, lastSync == lastSyncedAt, !isSyncing, phase != .conflict else { return }
            lastBackup = snapshot.map(ICloudBackupSummary.init(snapshot:))
            phase = .ready
            lastError = nil
        } catch {
            guard generation == syncGeneration, lastSync == lastSyncedAt, !isSyncing, phase != .conflict else { return }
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
        await runSync {
            try ensureEnabled()
            let url = try await backupURL()
            try ensureEnabled()
            let cloud = try await readSnapshot(url)
            try ensureEnabled()
            lastBackup = cloud.map(ICloudBackupSummary.init(snapshot:))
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
                    guard try cloudChecksum == checksum || ICloudBackupSnapshot.matchesPreviousChecksum(
                        state.lastSyncedChecksum, content: cloud.content, checksum: cloudChecksum
                    ) else {
                        throw SyncInterruption.cloudBackupChanged(cloud)
                    }
                }
                try await upload(content, checksum: checksum, replacing: cloud, to: url)
            } catch SyncInterruption.cloudBackupChanged(let current) {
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
        await runSync {
            try self.ensureEnabled()
            let local = self.localState
            let url = try await self.backupURL()
            try self.ensureEnabled()
            let snapshot = try await self.readSnapshot(url)
            try self.ensureEnabled()
            guard let snapshot else {
                throw ICloudBackupError.missingBackup
            }
            let cloudChecksum = try ICloudBackupSnapshot.checksum(for: snapshot.content)
            self.lastBackup = ICloudBackupSummary(snapshot: snapshot)
            try await self.apply(snapshot, replacing: local)
            self.updateSyncedState(
                snapshot: snapshot,
                checksum: cloudChecksum
            )
        }
    }

    private func reconcile() async throws {
        try ensureEnabled()
        let url = try await backupURL()
        try ensureEnabled()
        let cloudSnapshot = try await readSnapshot(url)
        try ensureEnabled()
        lastBackup = cloudSnapshot.map(ICloudBackupSummary.init(snapshot:))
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
        if try ICloudBackupSnapshot.matchesPreviousChecksum(lastSyncedChecksum, content: localContent, checksum: localChecksum) {
            try await apply(cloudSnapshot, replacing: local)
            updateSyncedState(snapshot: cloudSnapshot, checksum: cloudChecksum)
        } else if try ICloudBackupSnapshot.matchesPreviousChecksum(lastSyncedChecksum, content: cloudSnapshot.content, checksum: cloudChecksum) {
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
        try await Self.writeSnapshot(snapshot, replacing: expected, to: url)
        try ensureEnabled()
        updateSyncedState(snapshot: snapshot, checksum: checksum)
    }

    private func runSync(retryOnLocalChange: Bool = false, _ operation: () async throws -> Void) async {
        guard isEnabled else {
            needsSync = false
            phase = .disabled
            return
        }
        guard !isSyncing else {
            // Don't drop the request: fold it into a follow-up reconcile
            // once the current attempt finishes.
            needsSync = true
            return
        }

        isSyncing = true
        phase = .syncing
        defer {
            isSyncing = false
            activeSyncGeneration = nil
        }

        var firstAttempt = true
        while true {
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
                guard canRetry else {
                    setFailure(ICloudBackupError.conflict)
                    return
                }
                firstAttempt = false
                needsSync = true
            } catch SyncInterruption.cloudBackupChanged(let current) {
                guard isEnabled, activeSyncGeneration == syncGeneration else { return }
                lastBackup = current.map(ICloudBackupSummary.init(snapshot:))
                setFailure(ICloudBackupError.conflict)
                return
            } catch {
                setFailure(error)
                return
            }

            guard isEnabled else {
                phase = .disabled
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
        guard JSONFileStore.saveOrLog(
            state,
            to: statePath,
            category: "ICloudBackupStore"
        ) else {
            logger.error("Failed to persist iCloud sync state")
            return
        }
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
        if error as? ICloudBackupError == .conflict {
            phase = .conflict
        } else if error as? ICloudBackupError == .unavailable {
            phase = .unavailable
        } else {
            phase = .error(error.localizedDescription)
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
        return Dictionary(uniqueKeysWithValues: snapshot.content.profiles.map { ($0.profile.id, $0.yaml) })
    }

    private nonisolated static func profileEntries(from profiles: [Profile], in directory: URL) async throws -> [ICloudBackupProfile] {
        try await Task.detached(priority: .userInitiated) {
            try profiles.map { profile in
                let url = directory.appendingPathComponent(profile.fileName)
                let yaml = try String(contentsOf: url, encoding: .utf8)
                return ICloudBackupProfile(profile: profile, yaml: yaml)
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
            var coordinationError: NSError?
            var read = Result<ICloudBackupSnapshot?, Error>.failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { locatedURL in
                read = Result { try readSnapshot(at: locatedURL) }
            }
            do {
                if let coordinationError { throw coordinationError }
                return try read.get()
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
        }.value
    }

    private nonisolated static func readSnapshot(at url: URL) throws -> ICloudBackupSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
        let snapshot = try ICloudBackupSnapshot.decoder.decode(ICloudBackupSnapshot.self, from: data)
        _ = try validatedContents(of: snapshot)
        return snapshot
    }

    private nonisolated static func writeSnapshot(
        _ snapshot: ICloudBackupSnapshot,
        replacing expected: ICloudBackupSnapshot?,
        to url: URL
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try validatedContents(of: snapshot)
            let data = try ICloudBackupSnapshot.fileEncoder.encode(snapshot)
            var coordinationError: NSError?
            var write = Result<Void, Error>.failure(CocoaError(.fileWriteUnknown))
            NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { locatedURL in
                write = Result {
                    let current = try readSnapshot(at: locatedURL)
                    guard current == expected else { throw SyncInterruption.cloudBackupChanged(current) }
                    try data.write(to: locatedURL, options: .atomic)
                }
            }
            if let coordinationError { throw coordinationError }
            try write.get()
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
