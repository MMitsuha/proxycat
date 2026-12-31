import Foundation
import Observation

/// File-based profile catalog stored in the shared app-group container.
/// Each profile is one YAML file in `Profiles/` plus a metadata index at
/// `Profiles/index.json`. The active profile UUID lives in
/// `runtime_settings.json` (see `RuntimeSettings`) — this store mirrors
/// it for SwiftUI observation but doesn't own the persistence. No
/// CoreData / GRDB dependency to keep the binary small.
@MainActor @Observable
public final class ProfileStore {
    public static let shared = ProfileStore(
        requiresProfile: { ExtensionProfile.shared.requiresActiveProfile }, subscriptionAlerts: SubscriptionAlerts(),
        comparisons: .shared
    )

    /// Posted whenever the active profile selection changes, or the
    /// active profile's YAML on disk is rewritten. Picked up by
    /// `SettingsChangeCoordinator` (composed inside
    /// `ExtensionEnvironment`), which fires a reload command so
    /// the running tunnel hot-applies the new config without a full
    /// restart.
    public static let activeContentDidChange = Notification.Name("io.proxycat.ProfileStore.activeContentDidChange")
    public static let catalogDidChange = Notification.Name("io.proxycat.ProfileStore.catalogDidChange")

    private static let automaticUpdateInterval: TimeInterval = 24 * 60 * 60

    public private(set) var profiles: [Profile] = []
    public private(set) var failedSubscriptionUpdates: Set<UUID> = []
    /// Mirror of `runtime.activeProfileID`. Read-only
    /// from outside; mutate exclusively through `setActive` / `delete`
    /// so RuntimeSettings (the cross-process source of truth) stays
    /// in sync. A SwiftUI binding writing this directly would silently
    /// lose persistence.
    public private(set) var activeProfileID: UUID?

    @ObservationIgnored private let root: URL
    @ObservationIgnored private let runtime: RuntimeSettings
    @ObservationIgnored private let requiresProfile: @MainActor () -> Bool
    @ObservationIgnored private let subscriptionAlerts: SubscriptionAlerts?
    @ObservationIgnored private let comparisons: RuleComparisonStore?
    private var directory: URL { root.appendingPathComponent("Profiles", isDirectory: true) }
    private var indexURL: URL { directory.appendingPathComponent(AppConfiguration.profileIndexFileName) }
    @ObservationIgnored private let logger = ProxyCatLogger(
        subsystem: "io.proxycat.Library",
        category: "ProfileStore"
    )

    @ObservationIgnored private var restoreGeneration = 0
    @ObservationIgnored private var isRestoring = false
    @ObservationIgnored private var catalogLoaded = false
    @ObservationIgnored private var isSeeding = false

    init(root: URL = FilePath.coreDirectory, runtime: RuntimeSettings = .shared,
         requiresProfile: @escaping @MainActor () -> Bool = { false }, subscriptionAlerts: SubscriptionAlerts? = nil,
         comparisons: RuleComparisonStore? = nil) {
        self.comparisons = comparisons
        self.root = root
        self.runtime = runtime
        self.requiresProfile = requiresProfile
        self.subscriptionAlerts = subscriptionAlerts
        reload()
    }

    public func reload() {
        guard !isRestoring else { return }
        catalogLoaded = false
        guard ProfileStoreDirectoryRecovery.recover(root: root) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            logger.error("Could not access profile directory: \(error.localizedDescription)")
            return
        }
        do {
            profiles = try readCatalog() ?? []
        } catch {
            logger.error("Could not read profile index at \(indexURL.path): \(error.localizedDescription)")
            return
        }
        // RuntimeSettings is the single source of truth across host /
        // extension. Repair it when the stored id is missing from the
        // index; otherwise SwiftUI would show the first profile as
        // selected while the extension still reads the stale id from disk.
        let storedID = runtime.activeProfileID
        let repairedID = Self.repairedActiveProfileID(profiles: profiles, storedID: storedID)
        do {
            try runtime.setActiveProfileID(repairedID)
            activeProfileID = repairedID
            catalogLoaded = true
            subscriptionAlerts?.reconcile(profiles)
            comparisons?.reconcile(profiles)
        } catch {
            logger.error("Could not repair active profile: \(error.localizedDescription)")
            activeProfileID = runtime.activeProfileID
        }
    }

    public var active: Profile? {
        guard let id = activeProfileID else { return nil }
        return profiles.first(where: { $0.id == id })
    }

    func hasReadableCatalog() -> Bool {
        guard catalogLoaded else { return false }
        do {
            if let catalog = try readCatalog() {
                return catalog == profiles
            }
            let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            return profiles.isEmpty && !entries.contains {
                $0.lastPathComponent == indexURL.lastPathComponent || $0.isYAMLFile
            }
        } catch {
            return false
        }
    }

    private func readCatalog() throws -> [Profile]? {
        guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data: Data
        do {
            guard try indexURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
            data = try Data(contentsOf: indexURL)
        } catch where error.isFileNotFound {
            return nil
        }
        let catalog = try JSONDecoder().decode([Profile].self, from: data)
        try Self.validateProfileIdentities(catalog)
        return catalog
    }

    private func checkWritable() throws {
        guard !isRestoring else { throw CancellationError() }
        if !catalogLoaded { reload() }
        guard catalogLoaded else { throw CocoaError(.fileReadCorruptFile) }
    }

    public func setActive(_ profile: Profile) throws {
        guard try select(profile) else { return }
        NotificationCenter.default.post(name: Self.activeContentDidChange, object: self)
    }

    /// Callers that await a reload directly must not also queue a notification-driven reload.
    @discardableResult
    func select(_ profile: Profile) throws -> Bool {
        try checkWritable()
        guard profiles.contains(where: { $0.id == profile.id }) else { throw ProfileError.profileDeleted }
        guard activeProfileID != profile.id else { return false }
        try runtime.setActiveProfileID(profile.id)
        activeProfileID = profile.id
        NotificationCenter.default.post(name: Self.catalogDidChange, object: self)
        return true
    }

    /// Reads a profile's YAML off the main actor. Editor surfaces call
    /// this instead of reimplementing the detached-read dance.
    public nonisolated static func readYAML(of profile: Profile) async throws -> String {
        try await readYAML(at: FilePath.profileURL(named: profile.fileName))
    }

    func readCurrentYAML(of profile: Profile) async throws -> String {
        let yaml = try await Self.readYAML(at: directory.appendingPathComponent(profile.fileName))
        guard profiles.contains(profile) else { throw ProfileError.contentChanged }
        return yaml
    }

    private nonisolated static func readYAML(at url: URL) async throws -> String {
        return try await Task.detached(priority: .userInitiated) {
            try String(contentsOf: url, encoding: .utf8)
        }.value
    }

    /// Overwrites a profile's YAML and bumps its `lastUpdated`. If
    /// `name` is provided and differs from the current entry, renames
    /// in the same persist so the editor's "save YAML + rename" path
    /// can't half-succeed.
    ///
    /// Validates with the meow-rs parser before writing so callers like
    /// `refreshRemote` can't replace a working profile with an
    /// unparseable response from a flaky subscription server.
    ///
    /// The YAML write itself runs on a detached task: profile YAMLs can
    /// be 100KB–1MB for large rule sets, and a synchronous write on the
    /// MainActor would visibly hitch the editor's save action.
    public func updateContent(of profile: Profile, yaml: String, name: String? = nil, expectedYAML: String? = nil) async throws {
        let generation = restoreGeneration
        let validated = try await Self.validateYAML(yaml)
        try await saveContent(validated, of: profile, name: name, generation: generation, expectedYAML: expectedYAML)
    }

    public func updateContent(of profile: Profile, validatedYAML: ValidatedProfileYAML, name: String? = nil,
                              expectedYAML: String? = nil) async throws {
        try await saveContent(validatedYAML, of: profile, name: name, generation: restoreGeneration,
                              expectedYAML: expectedYAML)
    }

    private func saveContent(
        _ yaml: ValidatedProfileYAML, of profile: Profile, name: String?, generation: Int,
        subscriptionUsage: SubscriptionUsage? = nil, expectedYAML: String? = nil
    ) async throws {
        let before = try profiles[currentIndex(for: profile, generation: generation)]
        if name != nil, before.name != profile.name { throw ProfileError.contentChanged }
        let destination = directory.appendingPathComponent(profile.fileName)
        var item = StagedItem(in: directory)
        let staging = item.url
        defer { item.cleanUp() }
        let capturePrevious = comparisons?.hasCases == true
        let (changed, previous) = try await Task.detached(priority: .userInitiated) { () throws -> (Bool, String?) in
            let existing: Data?
            if let expectedYAML {
                existing = try Data(contentsOf: destination)
                guard existing?.elementsEqual(expectedYAML.utf8) == true else { throw ProfileError.contentChanged }
            } else {
                existing = capturePrevious || subscriptionUsage != nil ? try? Data(contentsOf: destination) : nil
            }
            if subscriptionUsage != nil, existing?.elementsEqual(yaml.content.utf8) == true {
                return (false, yaml.content)
            }
            try Data(yaml.content.utf8).write(to: staging, options: .atomic)
            return (true, existing.flatMap { String(data: $0, encoding: .utf8) })
        }.value
        try Task.checkCancellation()
        let index = try currentIndex(for: profile, generation: generation)
        guard profiles[index] == before else {
            if expectedYAML != nil { throw ProfileError.contentChanged }
            throw CancellationError()
        }
        var updated = profiles
        updated[index].lastUpdated = .now
        if let subscriptionUsage {
            updated[index].subscriptionUsage = subscriptionUsage.following(before.subscriptionUsage)
        }
        if let name, !name.isEmpty { updated[index].name = name }
        if changed {
            try item.install(at: destination) {
                try JSONFileStore.save(updated, to: indexURL.path)
            }
        } else {
            try JSONFileStore.save(updated, to: indexURL.path)
        }
        if subscriptionUsage != nil { didRefresh(before, updated[index]) }
        comparisons?.schedule(profile: updated[index], subscription: subscriptionUsage != nil,
                              before: previous, after: yaml.content)
        publish(updated, active: activeProfileID, reloadActive: changed && profile.id == activeProfileID)
    }

    /// Seeds the bundled default profile on a truly fresh install.
    ///
    /// The check is intentionally "index file does not exist" rather than
    /// "catalog is empty": an existing empty index means the user deleted
    /// every profile, and we must not resurrect one behind their back.
    /// Failures are logged and retried on the next launch because the
    /// index is only written after a successful import.
    public func seedDefaultProfileIfNeeded() async {
        guard !isSeeding, (try? checkWritable()) != nil,
              !FileManager.default.fileExists(atPath: indexURL.path) else { return }
        isSeeding = true
        defer { isSeeding = false }
        guard let template = BundledAssets.defaultProfileYAML, !template.trimmed.isEmpty else { return }

        do {
            _ = try await importYAML(
                template,
                name: String(localized: "Default", bundle: .main)
            )
        } catch {
            logger.error("Could not seed default profile: \(error.localizedDescription)")
        }
    }

    /// Persists a new profile with the given YAML content. Validates with
    /// the meow-rs parser before writing so file/URL/share-sheet ingress
    /// paths can't seed the catalog with unparseable YAML, regardless of
    /// whether the caller validated interactively first.
    @discardableResult
    public func importYAML(_ content: String, name: String, remoteURL: URL? = nil) async throws -> Profile {
        let generation = restoreGeneration
        let validated = try await Self.validateYAML(content)
        guard generation == restoreGeneration else { throw CancellationError() }
        return try await importYAML(validated, name: name, remoteURL: remoteURL)
    }

    @discardableResult
    public func importYAML(
        _ validatedYAML: ValidatedProfileYAML, name: String, remoteURL: URL? = nil, automaticallyUpdates: Bool = true
    ) async throws -> Profile {
        try await install(validatedYAML, name: name, remoteURL: remoteURL, automaticallyUpdates: automaticallyUpdates)
    }

    private func install(
        _ validatedYAML: ValidatedProfileYAML, name: String, remoteURL: URL?, automaticallyUpdates: Bool,
        usage: SubscriptionUsage? = nil, defaults: SubscriptionValues? = nil
    ) async throws -> Profile {
        try checkWritable()
        let generation = restoreGeneration
        let id = UUID()
        var profile = Profile(
            id: id, name: name, fileName: id.uuidString + ".yaml", remoteURL: remoteURL,
            lastUpdated: remoteURL != nil ? .now : nil,
            automaticallyUpdates: automaticallyUpdates
        )
        profile.subscriptionUsage = usage
        profile.subscriptionDefaults = defaults == SubscriptionValues() ? nil : defaults
        var item = StagedItem(in: directory)
        let staging = item.url
        defer { item.cleanUp() }
        try await Task.detached(priority: .userInitiated) {
            try Data(validatedYAML.content.utf8).write(to: staging, options: .atomic)
        }.value
        try checkWritable()
        guard generation == restoreGeneration else { throw CancellationError() }
        let updated = profiles + [profile]
        let selection = activeProfileID ?? id
        try item.install(at: directory.appendingPathComponent(profile.fileName)) {
            try writeIndex(updated, active: selection)
        }
        publish(updated, active: selection)
        return profile
    }

    /// Read in selection order so the first profile owns conflicting definitions.
    @discardableResult
    public func importMerged(_ profiles: [Profile], name: String) async throws -> Profile {
        try await importMerged(profiles, name: name) { urls in
            try await Task.detached(priority: .userInitiated) {
                let sources = try urls.map { try String(contentsOf: $0, encoding: .utf8) }
                return try ProfileMerge.merge(sources: sources)
            }.value
        }
    }

    func importMerged(
        _ profiles: [Profile],
        name: String,
        mergeSources: ([URL]) async throws -> String
    ) async throws -> Profile {
        try checkWritable()
        let generation = restoreGeneration
        let urls = profiles.map { directory.appendingPathComponent($0.fileName) }
        let merged = try await mergeSources(urls)
        guard generation == restoreGeneration else { throw CancellationError() }
        return try await importYAML(merged, name: name)
    }

    /// Downloads, validates, and imports a remote profile in one pipeline.
    /// The validated token is passed directly into installation so the same
    /// fetched YAML is never parsed twice before being written.
    @discardableResult
    public func importRemote(from url: URL, name: String, automaticallyUpdates: Bool = true,
                             subscriptionDefaults: SubscriptionValues? = nil) async throws -> Profile {
        let generation = restoreGeneration
        let (validated, usage) = try await Self.fetchAndValidateRemote(url)
        guard generation == restoreGeneration else { throw CancellationError() }
        return try await install(validated, name: name, remoteURL: url, automaticallyUpdates: automaticallyUpdates,
                                 usage: usage, defaults: subscriptionDefaults)
    }

    /// Imports a YAML profile from a file URL, handling iOS security-scoped
    /// resource access. Used by both the in-app `.fileImporter` and the
    /// share-sheet `.onOpenURL` entry point.
    ///
    /// `startAccessingSecurityScopedResource()` returning `false` is not
    /// treated as fatal — iOS reports `false` for URLs already accessible
    /// to the app (e.g. files inside the app's own container). Letting
    /// `String(contentsOf:)` decide produces a more accurate error.
    @discardableResult
    public func importYAML(from url: URL) async throws -> Profile {
        let generation = restoreGeneration
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        let content = try await Self.readYAML(at: url)
        guard generation == restoreGeneration else { throw CancellationError() }
        let name = url.deletingPathExtension().lastPathComponent
        return try await importYAML(content, name: name)
    }

    /// Records each successful refresh and reloads the active profile only
    /// when its downloaded content differs from the file on disk. A usage
    /// check leaves local edits and the automatic YAML update cadence intact.
    public func refreshRemote(_ profile: Profile, usageOnly: Bool = false) async throws {
        try Task.checkCancellation()
        guard let url = profile.remoteURL else { throw ProfileError.notRemote }
        let generation = restoreGeneration
        let before = try profiles[currentIndex(for: profile, generation: generation)]
        do {
            let (validated, usage) = try await Self.fetchAndValidateRemote(url)
            try Task.checkCancellation()
            let index = try currentIndex(for: profile, generation: generation)
            guard profiles[index] == before else { throw CancellationError() }
            if usageOnly {
                var updated = profiles
                updated[index].subscriptionUsage = usage.following(before.subscriptionUsage)
                try JSONFileStore.save(updated, to: indexURL.path)
                didRefresh(before, updated[index])
                publish(updated, active: activeProfileID)
            } else {
                try await saveContent(validated, of: profile, name: nil, generation: generation, subscriptionUsage: usage)
            }
        } catch {
            if !error.isCancellation, !Task.isCancelled,
               generation == restoreGeneration, profiles.contains(before),
               failedSubscriptionUpdates.insert(profile.id).inserted {
                subscriptionAlerts?.updateFailed(for: profile.id)
            }
            throw error
        }
    }

    private func didRefresh(_ before: Profile, _ current: Profile) {
        failedSubscriptionUpdates.remove(current.id)
        subscriptionAlerts?.update(from: before, to: current)
    }

    public func subscriptionAlertsEnabled(for profile: Profile) -> Bool {
        subscriptionAlerts?.isEnabled(for: profile.id) == true
    }

    /// Editing billing information never replaces YAML or changes a check date.
    public func setSubscription(_ values: SubscriptionValues, alerts: Bool, for profile: Profile) throws {
        let index = try currentIndex(for: profile, generation: restoreGeneration)
        let before = profiles[index]
        guard before.remoteURL != nil else { throw ProfileError.notRemote }
        guard before.subscriptionDefaults == profile.subscriptionDefaults else { throw ProfileError.contentChanged }
        var updated = profiles
        updated[index].subscriptionDefaults = values == .init() ? nil : values
        if updated[index] != before {
            try JSONFileStore.save(updated, to: indexURL.path)
            publish(updated, active: activeProfileID)
        }
        subscriptionAlerts?.update(from: before, to: updated[index], enabled: alerts)
    }

    public func setAutomaticUpdates(_ enabled: Bool, for profile: Profile) throws {
        let index = try currentIndex(for: profile, generation: restoreGeneration)
        guard profiles[index].remoteURL != nil else { throw ProfileError.notRemote }
        guard profiles[index].automaticallyUpdates != enabled else { return }
        var updated = profiles
        updated[index].automaticallyUpdates = enabled
        try JSONFileStore.save(updated, to: indexURL.path)
        publish(updated, active: activeProfileID)
    }

    /// The host runs this task while its main scene is active and automatic
    /// updates are enabled. Foregrounding triggers a check immediately.
    public func runAutomaticUpdates() async {
        while !Task.isCancelled {
            await refreshDueRemoteProfiles()
            try? await Task.sleep(for: .seconds(15 * 60))
        }
    }

    func refreshDueRemoteProfiles(at now: Date = .now) async {
        let dueBefore = now.addingTimeInterval(-Self.automaticUpdateInterval)
        let due = profiles.filter {
            $0.remoteURL != nil && $0.automaticallyUpdates && ($0.lastUpdated ?? .distantPast) <= dueBefore
        }
        for profile in due {
            guard !Task.isCancelled else { return }
            // A profile may have been edited, refreshed, or disabled during a previous download.
            guard profiles.contains(profile) else { continue }
            do {
                try await refreshRemote(profile)
            } catch is CancellationError {
                continue
            } catch {
                if Task.isCancelled { return }
                // A subscription URL can contain credentials, including in a network error.
                logger.warning("Automatic update failed for profile \(profile.id.uuidString)")
            }
        }
    }

    private func currentIndex(for profile: Profile, generation: Int) throws -> Int {
        try checkWritable()
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            throw ProfileError.profileDeleted
        }
        let current = profiles[index]
        guard generation == restoreGeneration,
              current.fileName == profile.fileName, current.remoteURL == profile.remoteURL
        else { throw CancellationError() }
        return index
    }

    public nonisolated static func validateYAML(_ content: String) async throws -> ValidatedProfileYAML {
        try await Task.detached(priority: .userInitiated) {
            try validateYAMLSynchronously(content)
        }.value
    }

    /// Backup readers already run off the main actor and validate an entire catalog in one task.
    nonisolated static func validateYAMLSynchronously(_ content: String) throws -> ValidatedProfileYAML {
        do {
            try CoreBridge.validate(yaml: Data(content.utf8))
        } catch {
            // Normalize the engine error so HTTP layers can map parser
            // rejections to 400 while leaving I/O failures as 500.
            throw ProfileValidationError(message: error.localizedDescription)
        }
        return ValidatedProfileYAML(content: content)
    }

    private nonisolated static func fetchAndValidateRemote(_ url: URL) async throws -> (ValidatedProfileYAML, SubscriptionUsage) {
        let (content, usage) = try await RemoteProfileFetcher.download(url)
        return (try await validateYAML(content), usage)
    }

    public func delete(_ profile: Profile) throws {
        try checkWritable()
        guard let current = profiles.first(where: { $0.id == profile.id }) else { return }
        let remaining = profiles.filter { $0.id != current.id }
        if remaining.isEmpty, requiresProfile() { throw ProfileError.tunnelRequiresProfile }
        let selection = Self.repairedActiveProfileID(profiles: remaining, storedID: activeProfileID)
        try writeIndex(remaining, active: selection)
        failedSubscriptionUpdates.remove(current.id)
        subscriptionAlerts?.remove(current.id)
        comparisons?.remove(current.id)
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(current.fileName))
        publish(remaining, active: selection)
    }

    private func writeIndex(_ catalog: [Profile], active: UUID?) throws {
        guard active != runtime.activeProfileID else {
            try JSONFileStore.save(catalog, to: indexURL.path)
            return
        }
        var item = StagedItem(in: directory)
        defer { item.cleanUp() }
        try JSONFileStore.save(catalog, to: item.url.path)
        try item.install(at: indexURL) {
            try runtime.setActiveProfileID(active)
        }
    }

    private func publish(_ catalog: [Profile], active: UUID?, reloadActive: Bool = false) {
        let selectionChanged = active != activeProfileID
        profiles = catalog
        activeProfileID = active
        NotificationCenter.default.post(name: Self.catalogDidChange, object: self)
        if selectionChanged || reloadActive {
            NotificationCenter.default.post(name: Self.activeContentDidChange, object: self)
        }
    }

    /// A staged YAML, index, or profile directory on the same APFS volume as its destination.
    struct StagedItem {
        let url: URL
        private var containsOnlyBackup = false

        init(in directory: URL) {
            self.url = directory.appendingPathComponent(".staged-\(UUID().uuidString).tmp")
        }

        init(at url: URL) {
            self.url = url
        }

        func cleanUp() {
            if !containsOnlyBackup { try? FileManager.default.removeItem(at: url) }
        }

        /// Keep the old item at the staged path until the dependent index or settings write succeeds.
        mutating func install(at destination: URL, commit: () throws -> Void) throws {
            var isDirectory: ObjCBool = false
            let existed = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory)
            if existed {
                let attributes = try url.resourceValues(forKeys: [.isDirectoryKey])
                guard attributes.isDirectory == isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
            }
            let flags = UInt32(existed ? RENAME_SWAP : RENAME_EXCL)
            guard renamex_np(url.path, destination.path, flags) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            do {
                try commit()
            } catch {
                if renamex_np(destination.path, url.path, flags) != 0 {
                    containsOnlyBackup = existed
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
                }
                throw error
            }
        }
    }

    public func replaceAll(
        with profiles: [Profile],
        contentsByID: [UUID: String],
        activeProfileID requestedActiveProfileID: UUID?
    ) async throws {
        try await replaceAll(
            with: profiles,
            contentsByID: contentsByID,
            activeProfileID: requestedActiveProfileID,
            validateYAML: { _ = try await Self.validateYAML($0) },
            beforeInstall: {},
            commitSettings: { try runtime.setActiveProfileID($0) }
        )
    }

    func replaceAll(
        with profiles: [Profile],
        contentsByID: [UUID: String],
        activeProfileID requestedActiveProfileID: UUID?,
        validateYAML: @escaping @Sendable (String) async throws -> Void,
        beforeInstall: () throws -> Void,
        commitSettings: (UUID?) throws -> Void
    ) async throws {
        guard !isRestoring else { throw CancellationError() }
        isRestoring = true
        restoreGeneration += 1
        defer { isRestoring = false }
        let restored = try Self.validatedRestoreProfiles(profiles, contentsByID: contentsByID)
        let staging = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)", isDirectory: true)
        var item = StagedItem(at: staging)
        defer { item.cleanUp() }
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            for profile in restored {
                guard let content = contentsByID[profile.id] else { throw ProfileRestoreError.missingContent(profile.name) }
                try await validateYAML(content)
                try Data(content.utf8).write(to: staging.appendingPathComponent(profile.fileName))
            }
            // Write the manifest last so interrupted staging cannot look complete.
            try JSONFileStore.save(restored, to: staging.appendingPathComponent(AppConfiguration.profileIndexFileName).path)
        }.value
        try Task.checkCancellation()
        try beforeInstall()
        if restored.isEmpty, requiresProfile() { throw ProfileError.tunnelRequiresProfile }
        let selection = Self.repairedActiveProfileID(profiles: restored, storedID: requestedActiveProfileID)
        try item.install(at: directory) {
            try commitSettings(selection)
        }
        catalogLoaded = true
        failedSubscriptionUpdates.removeAll()
        subscriptionAlerts?.reconcile(restored)
        comparisons?.clear()
        publish(restored, active: selection, reloadActive: true)
    }

    nonisolated static func repairedActiveProfileID(profiles: [Profile], storedID: UUID?) -> UUID? {
        if let storedID, profiles.contains(where: { $0.id == storedID }) {
            return storedID
        }
        return profiles.first?.id
    }

    nonisolated static func validatedRestoreProfiles(
        _ profiles: [Profile],
        contentsByID: [UUID: String]
    ) throws -> [Profile] {
        try validateProfileIdentities(profiles)
        for profile in profiles {
            try ICloudBackupProfile.validateRemoteURL(profile.remoteURL)
            guard contentsByID[profile.id] != nil else {
                throw ProfileRestoreError.missingContent(profile.name)
            }
        }
        return profiles
    }

    nonisolated static func validateProfileIdentities(_ profiles: [Profile]) throws {
        var ids = Set<UUID>()
        var fileNames = Set<String>()
        for profile in profiles {
            guard ids.insert(profile.id).inserted else {
                throw ProfileRestoreError.duplicateProfileID(profile.id)
            }
            guard Self.isRestorableFileName(profile.fileName) else {
                throw ProfileRestoreError.invalidFileName(profile.fileName)
            }
            guard fileNames.insert(profile.fileName.lowercased()).inserted else {
                throw ProfileRestoreError.duplicateFileName(profile.fileName)
            }
        }
    }

    private nonisolated static func isRestorableFileName(_ fileName: String) -> Bool {
        let url = URL(fileURLWithPath: fileName)
        return !fileName.isEmpty && fileName == url.lastPathComponent && url.isYAMLFile
    }
}

/// An interrupted atomic swap can leave a restore directory beside the live catalog.
/// Only a catalog admitted by the core can supersede another copy.
enum ProfileStoreDirectoryRecovery {
    private static let logger = ProxyCatLogger(
        subsystem: "io.proxycat.Library",
        category: "ProfileStoreRecovery"
    )

    @discardableResult
    static func recover(root: URL, fileManager fm: FileManager = .default) -> Bool {
        let live = root.appendingPathComponent("Profiles", isDirectory: true)
        guard fm.fileExists(atPath: root.path) else { return true }
        do {
            let entries = try fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
            let candidates = restoreDirectories(in: entries)
            guard !candidates.isEmpty else { return true }

            // Leave rejected or incomplete staging intact for manual recovery.
            let valid = try candidates.filter { try hasCompleteCatalog($0, fileManager: fm) }
            if try !hasCompleteCatalog(live, fileManager: fm) {
                guard let candidate = valid.first else {
                    logger.error("No complete profile catalog available for recovery")
                    return false
                }
                try Task.checkCancellation()
                try promote(candidate, to: live, fileManager: fm)
                logger.warning("Recovered profile catalog from \(candidate.lastPathComponent)")
            }

            // Cleanup is safe only after verifying or recovering the live catalog.
            for candidate in valid where fm.fileExists(atPath: candidate.path) {
                try Task.checkCancellation()
                try? fm.removeItem(at: candidate)
            }
            return true
        } catch {
            logger.error("Could not recover profile catalog: \(error.localizedDescription)")
            return false
        }
    }

    private static func restoreDirectories(in entries: [URL]) -> [URL] {
        let prefix = "Profiles.restore-"
        return entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { lhs, rhs in
            let leftDate = try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let rightDate = try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (leftDate ?? .distantPast) > (rightDate ?? .distantPast)
        }
    }

    private static func hasCompleteCatalog(_ directory: URL, fileManager fm: FileManager) throws -> Bool {
        guard fm.fileExists(atPath: directory.path),
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else { return false }
        let index = directory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        guard fm.fileExists(atPath: index.path),
              try index.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { return false }
        let data = try Data(contentsOf: index)
        guard let profiles = try? JSONDecoder().decode([Profile].self, from: data),
              (try? ProfileStore.validateProfileIdentities(profiles)) != nil
        else { return false }

        return try profiles.allSatisfy { profile in
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(profile.fileName)
            guard fm.fileExists(atPath: file.path),
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let yaml = String(data: try Data(contentsOf: file), encoding: .utf8)
            else { return false }
            return (try? ProfileStore.validateYAMLSynchronously(yaml)) != nil
        }
    }

    private static func promote(_ candidate: URL, to live: URL, fileManager fm: FileManager) throws {
        var displaced: URL?
        if fm.fileExists(atPath: live.path) {
            guard try live.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileWriteFileExists)
            }
            let entries = try fm.contentsOfDirectory(at: live, includingPropertiesForKeys: nil)
            if entries.isEmpty {
                try fm.removeItem(at: live)
            } else {
                // Preserve partially recoverable YAML and metadata at a path outside cleanup.
                guard entries.contains(where: {
                    $0.lastPathComponent == AppConfiguration.profileIndexFileName || $0.isYAMLFile
                }) else { throw CocoaError(.fileWriteFileExists) }
                let damaged = live.deletingLastPathComponent()
                    .appendingPathComponent("Profiles.damaged-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: live, to: damaged)
                displaced = damaged
            }
        }
        do {
            try fm.moveItem(at: candidate, to: live)
        } catch {
            if let displaced, !fm.fileExists(atPath: live.path) {
                try fm.moveItem(at: displaced, to: live)
            }
            throw error
        }
    }
}
