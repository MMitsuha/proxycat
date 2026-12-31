import Foundation
import Testing
@testable import Library

@MainActor
struct ModuleStoreTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("surge.json") }
    private let original = "[Rule]\nDOMAIN,first.test,DIRECT"
    private let updated = "[Rule]\nDOMAIN,second.test,REJECT"

    private func rule(_ source: String, profileID: UUID? = nil) -> SurgeModule {
        var module = SurgeModule(profileID: profileID)
        module.source = source
        module.allowPolicy = true
        module.enabled = true
        return module
    }

    private func remote() -> SurgeModule {
        var module = rule(original)
        module.url = "https://modules.test/rules.sgmodule"
        module.updatedAt = .now
        module.allowPolicy = true
        module.automaticallyUpdates = true
        return module
    }

    @Test func reloadOnlyForChangesToActiveExecution() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let store = ModuleStore(file: file, activeProfileID: { id })
        try await confirmation(expectedCount: 5) { reloaded in
            let observer = NotificationCenter.default.addObserver(
                forName: ProfileStore.activeContentDidChange, object: nil, queue: nil
            ) { note in
                if note.object as? ModuleStore === store { reloaded() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            let first = rule(original)
            let second = rule(updated)
            try await store.save(first)
            try await store.save(second)
            try await store.move(fromOffsets: [1], toOffset: 0)
            var renamed = try #require(store.modules.first)
            renamed.name = "New title"
            try await store.save(renamed)
            var scoped = rule(updated, profileID: UUID())
            try await store.save(scoped)
            scoped = try #require(store.modules.last)
            scoped.profileID = id
            scoped.allowPolicy = true
            try await store.save(scoped)
            try await store.setEnabled(false, id: first.id)
            try await store.remove(id: first.id)
            let reopened = ModuleStore(file: file)
            #expect(reopened.modules == store.modules)
            #expect(reopened.modules.map(\.id) == [second.id, scoped.id])
            #expect(reopened.modules.last?.profileID == id)
        }
    }

    @Test func staleDraftCannotUndoEditDisableReorderOrDeletion() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        try await store.save(rule(original))
        try await store.save(rule(updated))
        var previous = try #require(store.modules.first)
        var changed = previous
        changed.name = "edit"
        try await store.save(changed)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(previous) }
        previous = try #require(store.modules.first)
        try await store.move(fromOffsets: [0], toOffset: 2)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(previous) }
        previous = try #require(store.modules.last)
        try await store.setEnabled(false, id: previous.id)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(previous) }
        previous = try #require(store.modules.last)
        try await store.remove(id: previous.id)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(previous) }
        #expect(ModuleStore(file: file).modules.map(\.source) == [updated])
    }

    @Test func anotherWriterCannotUndoRevocation() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let first = ModuleStore(file: file)
        let module = rule(original)
        try await first.save(module)
        let second = ModuleStore(file: file)
        try await first.setEnabled(false, id: module.id)
        await #expect(throws: ModuleStoreError.changed) { try await second.save(rule(updated)) }
        #expect(ModuleStore(file: file).modules == first.modules)
    }

    @Test func invalidCatalogCannotBeOverwritten() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let record = rule(original)
        for data in [
            Data(#"[{"format":"ProxyCat","source":"mitm: {}","scripts":{}}]"#.utf8),
            try JSONEncoder().encode([record, record]),
            Data(repeating: 0x20, count: (8 << 20) + 1)
        ] {
            try data.write(to: file)
            let store = ModuleStore(file: file)
            #expect(store.loadError != nil)
            await #expect(throws: ModuleStoreError.unreadable) { try await store.save(record) }
            #expect(try Data(contentsOf: file) == data)
        }
    }

    @Test func sourceCatalogAndCombinedRuleLimitsPrecedePublication() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        var large = SurgeModule()
        large.source = String(repeating: "x", count: SurgeModule.maximumSourceBytes + 1)
        await #expect(throws: ModuleStoreError.tooLarge) { try await store.save(large) }
        let tooMany = (0..<129).map { _ in rule(original) }
        #expect(throws: ModuleStoreError.tooLarge) { try store.review(tooMany, profileID: nil) }
        let text = String(repeating: "# note\n", count: SurgeModule.maximumSourceBytes / 7 - 10) + original
        let overBudget = (0..<4).map { _ in rule(text) }
        #expect(throws: ModuleStoreError.tooLarge) { try store.review(overBudget, profileID: nil) }

        func list(_ count: Int) -> String {
            "[Rule]\n" + (0..<count).map { "DOMAIN,h\($0).test,DIRECT" }.joined(separator: "\n")
        }
        let scoped = rule(list(2049), profileID: UUID())
        try await store.save(scoped)
        let before = try Data(contentsOf: file)
        await #expect(throws: Error.self) { try await store.save(rule(list(2048))) }
        #expect(try Data(contentsOf: file) == before)
        #expect(store.modules.map(\.id) == [scoped.id])
        try await store.save(rule(list(2047)))
        #expect(try store.review(store.modules, profileID: scoped.profileID).rules.count == 4096)
    }

    @Test func changedArgumentsClearGrantsAndStaleOriginalCannotResurrectAnEntry() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        let initial = rule("#!arguments=site:api.test\n[Rule]\nDOMAIN,{{{site}}},DIRECT")
        try await store.save(initial)
        var changed = try #require(store.modules.first)
        changed.values["site"] = "new.test"
        #expect(!changed.allowPolicy)
        await #expect(throws: Error.self) { try await store.save(changed) }
        try await store.remove(id: initial.id)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(initial) }
        #expect(store.modules.isEmpty)
    }

    @Test func fileImportIsBoundedAndStrictUTF8() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let limit = SurgeModule.maximumSourceBytes
        let full = Data(repeating: 0x61, count: limit)
        try full.write(to: file)
        #expect(try SurgeModule.readSource(from: file).utf8.count == limit)
        try (full + Data([0x61])).write(to: file)
        #expect(throws: ModuleStoreError.tooLarge) { try SurgeModule.readSource(from: file) }
        try Data([0xff]).write(to: file)
        #expect(throws: ModuleStoreError.notText) { try SurgeModule.readSource(from: file) }
        try Data().write(to: file)
        #expect(throws: Error.self) { try SurgeModule.readSource(from: file) }
    }

    @Test func downloadsRequireHTTPSAndRecheckRedirectsAndSize() async throws {
        let store = ModuleStore(file: file) { url, limit, automatic in
            #expect(!automatic)
            #expect(limit == 2 << 20)
            return url.path == "/large" ? Data(repeating: 97, count: limit + 1) : Data([0xff])
        }
        var draft = SurgeModule()
        let pinned = try #require(URL(string: "https://modules.test/a"))
        let policy = ModuleResourceFetcher(pinnedURL: pinned)
        let response = try #require(HTTPURLResponse(url: pinned, statusCode: 302, httpVersion: nil, headerFields: nil))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: pinned)
        for address in ["http://modules.test/a", "https://user:pass@modules.test/a", "file:///tmp/a"] {
            draft.url = address
            await #expect(throws: ModuleStoreError.invalidURL) { try await store.download(draft) }
        }
        for address in ["http://modules.test/a", "https://user@modules.test", "https://other.test/a", "https://modules.test:8080"] {
            let request = URLRequest(url: try #require(URL(string: address)))
            let result = await policy.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request)
            #expect(result == nil)
        }
        let next = URLRequest(url: pinned.appendingPathComponent("next"))
        let allowed = await policy.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: next)
        #expect(allowed == next)
        draft.url = "https://modules.test/large"
        await #expect(throws: ModuleStoreError.tooLarge) { try await store.download(draft) }
        draft.url = "https://modules.test/binary"
        await #expect(throws: ModuleStoreError.notText) { try await store.download(draft) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func duplicateRemoteRejectedWithinScopeAndURLChangeNeedsDownload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        try await store.save(remote())
        var duplicate = remote()
        duplicate.url = "https://MODULES.test:443/rules.sgmodule"
        duplicate.updatedAt = .now
        await #expect(throws: Error.self) { try await store.save(duplicate) }
        duplicate.profileID = UUID()
        duplicate.allowPolicy = true
        try await store.save(duplicate)
        var edited = try #require(store.modules.first)
        edited.url = "https://modules.test/changed"
        #expect(edited.updatedAt == nil)
        await #expect(throws: Error.self) { try await store.save(edited) }
        #expect(store.modules.count == 2)
    }

    @Test func changedDownloadRemainsDisabledUntilExplicitApproval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let content = Data(updated.utf8)
        let store = ModuleStore(file: file) { _, _, _ in content }
        try await store.save(remote())
        let old = try #require(store.modules.first)
        let saved = try Data(contentsOf: file)
        let manual = try await store.download(old)
        #expect(manual.source == updated)
        #expect(!manual.enabled && !manual.allowPolicy)
        await store.refreshDueRemoteModules(at: .now.addingTimeInterval(86_401))
        #expect(store.refreshErrors.isEmpty)
        var candidate = try #require(store.pendingReviews[old.id])
        #expect(candidate.source == updated)
        #expect(!candidate.enabled && !candidate.allowPolicy && !candidate.allowHTTPS)
        #expect(candidate.caFingerprint.isEmpty)
        #expect(store.modules == [old])
        #expect(try Data(contentsOf: file) == saved)
        candidate.enabled = true
        await #expect(throws: Error.self) { try await store.save(candidate) }
        #expect(try Data(contentsOf: file) == saved)
        candidate.allowPolicy = true
        try await store.save(candidate)
        #expect(store.pendingReviews.isEmpty)
        #expect(ModuleStore(file: file).modules.first?.source == updated)
        await #expect(throws: ModuleStoreError.changed) { try await store.save(manual) }
    }

    @Test func refreshedSourceWithRemovedArgumentsCanBeReviewed() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let content = Data(updated.utf8)
        let store = ModuleStore(file: file) { _, _, _ in content }
        var installed = remote()
        installed.source = "#!arguments=site:api.test\n[Rule]\nDOMAIN,{{{site}}},DIRECT"
        installed.values["site"] = "custom.test"
        installed.allowPolicy = true
        try await store.save(installed)
        await store.refreshDueRemoteModules(at: .now.addingTimeInterval(86_401))
        let candidate = try #require(store.pendingReviews[installed.id])
        #expect(candidate.source == updated)
        #expect(candidate.values.isEmpty)
        #expect(!candidate.enabled && !candidate.allowPolicy)
        #expect(store.modules.first?.values == installed.values)
    }

    @Test func failedUpdatesLeaveOriginalEnabledAndRespectForegroundInterval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        actor Counter {
            var calls = 0
            func increment() { calls += 1 }
        }
        let counter = Counter()
        let store = ModuleStore(file: file) { _, _, automatic in
            #expect(automatic)
            await counter.increment()
            return Data("[Script]\ntask = type=cron, script-path=https://other.test/a.js".utf8)
        }
        var draft = remote()
        draft.enabled = false
        try await store.save(draft)
        let due = Date.now.addingTimeInterval(86_401)
        await store.refreshDueRemoteModules(at: due)
        #expect(await counter.calls == 0)
        var reenabled = try #require(store.modules.first)
        #expect(!reenabled.allowPolicy)
        reenabled.enabled = true
        reenabled.allowPolicy = true
        try await store.save(reenabled)
        let snapshot = try Data(contentsOf: file)
        await store.refreshDueRemoteModules(at: due)
        await store.refreshDueRemoteModules(at: due.addingTimeInterval(60))
        #expect(await counter.calls == 1)
        #expect(store.refreshErrors[draft.id] != nil)
        #expect(store.pendingReviews.isEmpty)
        #expect(try Data(contentsOf: file) == snapshot)
        #expect(store.modules.first?.enabled == true)
    }

    @Test func canonicallyEquivalentSourceStillRequiresNewApproval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var first = remote()
        first.source = "#!name=Caf\u{e9}\n" + original
        first.allowPolicy = true
        let revised = "#!name=Cafe\u{301}\n" + original
        #expect(first.source == revised)
        let store = ModuleStore(file: file) { _, _, _ in Data(revised.utf8) }
        try await store.save(first)
        await store.refreshDueRemoteModules(at: .now.addingTimeInterval(86_401))
        let draft = try #require(store.pendingReviews[first.id])
        #expect(!draft.allowPolicy && !draft.enabled)
        #expect(draft.source.utf8.elementsEqual(revised.utf8))
        #expect(store.modules[0].source.utf8.elementsEqual(first.source.utf8))
    }

    @Test func canonicallyEquivalentArgumentKeyClearsGrantsAndChangesExecution() {
        let nfcKey = "caf\u{e9}"
        let nfdKey = "cafe\u{301}"
        #expect(nfcKey == nfdKey)
        #expect(!nfcKey.utf8.elementsEqual(nfdKey.utf8))

        var initial = rule(original)
        initial.values = [nfcKey: "custom.test"]
        initial.allowPolicy = true
        initial.allowHTTPS = true
        initial.caFingerprint = "fingerprint"

        var changed = initial
        changed.values = [nfdKey: "custom.test"]
        #expect(!changed.allowPolicy)
        #expect(!changed.allowHTTPS)
        #expect(changed.caFingerprint.isEmpty)
        #expect(!initial.sameExecution(as: changed))

        // Even with identical grants restored, differing UTF-8 key bytes remain a distinct execution.
        changed.allowPolicy = initial.allowPolicy
        changed.allowHTTPS = initial.allowHTTPS
        changed.caFingerprint = initial.caFingerprint
        #expect(initial == changed)
        #expect(!initial.sameExecution(as: changed))
    }

    @Test func delayedRefreshCannotUndoManualChanges() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let started = AsyncOneShot()
        let finish = AsyncOneShot()
        let content = Data(updated.utf8)
        let store = ModuleStore(file: file) { _, _, automatic in
            #expect(automatic)
            started.signal()
            await finish.wait()
            return content
        }
        try await store.save(remote())
        let check = Task { await store.refreshDueRemoteModules(at: .now.addingTimeInterval(86_401)) }
        await started.wait()
        let old = try #require(store.modules.first)
        try await store.setEnabled(false, id: old.id)
        finish.signal()
        await check.value
        #expect(store.pendingReviews.isEmpty && store.refreshErrors.isEmpty)
        #expect(store.modules.first?.source == original)
        #expect(store.modules.first?.enabled == false)
    }

    @Test func conflictingDownloadsRejectTheLateResponse() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let started = AsyncOneShot()
        let finish = AsyncOneShot()
        let first = Data(original.utf8)
        let second = Data(updated.utf8)
        let store = ModuleStore(file: file) { url, _, _ in
            if url.path == "/new" { return second }
            started.signal()
            await finish.wait()
            return first
        }
        let draft = remote()
        let slow = Task { try await store.download(draft) }
        await started.wait()
        var newer = draft
        newer.url = "https://modules.test/new"
        let downloaded = try await store.download(newer)
        finish.signal()
        await #expect(throws: CancellationError.self) { try await slow.value }
        #expect(downloaded.source == updated && !downloaded.enabled)
        #expect(store.modules.isEmpty)
    }

    @Test func cancelledRefreshCanRetryOnNextForeground() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        actor Fetcher {
            var attempts = 0
            let started = AsyncOneShot()
            let finish = AsyncOneShot()
            func fetch(_ data: Data) async -> Data {
                attempts += 1
                if attempts == 1 {
                    started.signal()
                    await finish.wait()
                }
                return data
            }
        }
        let fetcher = Fetcher()
        let data = Data(original.utf8)
        let store = ModuleStore(file: file) { _, _, _ in await fetcher.fetch(data) }
        try await store.save(remote())
        let due = Date.now.addingTimeInterval(86_401)
        let check = Task { await store.refreshDueRemoteModules(at: due) }
        await fetcher.started.wait()
        check.cancel()
        let retry = due.addingTimeInterval(1)
        Task { @MainActor in fetcher.finish.signal() }
        await store.refreshDueRemoteModules(at: retry)
        await check.value
        #expect(store.refreshErrors.isEmpty && store.pendingReviews.isEmpty)
        #expect(await fetcher.attempts == 2)
        #expect(store.modules.first?.updatedAt == retry)
        #expect(store.modules.first?.enabled == true)
    }

    @Test func savingDisabledModuleClearsPolicyAndHTTPSGrants() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fingerprint = String(repeating: "a", count: 64)
        let store = ModuleStore(file: file, certificate: {
            .init(url: file, fingerprint: fingerprint, trusted: true)
        })
        var module = SurgeModule()
        module.source = "[Rule]\nDOMAIN,example.test,DIRECT\n[MITM]\nhostname = api.example.test"
        module.enabled = true
        module.allowPolicy = true
        module.allowHTTPS = true
        module.caFingerprint = fingerprint
        try await store.save(module)

        var disabled = try #require(store.modules.first)
        disabled.enabled = false
        try await store.save(disabled)

        let saved = try #require(store.modules.first)
        #expect(!saved.enabled)
        #expect(!saved.allowPolicy)
        #expect(!saved.allowHTTPS)
        #expect(saved.caFingerprint.isEmpty)

        let reopened = try #require(ModuleStore(file: file).modules.first)
        #expect(reopened == saved)
        await #expect(throws: Error.self) { try await store.setEnabled(true, id: saved.id) }
    }
}
