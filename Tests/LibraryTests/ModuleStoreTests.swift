import Foundation
import Testing
@testable import Library

@MainActor
struct ModuleStoreTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("modules.json") }

    private func local(_ title: String) -> MitmModule {
        var module = MitmModule()
        module.name = title
        module.source = """
        mitm:
          enable: true
          domain: [example.org]
          ports: [443]
          rules:
            - url: '^https://example.org/test'
              action: reject
        """
        return module
    }

    @Test func roundTripOrderPermissionsAndHotReload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        var first = local("First")
        first.networkHosts = ["example.org"]
        first.autoQUIC = false
        let second = local("Second")
        try await confirmation(expectedCount: 4) { reloaded in
            let observer = NotificationCenter.default.addObserver(
                forName: ProfileStore.activeContentDidChange, object: nil, queue: nil
            ) { note in
                if note.object as? ModuleStore === store { reloaded() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try store.save(first)
            try store.save(second)
            try store.setEnabled(true, id: first.id)
            try store.setEnabled(true, id: second.id)
            try store.move(fromOffsets: [1], toOffset: 0)
            var renamed = try #require(store.modules.first)
            renamed.name = "New display name"
            try store.save(renamed)
            let reloaded = ModuleStore(file: file)
            #expect(reloaded.modules == store.modules)
            #expect(reloaded.modules.map(\.id) == [second.id, first.id])
            #expect(reloaded.modules.last?.networkHosts == ["example.org"])
            #expect(reloaded.modules.last?.autoQUIC == false)
            try store.setEnabled(false, id: first.id)
            try store.remove(id: first.id)
            #expect(ModuleStore(file: file).modules.map(\.id) == [second.id])
        }
    }

    @Test func combinedPolicyLimitsRejectChangesBeforePublication() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        func hosts(_ range: ClosedRange<Int>) -> String {
            "[Host]\n" + range.map { "h\($0).example.org = 192.0.2.1" }.joined(separator: "\n")
        }
        var first = MitmModule()
        first.enabled = true
        first.allowPolicy = true
        first.source = hosts(1...300)
        try store.save(first)
        var second = MitmModule()
        second.allowPolicy = true
        second.source = hosts(301...600)
        try store.save(second)
        let saved = try Data(contentsOf: file)
        #expect(throws: ModuleStoreError.routeLimit) { try store.setEnabled(true, id: second.id) }
        #expect(try Data(contentsOf: file) == saved)
        #expect(store.modules.map(\.enabled) == [true, false])
        second = try #require(store.modules.last)
        second.enabled = true
        second.source = hosts(301...512)
        try store.save(second)
        let atLimit = try Data(contentsOf: file)
        second = try #require(store.modules.last)
        second.source = hosts(301...513)
        #expect(throws: ModuleStoreError.routeLimit) { try store.save(second) }
        #expect(try Data(contentsOf: file) == atLimit)
        try store.setEnabled(false, id: first.id)
        try store.save(second)
        #expect(ModuleStore(file: file).modules.map(\.enabled) == [false, true])
    }

    @Test func cancelledRefreshCanRetryOnNextForeground() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        actor Fetcher {
            var attempts = 0
            let started = AsyncOneShot()
            let finish = AsyncOneShot()
            func fetch(_ data: Data, automatic: Bool) async throws -> Data {
                if automatic {
                    attempts += 1
                    if attempts == 1 {
                        started.signal()
                        await finish.wait()
                        try Task.checkCancellation()
                    }
                }
                return data
            }
        }
        let fetcher = Fetcher()
        let source = Data(local("Auto").source.utf8)
        let store = ModuleStore(file: file) { _, _, automatic in
            try await fetcher.fetch(source, automatic: automatic)
        }
        var remote = MitmModule()
        remote.url = "https://modules.example.org/demo"
        remote.enabled = true
        remote.automaticallyUpdates = true
        try store.save(try await store.download(remote))
        let before = store.modules
        let due = Date.now.addingTimeInterval(86_401)
        let original = Task { await store.refreshDueRemoteModules(at: due) }
        await fetcher.started.wait()
        original.cancel()
        #expect(store.refreshErrors.isEmpty)
        #expect(store.modules == before)
        let retry = due.addingTimeInterval(1)
        // Release the old download after the next foreground check begins.
        Task { @MainActor in fetcher.finish.signal() }
        await store.refreshDueRemoteModules(at: retry)
        await original.value
        #expect(store.refreshErrors.isEmpty)
        #expect(await fetcher.attempts == 2)
        #expect(store.modules.first?.updatedAt == retry)
    }

    @Test func staleEditCannotReenableOrRecreateDeletedModule() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        try store.save(local("First"))
        var old = try #require(store.modules.first)
        old.name = "Old editor"
        try store.setEnabled(true, id: old.id)
        #expect(throws: ModuleStoreError.changed) { try store.save(old) }
        try store.remove(id: old.id)
        #expect(throws: ModuleStoreError.changed) { try store.save(old) }
        #expect(ModuleStore(file: file).modules.isEmpty)
    }

    @Test func corruptCatalogIsNotOverwritten() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = Data("invalid".utf8)
        try original.write(to: file)
        let store = ModuleStore(file: file)
        #expect(store.loadError != nil)
        #expect(throws: ModuleStoreError.unreadable) { try store.save(local("Second")) }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func parameterChoicesAreValidatedBeforePublication() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModuleStore(file: file)
        var draft = local("Parameters")
        draft.source = "parameters: [{key: mode, title: Mode, choices: [red, blue], kind: choice, default: blue}]\n" + draft.source
        draft.values["mode"] = "red"
        try store.save(draft)
        var saved = try #require(ModuleStore(file: file).modules.first)
        let parameter = try #require(saved.parameters.first)
        #expect(parameter.key == "mode")
        #expect(parameter.defaultValue == "blue")
        #expect(parameter.choices == ["red", "blue"])
        saved.values["mode"] = "unknown"
        #expect(throws: ProfileValidationError.self) { try store.save(saved) }
        #expect(ModuleStore(file: file).modules.first?.values["mode"] == "red")
    }

    @Test func scriptsAreDownloadedOnlyOnRequestAndPrunedWhenUnused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let script = "https://assets.test/test.js"
        let store = ModuleStore(file: file) { url, limit, _ in
            #expect(url.absoluteString == script)
            #expect(limit == 2 * 1024 * 1024)
            return Data("$done({});".utf8)
        }
        var draft = MitmModule()
        draft.source = """
        hostname = example.test
        ^https://example[.]test/ad url reject
        ^https://example[.]test/demo url script-response-body \(script)
        """
        let offline = try store.preview(draft)
        #expect(offline.scriptURLs == [script])
        #expect(offline.scripts.isEmpty)
        try store.save(offline)
        #expect(throws: ModuleStoreError.missingScripts) { try store.setEnabled(true, id: draft.id) }
        let cached = try await store.download(try #require(store.modules.first))
        try store.save(cached)
        let restored = ModuleStore(file: file) { _, _, _ in throw URLError(.notConnectedToInternet) }
        try restored.setEnabled(true, id: draft.id)
        var edited = try #require(restored.modules.first)
        #expect(edited.scripts == [script: "$done({});"])
        edited.source = local("Replacement").source
        try restored.save(edited)
        #expect(restored.modules.first?.scripts.isEmpty == true)
    }

    @Test func downloadStaysADraftAndRejectsUnsafeURLs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let source = local("Draft").source
        let store = ModuleStore(file: file) { url, limit, _ in
            #expect(url.absoluteString == "https://example.org/test.yaml")
            #expect(limit == MitmModule.maximumSourceBytes)
            return Data(source.utf8)
        }
        var draft = MitmModule()
        for invalid in ["http://example.org", "https://user:pass@example.org", "file:///private/file"] {
            draft.url = invalid
            await #expect(throws: ModuleStoreError.invalidURL) { try await store.download(draft) }
        }
        draft.url = "https://example.org/test.yaml"
        let result = try await store.download(draft)
        #expect(result.source == source)
        #expect(!result.enabled)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try store.save(result)
        let offline = ModuleStore(file: file) { _, _, _ in throw URLError(.notConnectedToInternet) }
        let saved = try #require(offline.modules.first)
        await #expect(throws: URLError.self) { try await offline.download(saved) }
        try offline.setEnabled(true, id: saved.id)
        #expect(ModuleStore(file: file).modules.first?.source == source)
    }

    @Test func sharedLargeScriptsSurviveReorderAndOwnerRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let body = "/*" + String(repeating: "x", count: 320 * 1024) + "*/\n$done({})"
        let store = ModuleStore(file: file) { _, _, _ in Data(body.utf8) }
        for name in ["a", "b"] {
            var module = MitmModule()
            module.source = """
            hostname = example.org
            ^https://example.org/\(name) url script-response-body https://files.example/\(name).js
            """
            try store.save(try await store.download(module))
        }
        let stored = try Data(contentsOf: file)
        #expect(stored.count < body.utf8.count + 8192)
        let loaded = ModuleStore(file: file)
        #expect(loaded.modules == store.modules)
        try loaded.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        let owner = try #require(loaded.modules.first)
        try loaded.remove(id: owner.id)
        let remaining = try #require(ModuleStore(file: file).modules.first)
        #expect(remaining.scripts["https://files.example/a.js"] == body)
    }

    @Test func binaryResourcesAreCheckedBeforeEnablingAndPersistOffline() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let asset = "https://cdn.test/icon.png"
        let bytes = Data([137, 80, 78, 71, 0, 255])
        let store = ModuleStore(file: file) { url, limit, automatic in
            #expect(!automatic)
            #expect(url.absoluteString == asset)
            #expect(limit == 1_048_576)
            return bytes
        }
        var draft = MitmModule()
        draft.source = """
        [MITM]
        hostname = example.test
        [Map Local]
        ^https://example.test/mock data-type=file, data=\(asset)
        """
        try store.save(draft)
        #expect(throws: ModuleStoreError.missingFiles) { try store.setEnabled(true, id: draft.id) }
        let downloaded = try await store.download(try #require(store.modules.first))
        #expect(downloaded.fileURLs == [asset])
        try store.save(downloaded)
        let offline = ModuleStore(file: file) { _, _, _ in throw URLError(.notConnectedToInternet) }
        try offline.setEnabled(true, id: draft.id)
        #expect(offline.modules.first?.files[asset] == bytes)
    }

    @Test func legacyModulesDoNotGainNewPermissions() throws {
        let data = Data("""
        {"id":"20f00daa-3d4d-4ddd-820f-aad0f1e5c788","name":"Old","enabled":true,
         "source":"mitm: {}","url":"","values":{},"networkHosts":[],"autoQUIC":true,
         "scripts":{},"format":"ProxyCat","description":"","parameters":[],"warnings":[],"scriptURLs":[]}
        """.utf8)
        let saved = try JSONDecoder().decode(MitmModule.self, from: data)
        #expect(!saved.allowPolicy)
        #expect(!saved.allowControl)
        #expect(!saved.automaticallyUpdates)
        #expect(saved.files.isEmpty)
        #expect(saved.panels.isEmpty)
    }

    @Test func automaticUpdatesPreserveGrantsAndRequireReviewForNewScope() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = local("Original").source
        let updated = initial.replacingOccurrences(of: "/test", with: "/revised")
        let store = ModuleStore(file: file) { _, _, automatic in Data((automatic ? updated : initial).utf8) }
        var remote = MitmModule()
        remote.url = "https://modules.test/rules.yaml"
        remote.enabled = true
        remote.automaticallyUpdates = true
        remote.networkHosts = ["api.test"]
        try store.save(try await store.download(remote))
        let tomorrow = Date.now.addingTimeInterval(86_401)
        await store.refreshDueRemoteModules(at: tomorrow)
        #expect(store.refreshErrors.isEmpty)
        #expect(store.modules.first?.source == updated)
        #expect(store.modules.first?.networkHosts == remote.networkHosts)

        let changedScope = initial.replacingOccurrences(of: "example.org", with: "different.test")
        let newStore = ModuleStore(file: file) { _, _, _ in Data(changedScope.utf8) }
        await newStore.refreshDueRemoteModules(at: tomorrow.addingTimeInterval(86_401))
        #expect(newStore.refreshErrors[remote.id] == ModuleStoreError.review.localizedDescription)
        var saved = try #require(newStore.modules.first)
        #expect(saved.source == updated)
        saved.allowPolicy = true
        try newStore.save(saved)
        #expect(newStore.modules.first?.automaticallyUpdates == false)
    }

    @Test func automaticUpdatesDoNotContactNewResourceURLs() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = local("Original").source
        let store = ModuleStore(file: file) { url, _, automatic in
            #expect(url.host == "modules.test")
            let newResource = """
            hostname = example.test
            ^https://example.test/demo url script-response-body https://other.test/a.js
            """
            return Data((automatic ? newResource : initial).utf8)
        }
        var remote = MitmModule()
        remote.url = "https://modules.test/rules.conf"
        remote.enabled = true
        remote.automaticallyUpdates = true
        try store.save(try await store.download(remote))
        await store.refreshDueRemoteModules(at: Date.now.addingTimeInterval(86_401))
        #expect(store.refreshErrors[remote.id] == ModuleStoreError.review.localizedDescription)
        #expect(store.modules.first?.source == initial)
    }
}
