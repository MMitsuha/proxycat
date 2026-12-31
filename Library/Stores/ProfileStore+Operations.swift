import Foundation

extension ProfileStore {
    public struct RemoteRefreshResult: Equatable, Sendable {
        public let updated: Int
        public let failed: Int
        public let firstError: String?

        public init(updated: Int = 0, failed: Int = 0, firstError: String? = nil) {
            self.updated = updated
            self.failed = failed
            self.firstError = firstError
        }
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
        var item = StagedFile(in: directory)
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
        var item = StagedFile(in: directory)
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

    /// Refreshes every remote profile matching `predicate` sequentially,
    /// continuing past individual failures and skipping profiles modified
    /// while an earlier download was in flight.
    @discardableResult
    public func refreshRemoteProfiles(
        where predicate: (Profile) -> Bool = { _ in true }
    ) async -> RemoteRefreshResult {
        let targets = profiles.filter { $0.remoteURL != nil && predicate($0) }
        var updated = 0
        var failed = 0
        var firstError: String?
        for profile in targets {
            guard !Task.isCancelled else { break }
            // A profile may have been edited, refreshed, or disabled during a previous download.
            guard profiles.contains(profile) else { continue }
            do {
                try await refreshRemote(profile)
                updated += 1
            } catch where error.isCancellation {
                if Task.isCancelled { break }
                continue
            } catch {
                if Task.isCancelled { break }
                failed += 1
                if firstError == nil { firstError = error.localizedDescription }
                // A subscription URL can contain credentials, including in a network error.
                logger.warning("Remote refresh failed for profile \(profile.id.uuidString)")
            }
        }
        return RemoteRefreshResult(updated: updated, failed: failed, firstError: firstError)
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
        _ = await refreshRemoteProfiles {
            $0.automaticallyUpdates && ($0.lastUpdated ?? .distantPast) <= dueBefore
        }
    }

    private nonisolated static func fetchAndValidateRemote(_ url: URL) async throws -> (ValidatedProfileYAML, SubscriptionUsage) {
        let (content, usage) = try await RemoteProfileFetcher.download(url)
        return (try await validateYAML(content), usage)
    }
}
