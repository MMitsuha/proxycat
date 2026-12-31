import Foundation
import Observation

/// File-based profile catalog stored in the shared app-group container.
/// Each profile is one YAML file in `Profiles/` plus a metadata index at
/// `Profiles/index.json`. The active profile UUID lives in
/// `runtime_settings.json` (see `RuntimeSettings`) — this store mirrors
/// it for UI observation without duplicating its persistence.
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

    static let automaticUpdateInterval: TimeInterval = 24 * 60 * 60

    public private(set) var profiles: [Profile] = []
    public internal(set) var failedSubscriptionUpdates: Set<UUID> = []
    /// Mirror of `runtime.activeProfileID`. Read-only from outside; mutate
    /// exclusively through `setActive` / `delete` so RuntimeSettings (the
    /// cross-process source of truth) stays in sync.
    public private(set) var activeProfileID: UUID?

    @ObservationIgnored let root: URL
    @ObservationIgnored let runtime: RuntimeSettings
    @ObservationIgnored let requiresProfile: @MainActor () -> Bool
    @ObservationIgnored let subscriptionAlerts: SubscriptionAlerts?
    @ObservationIgnored let comparisons: RuleComparisonStore?
    var directory: URL { root.appendingPathComponent("Profiles", isDirectory: true) }
    var indexURL: URL { directory.appendingPathComponent(AppConfiguration.profileIndexFileName) }
    @ObservationIgnored let logger = ProxyCatLogger(
        subsystem: "io.proxycat.Library",
        category: "ProfileStore"
    )

    @ObservationIgnored var restoreGeneration = 0
    @ObservationIgnored var isRestoring = false
    @ObservationIgnored var catalogLoaded = false
    @ObservationIgnored var isSeeding = false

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
        // RuntimeSettings is the single source of truth across host and
        // extension. Repair it when the stored id is missing from the
        // index so UI and extension always agree on the active profile.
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

    func checkWritable() throws {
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

    nonisolated static func readYAML(at url: URL) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            try String(contentsOf: url, encoding: .utf8)
        }.value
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

    func currentIndex(for profile: Profile, generation: Int) throws -> Int {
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

    func writeIndex(_ catalog: [Profile], active: UUID?) throws {
        guard active != runtime.activeProfileID else {
            try JSONFileStore.save(catalog, to: indexURL.path)
            return
        }
        var item = StagedFile(in: directory)
        defer { item.cleanUp() }
        try JSONFileStore.save(catalog, to: item.url.path)
        try item.install(at: indexURL) {
            try runtime.setActiveProfileID(active)
        }
    }

    func publish(_ catalog: [Profile], active: UUID?, reloadActive: Bool = false) {
        let selectionChanged = active != activeProfileID
        profiles = catalog
        activeProfileID = active
        NotificationCenter.default.post(name: Self.catalogDidChange, object: self)
        if selectionChanged || reloadActive {
            NotificationCenter.default.post(name: Self.activeContentDidChange, object: self)
        }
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
}
