import Foundation
import Testing
@testable import Library

@Suite struct ProfileStoreTests {
    @MainActor @Test(arguments: [
        "mode: rule\n'MiTm': null", "{mode: rule, \"surge-modules\": []}", "script: null",
        "ca-p12: null", "rules: ['MATCH,MissingPolicy']", "proxies: [",
    ])
    func rejectedInputsPreserveTheInstalledProfile(yaml: String) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let runtime = RuntimeSettings(path: root.appendingPathComponent("runtime.json").path)
        let store = ProfileStore(root: root, runtime: runtime)
        let good = "mode: rule\n# mitm: a comment\nrules: ['DOMAIN,script.example,DIRECT']"
        let original = try await store.importYAML(good, name: "Original")
        let index = root.appendingPathComponent("Profiles/index.json")
        let before = try Data(contentsOf: index)
        let input = root.appendingPathComponent("input.yaml")
        try Data(yaml.utf8).write(to: input)

        await #expect(throws: ProfileValidationError.self) { try await store.importYAML(yaml, name: "Invalid") }
        await #expect(throws: ProfileValidationError.self) { try await store.importYAML(from: input) }
        await #expect(throws: ProfileValidationError.self) {
            try await store.updateContent(of: original, yaml: yaml, name: "Invalid")
        }
        await #expect(throws: ProfileValidationError.self) {
            try await store.replaceAll(with: [original], contentsByID: [original.id: yaml], activeProfileID: nil)
        }
        #expect(store.profiles == [original])
        #expect(runtime.activeProfileID == original.id)
        #expect(try await store.readCurrentYAML(of: original) == good)
        #expect(try Data(contentsOf: index) == before)
    }

    @Test func profileCodableRoundTrip() throws {
        let original = Profile(
            name: "My VPN",
            fileName: "my.yaml",
            remoteURL: URL(string: "https://example.com/sub.yaml"),
            lastUpdated: Date(timeIntervalSince1970: 1_700_000_000)
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        #expect(decoded == original)
    }

    @Test func profileWithoutOptionalFields() throws {
        let original = Profile(name: "Local", fileName: "local.yaml")
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(Profile.self, from: data)
        #expect(decoded == original)
        #expect(decoded.remoteURL == nil)
        #expect(decoded.lastUpdated == nil)
    }

    @Test func profileIDIsStableAcrossEncoding() throws {
        // The `id` field is what binds the `activeProfileID` field of
        // runtime_settings.json to an entry in index.json. Codable must
        // round-trip it intact; otherwise the user's active selection
        // would silently reset on every relaunch.
        let id = UUID()
        let p = Profile(id: id, name: "x", fileName: "x.yaml")
        let data = try JSONEncoder().encode(p)
        let back = try JSONDecoder().decode(Profile.self, from: data)
        #expect(back.id == id)
    }

    @Test func activeProfileRepairKeepsValidStoredSelection() {
        let first = Profile(id: UUID(), name: "first", fileName: "first.yaml")
        let second = Profile(id: UUID(), name: "second", fileName: "second.yaml")

        let repaired = ProfileStore.repairedActiveProfileID(
            profiles: [first, second],
            storedID: second.id
        )

        #expect(repaired == second.id)
    }

    @Test func activeProfileRepairFallsBackWhenStoredSelectionIsStale() {
        let first = Profile(id: UUID(), name: "first", fileName: "first.yaml")
        let second = Profile(id: UUID(), name: "second", fileName: "second.yaml")

        let repaired = ProfileStore.repairedActiveProfileID(
            profiles: [first, second],
            storedID: UUID()
        )

        #expect(repaired == first.id)
    }

    @Test func activeProfileRepairClearsSelectionWhenCatalogIsEmpty() {
        let repaired = ProfileStore.repairedActiveProfileID(
            profiles: [],
            storedID: UUID()
        )

        #expect(repaired == nil)
    }
}

@Suite struct ProfileStoreDirectoryRecoveryTests {
    private let fm = FileManager.default

    private func makeRoot() throws -> URL {
        let root = fm.temporaryDirectory
            .appendingPathComponent("proxycat-recovery-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeCatalog(in directory: URL) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = Profile(name: "Test", fileName: "profile.yaml")
        try JSONEncoder().encode([profile]).write(
            to: directory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        )
        try Data("mixed-port: 7890\n".utf8).write(
            to: directory.appendingPathComponent("profile.yaml")
        )
    }

    private func hasCatalog(_ directory: URL) -> Bool {
        fm.fileExists(
            atPath: directory.appendingPathComponent(AppConfiguration.profileIndexFileName).path
        ) && fm.fileExists(atPath: directory.appendingPathComponent("profile.yaml").path)
    }

    @Test func ignoresLegacyCatalogWhenLiveDirectoryIsEmpty() throws {
        // The app recreates an empty Profiles/ directory on launch, so
        // existence alone can't distinguish a crash from a fresh install.
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let previous = root.appendingPathComponent("Profiles.previous-\(UUID().uuidString)")
        try makeCatalog(in: previous)
        let live = root.appendingPathComponent("Profiles")
        try fm.createDirectory(at: live, withIntermediateDirectories: true)

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        #expect(!hasCatalog(live))
        #expect(hasCatalog(previous))
    }

    @Test(arguments: ["rules: ['MATCH,MissingPolicy']", "proxies: [", "'MiTm': null"])
    func preservesInvalidLiveYAMLAndRecoversValidatedRestore(yaml: String) throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        try makeCatalog(in: live)
        try Data(yaml.utf8).write(to: live.appendingPathComponent("profile.yaml"))
        let staging = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staging)
        let expected = try Data(contentsOf: staging.appendingPathComponent("index.json"))

        #expect(ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm))

        #expect(try Data(contentsOf: live.appendingPathComponent("index.json")) == expected)
        #expect(try Data(contentsOf: live.appendingPathComponent("profile.yaml")) == Data("mixed-port: 7890\n".utf8))
        let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let displaced = try #require(directories.first { $0.lastPathComponent.hasPrefix("Profiles.damaged-") })
        #expect(try Data(contentsOf: displaced.appendingPathComponent("profile.yaml")) == Data(yaml.utf8))
    }

    @Test(arguments: ["rules: ['MATCH,MissingPolicy']", "proxies: [", "script: null"])
    func neverPromotesOrDeletesInvalidStaging(yaml: String) throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        let staging = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staging)
        let file = staging.appendingPathComponent("profile.yaml")
        try Data(yaml.utf8).write(to: file)

        #expect(!ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm))
        #expect(!fm.fileExists(atPath: live.path))
        #expect(try Data(contentsOf: file) == Data(yaml.utf8))

        try makeCatalog(in: live)
        #expect(ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm))
        #expect(hasCatalog(live))
        #expect(try Data(contentsOf: file) == Data(yaml.utf8))
    }

    @Test func keepsPopulatedCatalogAndRemovesStaleBackup() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        try makeCatalog(in: live)
        try Data("mixed-port: 1111\n".utf8).write(
            to: live.appendingPathComponent("profile.yaml")
        )
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        let yaml = try String(
            contentsOf: live.appendingPathComponent("profile.yaml"),
            encoding: .utf8
        )
        #expect(yaml == "mixed-port: 1111\n")
        #expect(!fm.fileExists(atPath: staged.path))
    }

    @Test func leavesLegacyCatalogUntouchedDuringCleanup() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        try makeCatalog(in: live)
        let legacy = root.appendingPathComponent("Profiles.previous-\(UUID().uuidString)")
        try makeCatalog(in: legacy)
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        #expect(hasCatalog(live))
        #expect(hasCatalog(legacy))
        #expect(!fm.fileExists(atPath: staged.path))
    }

    @Test func promotesValidatedRestoreWhenLiveCatalogIsMissing() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let temporary = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: temporary)

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        #expect(hasCatalog(root.appendingPathComponent("Profiles")))
        #expect(!fm.fileExists(atPath: temporary.path))
    }

    @Test func recoversCompleteBackupAndPreservesDamagedLiveFiles() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        try makeCatalog(in: live)
        let badIndex = Data("{".utf8)
        try badIndex.write(to: live.appendingPathComponent(AppConfiguration.profileIndexFileName))
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)
        let index = AppConfiguration.profileIndexFileName
        let expected = try Data(contentsOf: staged.appendingPathComponent(index))

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        #expect(try Data(contentsOf: live.appendingPathComponent(index)) == expected)
        let directories = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let displaced = try #require(directories.first { $0.lastPathComponent.hasPrefix("Profiles.damaged-") })
        #expect(try Data(contentsOf: displaced.appendingPathComponent(index)) == badIndex)
    }

    @Test func skipsBackupWhoseIndexReferencesMissingYAML() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)
        try fm.removeItem(at: staged.appendingPathComponent("profile.yaml"))
        let temporary = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: temporary)

        ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm)

        #expect(hasCatalog(root.appendingPathComponent("Profiles")))
        #expect(fm.fileExists(atPath: staged.appendingPathComponent("index.json").path))
    }

    @Test func retainsBackupWhenLivePathIsBlockedAndSucceedsOnRetry() throws {
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        let obstruction = Data("unrelated".utf8)
        try obstruction.write(to: live)
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)

        #expect(!ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm))
        #expect(hasCatalog(staged))
        #expect(try Data(contentsOf: live) == obstruction)

        try fm.removeItem(at: live)
        #expect(ProfileStoreDirectoryRecovery.recover(root: root, fileManager: fm))
        #expect(hasCatalog(live))
    }

    @Test func failedPromotionRollsBackLiveDirectoryAndKeepsBackup() throws {
        final class FailPromotion: FileManager {
            override func moveItem(at source: URL, to destination: URL) throws {
                if source.lastPathComponent.hasPrefix("Profiles.restore-") {
                    throw CocoaError(.fileWriteUnknown)
                }
                try super.moveItem(at: source, to: destination)
            }
        }
        let root = try makeRoot()
        defer { try? fm.removeItem(at: root) }
        let live = root.appendingPathComponent("Profiles")
        try makeCatalog(in: live)
        let index = live.appendingPathComponent(AppConfiguration.profileIndexFileName)
        let damaged = Data("{".utf8)
        try damaged.write(to: index)
        let staged = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)")
        try makeCatalog(in: staged)

        #expect(!ProfileStoreDirectoryRecovery.recover(root: root, fileManager: FailPromotion()))

        #expect(try Data(contentsOf: index) == damaged)
        #expect(hasCatalog(staged))
    }
}

@MainActor @Suite struct ProfileMutationTests {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var directory: URL { root.appendingPathComponent("Profiles") }
    private var index: URL { directory.appendingPathComponent("index.json") }
    private var runtimeURL: URL { root.appendingPathComponent("runtime_settings.json") }
    private func makeStore() -> ProfileStore {
        ProfileStore(root: root, runtime: RuntimeSettings(path: runtimeURL.path))
    }

    @Test func mergeImportsInSelectionOrderAndLeavesSourcesIntact() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let firstYAML = "mixed-port: 7890\nrules: ['MATCH,DIRECT']"
        let first = try await store.importYAML(firstYAML, name: "First")
        let secondYAML = "mixed-port: 7891\nrules: ['DOMAIN,example.org,REJECT']"
        let second = try await store.importYAML(secondYAML, name: "Second")

        let merged = try await store.importMerged([second, first], name: "Combined")
        let content = try await store.readCurrentYAML(of: merged)
        #expect(content.contains("mixed-port: 7891"))
        #expect(content.contains("DOMAIN,example.org,REJECT"))
        #expect(content.contains("MATCH,DIRECT"))
        #expect(store.profiles == [first, second, merged])
        #expect(store.active == first)
        #expect(try await store.readCurrentYAML(of: first) == firstYAML)
        #expect(try await store.readCurrentYAML(of: second) == secondYAML)

        await #expect(throws: ProfileMergeError.notEnoughProfiles) {
            try await store.importMerged([first], name: "Incomplete")
        }
        #expect(store.profiles == [first, second, merged])
    }

    @Test func nativeDraftCannotUndoConcurrentRenameOrSubscriptionRefresh() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let profile = try await store.importYAML(yaml, name: "Initial")
        try await store.updateContent(of: profile, validatedYAML: yaml, name: "Renamed")
        do {
            try await store.updateContent(of: profile, validatedYAML: yaml, name: "Draft", expectedYAML: yaml.content)
            Issue.record("A rename must invalidate a stale draft")
        } catch ProfileError.contentChanged {}
        let renamed = try #require(store.active)
        #expect(renamed.name == "Renamed")
        let newer = ValidatedProfileYAML(content: "mixed-port: 7891\n")
        try await store.updateContent(of: renamed, validatedYAML: newer)
        do {
            try await store.updateContent(of: renamed, validatedYAML: yaml, name: "Draft", expectedYAML: yaml.content)
            Issue.record("A changed file must invalidate a stale draft")
        } catch ProfileError.contentChanged {}
        #expect(store.active?.name == "Renamed")
        #expect(try String(contentsOf: directory.appendingPathComponent(profile.fileName), encoding: .utf8) == newer.content)
    }

    @Test func activeTunnelRequiresALastProfileEvenWhenRestoring() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = ProfileStore(root: root, runtime: RuntimeSettings(path: runtimeURL.path), requiresProfile: { true })
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let first = try await store.importYAML(yaml, name: "A")
        let second = try await store.importYAML(yaml, name: "B")
        try store.delete(first)
        #expect(store.active == second)
        #expect(throws: ProfileError.self) { try store.delete(second) }
        await #expect(throws: ProfileError.self) {
            try await store.replaceAll(with: [], contentsByID: [:], activeProfileID: nil)
        }
        #expect(makeStore().active == second)
        #expect(fm.fileExists(atPath: directory.appendingPathComponent(second.fileName).path))
        try makeStore().delete(second)
        #expect(makeStore().profiles.isEmpty)
    }

    @Test func staleEditorSavePreservesLatestFileAndCatalog() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = "mixed-port: 7890\n"
        let profile = try await store.importYAML(.init(content: yaml), name: "Test")
        do {
            try await store.updateContent(of: profile, yaml: "mixed-port: 7891\n", expectedYAML: "mixed-port: 7889\n")
            Issue.record("Expected a stale edit to fail")
        } catch ProfileError.contentChanged {}
        #expect(store.profiles == [profile])
        #expect(try String(contentsOf: directory.appendingPathComponent(profile.fileName), encoding: .utf8) == yaml)
    }

    @Test func failedDeletionKeepsProfileYAML() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let profile = try await store.importYAML(yaml, name: "Before")
        try fm.removeItem(at: index)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.delete(profile) }
        #expect(store.profiles == [profile])
        #expect(store.activeProfileID == profile.id)
        #expect(try String(contentsOf: directory.appendingPathComponent(profile.fileName), encoding: .utf8) == yaml.content)
    }

    @Test func deletionAndEditsRespectFilenameReassignmentDuringRestore() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let stale = try await store.importYAML(.init(content: "mixed-port: 7890\n"), name: "Original")
        let restored = Profile(id: stale.id, name: "Local", fileName: "restored.yaml")
        let other = Profile(name: "Other", fileName: stale.fileName)
        let restoredContent = "mixed-port: 7891\n"
        let otherContent = "mixed-port: 7892\n"
        try await store.replaceAll(
            with: [restored, other], contentsByID: [restored.id: restoredContent, other.id: otherContent],
            activeProfileID: restored.id
        )
        await #expect(throws: CancellationError.self) {
            try await store.updateContent(of: stale, validatedYAML: .init(content: "mixed-port: 7893\n"))
        }
        #expect(try String(contentsOf: directory.appendingPathComponent(stale.fileName), encoding: .utf8) == otherContent)
        try store.delete(stale)
        #expect(makeStore().profiles == [other])
        #expect(fm.fileExists(atPath: directory.appendingPathComponent(other.fileName).path))
        #expect(!fm.fileExists(atPath: directory.appendingPathComponent(restored.fileName).path))
    }

    @Test func failedImportCanBeRetriedWithoutDuplicateFilesOrRows() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        try fm.createDirectory(at: index, withIntermediateDirectories: true)
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        await #expect(throws: (any Error).self) { try await store.importYAML(yaml, name: "First") }
        #expect(store.profiles.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == ["index.json"])
        try fm.removeItem(at: index)
        let profile = try await store.importYAML(yaml, name: "First")
        #expect(makeStore().profiles == [profile])
    }

    @Test func failedEditPreservesOldBytesAndMetadata() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let profile = try await store.importYAML(yaml, name: "Before")
        try fm.removeItem(at: index)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await store.updateContent(of: profile, validatedYAML: .init(content: "mixed-port: 7891\n"), name: "After")
        }
        #expect(store.profiles == [profile])
        #expect(try String(contentsOf: directory.appendingPathComponent(profile.fileName), encoding: .utf8) == yaml.content)
    }

    @Test func failedRestoreSelectionRollsBackWholeCatalogAndCanRetry() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let old = try await store.importYAML(yaml, name: "Original")
        let restored = Profile(name: "Restored", fileName: "restored.yaml")
        try fm.removeItem(at: runtimeURL)
        try fm.createDirectory(at: runtimeURL, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await store.replaceAll(with: [restored], contentsByID: [restored.id: yaml.content], activeProfileID: restored.id)
        }
        #expect(store.profiles == [old])
        #expect(try JSONDecoder().decode([Profile].self, from: Data(contentsOf: index)) == [old])
        #expect(try String(contentsOf: directory.appendingPathComponent(old.fileName), encoding: .utf8) == yaml.content)
        try fm.removeItem(at: runtimeURL)
        try await store.replaceAll(with: [restored], contentsByID: [restored.id: yaml.content], activeProfileID: restored.id)
        let reopened = makeStore()
        #expect(reopened.profiles == [restored])
        #expect(reopened.activeProfileID == restored.id)
    }

    @Test func corruptIndexSurvivesAnImportAttemptAndCanBeExplicitlyRestored() async throws {
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let corrupt = Data("incomplete catalog".utf8)
        try corrupt.write(to: index)
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        await #expect(throws: (any Error).self) { try await store.importYAML(yaml, name: "First") }
        #expect(try Data(contentsOf: index) == corrupt)
        let restored = Profile(name: "Restored", fileName: "restored.yaml")
        try await store.replaceAll(with: [restored], contentsByID: [restored.id: yaml.content], activeProfileID: restored.id)
        #expect(makeStore().profiles == [restored])
    }

    @Test func selectionWriteFailureLeavesPreviousSelectionAndAllowsRetry() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let first = try await store.importYAML(yaml, name: "First")
        let second = try await store.importYAML(yaml, name: "Second")
        try fm.removeItem(at: runtimeURL)
        try fm.createDirectory(at: runtimeURL, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try store.setActive(second) }
        #expect(store.activeProfileID == first.id)
        try fm.removeItem(at: runtimeURL)
        try store.setActive(second)
        #expect(makeStore().activeProfileID == second.id)
    }

    @Test func stagedItemUsesHiddenNonYAMLPathInsideTargetDirectory() throws {
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var item = ProfileStore.StagedItem(in: directory)
        #expect(item.url.deletingLastPathComponent().standardizedFileURL == directory.standardizedFileURL)
        #expect(item.url.lastPathComponent.hasPrefix("."))
        #expect(!item.url.isYAMLFile)

        let destination = directory.appendingPathComponent("live.yaml")
        try Data("mode: direct\n".utf8).write(to: destination)
        try Data("mode: rule\n".utf8).write(to: item.url)
        #expect(throws: CocoaError.self) {
            try item.install(at: destination) {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        item.cleanUp()
        #expect(try String(contentsOf: destination, encoding: .utf8) == "mode: direct\n")
        #expect(try fm.contentsOfDirectory(atPath: directory.path) == ["live.yaml"])
    }

    @Test func importMergedChecksWritabilityAndRestoreGeneration() async throws {
        defer { try? fm.removeItem(at: root) }
        let store = makeStore()
        let first = try await store.importYAML("mixed-port: 7890\nrules: ['MATCH,DIRECT']", name: "First")
        let second = try await store.importYAML("mixed-port: 7891\nrules: ['DOMAIN,a.test,REJECT']", name: "Second")

        // 1. Concurrent restore in progress rejects importMerged immediately via checkWritable().
        let restoreEntered = AsyncOneShot()
        let allowRestore = AsyncOneShot()
        let restored = Profile(name: "Restored", fileName: "restored.yaml")
        let restoreTask = Task {
            try await store.replaceAll(
                with: [restored],
                contentsByID: [restored.id: "mixed-port: 7892\n"],
                activeProfileID: restored.id,
                validateYAML: { _ in
                    restoreEntered.signal()
                    await allowRestore.wait()
                },
                beforeInstall: {},
                commitSettings: { _ in }
            )
        }
        await restoreEntered.wait()
        await #expect(throws: CancellationError.self) {
            try await store.importMerged([first, second], name: "DuringRestore")
        }
        allowRestore.signal()
        try await restoreTask.value

        // 2. Restore completing while mergeSources is in flight invalidates restoreGeneration.
        let freshFirst = try await store.importYAML("mixed-port: 7893\n", name: "FreshFirst")
        let freshSecond = try await store.importYAML("mixed-port: 7894\n", name: "FreshSecond")
        let mergePaused = AsyncOneShot()
        let allowMerge = AsyncOneShot()
        let staleMerge = Task {
            try await store.importMerged([freshFirst, freshSecond], name: "StaleMerge") { _ in
                mergePaused.signal()
                await allowMerge.wait()
                return "mixed-port: 7893\n"
            }
        }
        await mergePaused.wait()
        let finalProfile = Profile(name: "Final", fileName: "final.yaml")
        try await store.replaceAll(
            with: [finalProfile],
            contentsByID: [finalProfile.id: "mixed-port: 7895\n"],
            activeProfileID: finalProfile.id
        )
        allowMerge.signal()
        await #expect(throws: CancellationError.self) { try await staleMerge.value }
        #expect(store.profiles == [finalProfile])

        // 3. Corrupt index.json rejects importMerged before reading or modifying catalog.
        let corrupt = Data("corrupt-index".utf8)
        try corrupt.write(to: index)
        let corruptStore = makeStore()
        await #expect(throws: CocoaError.self) {
            try await corruptStore.importMerged([finalProfile, finalProfile], name: "OnCorrupt")
        }
        #expect(try Data(contentsOf: index) == corrupt)
    }

    @Test func activeIsNilWhenActiveProfileIDCannotBeRepaired() async throws {
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let profile = Profile(name: "Stored", fileName: "stored.yaml")
        try JSONEncoder().encode([profile]).write(to: index)
        try Data("mixed-port: 7890\n".utf8).write(to: directory.appendingPathComponent(profile.fileName))

        // Obstruct runtime_settings.json so RuntimeSettings has activeProfileID == nil and cannot save.
        try fm.createDirectory(at: runtimeURL, withIntermediateDirectories: false)
        let store = makeStore()
        #expect(store.profiles == [profile])
        #expect(store.activeProfileID == nil)
        #expect(store.active == nil)

        try fm.removeItem(at: runtimeURL)
        store.reload()
        #expect(store.activeProfileID == profile.id)
        #expect(store.active == profile)
    }
}
