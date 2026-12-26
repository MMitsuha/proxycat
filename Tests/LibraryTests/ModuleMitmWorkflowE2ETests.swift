import Foundation
import Testing
@testable import Library

@MainActor
@Suite(.serialized)
struct ModuleMitmWorkflowE2ETests {
    private let fm = FileManager.default

    private func makeTempDirectory() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("proxycat-module-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func nativeAndThirdPartyModulesInspectDebugReorderPauseResumeAndRuleOverlayE2E() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let manifestFile = root.appendingPathComponent("modules.json")

        let thirdPartyScriptURL = "https://scripts.example.test/rewrite.js"
        let thirdPartyScriptBody = """
        let body = JSON.parse($response.body);
        body.patchedBy = "third-party";
        body.count = (body.count || 0) + 10;
        $done({ body: JSON.stringify(body) });
        """

        // Offline deterministic fetcher serving remote scripts and modules.
        let store = ModuleStore(file: manifestFile) { url, _, _ in
            if url.absoluteString == thirdPartyScriptURL {
                return Data(thirdPartyScriptBody.utf8)
            }
            throw URLError(.fileDoesNotExist)
        }

        // 1. Create and inspect a native ProxyCat YAML module with parameters, header rewrite, and JS rewrite.
        var native = MitmModule()
        native.name = "Native API Tweaker"
        native.enabled = true
        native.networkHosts = ["api.example.com"]
        native.source = """
        parameters:
          - { key: tag, title: Tag, default: default-tag }
          - { key: host, title: Target Host, default: api.example.com }
        mitm:
          domain: ['{{host}}']
          ports: [443]
          rules:
            - url: '^https://api[.]example[.]com/demo$'
              action: request-header
              header: X-ProxyCat-Tag
              operation: set
              new: '{{tag}}'
            - url: '^https://api[.]example[.]com/demo$'
              action: response-js
              script: |
                function rewrite(message) {
                  const payload = JSON.parse(message.body)
                  console.log("native-tag", "{{tag}}")
                  payload.tag = "{{tag}}"
                  payload.count += 1
                  message.body = JSON.stringify(payload)
                  return message
                }
        """
        native.values = ["tag": "prod-v2", "host": "api.example.com"]

        let nativePreview = try store.preview(native)
        #expect(nativePreview.format == "ProxyCat")
        #expect(nativePreview.parameters.map(\.key) == ["tag", "host"])
        try store.save(nativePreview)

        // 2. Import a third-party Surge-style module with MITM script, routing rule, and host override.
        var thirdParty = MitmModule()
        thirdParty.name = "Third-Party Overlay"
        thirdParty.source = """
        #!name=Third-Party Overlay
        #!desc=Adds routing policy and JSON rewrite
        [Rule]
        DOMAIN,routed.example.test,REJECT
        [Host]
        override.example.test = 192.0.2.42
        [MITM]
        hostname = api.example.com
        [Script]
        rewrite-demo = type=http-response,pattern=^https://api[.]example[.]com/demo$,requires-body=1,script-path=\(thirdPartyScriptURL)
        """

        // Inspect permissions before vs after granting policy/control.
        let deniedImpact = try ModuleStore.inspect(thirdParty)
        #expect(deniedImpact.details?.routeCount == 0)
        #expect(deniedImpact.details?.hostOverrides.isEmpty == true)
        #expect(deniedImpact.downloadHosts == ["scripts.example.test"])

        thirdParty.allowPolicy = true
        thirdParty.allowControl = true
        let grantedImpact = try ModuleStore.inspect(thirdParty)
        #expect(grantedImpact.details?.routeCount == 1)
        #expect(grantedImpact.details?.hostOverrides == ["override.example.test"])

        let grantDiff = ModuleAuthorizationChanges(from: deniedImpact, to: grantedImpact)
        #expect(grantDiff.added.contains(.policy))
        #expect(grantDiff.added.contains(.control))
        #expect(grantDiff.added.contains(.override("override.example.test")))

        // Save offline first -> enabling must fail until referenced script is downloaded.
        try store.save(thirdParty)
        #expect(throws: ModuleStoreError.missingScripts) {
            try store.setEnabled(true, id: thirdParty.id)
        }

        // Download script via offline fetcher, persist, and enable.
        let savedThirdParty = try #require(store.modules.first { $0.id == thirdParty.id })
        var downloadedThirdParty = try await store.download(savedThirdParty)
        #expect(downloadedThirdParty.scripts[thirdPartyScriptURL] == thirdPartyScriptBody)
        downloadedThirdParty.enabled = true
        try store.save(downloadedThirdParty)

        // 3. Analyze combined impact across both enabled modules: order and host overlap detection.
        let impacts = try await ModuleImpact.analyze(store.modules)
        #expect(impacts.map(\.order) == [1, 2])
        #expect(impacts[0].overlaps == ["api.example.com"])
        #expect(impacts[1].overlaps == ["api.example.com"])
        #expect(impacts[1].details?.scriptRuleCount == 1)
        #expect(impacts[1].resourceBytes > Int64(thirdPartyScriptBody.utf8.count))

        // 4. Run ModuleDebug offline against both modules and verify transformed exchanges & diffs.
        var nativeSample = ModuleDebugSample()
        nativeSample.url = "https://api.example.com/demo"
        nativeSample.pattern = "^https://api[.]example[.]com/demo$"
        nativeSample.values = ["tag": "debug-tag", "host": "api.example.com"]
        let savedNative = try #require(store.modules.first { $0.id == native.id })
        let nativeDebug = try nativeSample.run(savedNative)
        #expect(nativeDebug.error.isEmpty)
        #expect(nativeDebug.inScope)
        #expect(nativeDebug.patternMatched == true)
        #expect(nativeDebug.matches.count == 2)
        #expect(nativeDebug.after?.request.headers["X-Proxycat-Tag"] == ["debug-tag"]
            || nativeDebug.after?.request.headers["X-ProxyCat-Tag"] == ["debug-tag"])
        #expect(nativeDebug.after?.response.body.contains("\"tag\":\"debug-tag\"") == true)
        #expect(nativeDebug.after?.response.body.contains("\"count\":2") == true)
        #expect(nativeDebug.logs.contains { $0.contains("debug-tag") })
        let nativeDiff = ModuleDebugResult.changes(
            from: try #require(nativeDebug.before?.response.rendered(formatJSON: true)),
            to: try #require(nativeDebug.after?.response.rendered(formatJSON: true))
        )
        #expect(nativeDiff.contains("+ "))

        var thirdPartySample = ModuleDebugSample()
        thirdPartySample.url = "https://api.example.com/demo"
        let activeThirdParty = try #require(store.modules.first { $0.id == thirdParty.id })
        let thirdPartyDebug = try thirdPartySample.run(activeThirdParty)
        #expect(thirdPartyDebug.error.isEmpty)
        #expect(thirdPartyDebug.inScope)
        #expect(thirdPartyDebug.after?.response.body.contains("\"patchedBy\":\"third-party\"") == true)
        #expect(thirdPartyDebug.after?.response.body.contains("\"count\":11") == true)

        // 5. Verify enabled policy module's rule overlays a profile inside real RuleTester.
        let rawManifestData = try Data(contentsOf: manifestFile)
        let overlayResults = try RuleTester.evaluate(
            [
                RuleTestCase(destination: "routed.example.test"),
                RuleTestCase(destination: "ordinary.example.test"),
            ],
            yaml: "rules:\n  - MATCH,DIRECT\n",
            modules: rawManifestData,
            profileID: UUID()
        )
        #expect(overlayResults[0].policy == "REJECT")
        #expect(overlayResults[0].match?.module == true)
        #expect(overlayResults[1].policy == "DIRECT")
        #expect(overlayResults[1].match?.module == false)

        // 6. Reorder, toggle, pause across relaunch, resume, and verify final persisted manifest.
        try store.move(fromOffsets: IndexSet(integer: 1), toOffset: 0)
        #expect(store.modules.map(\.id) == [thirdParty.id, native.id])

        try store.pauseEnabledModules()
        #expect(store.modules.allSatisfy { !$0.enabled })
        #expect(store.pausedModuleIDs == [thirdParty.id, native.id])

        let relaunchedPaused = ModuleStore(file: manifestFile) { _, _, _ in throw URLError(.notConnectedToInternet) }
        #expect(relaunchedPaused.modules.map(\.id) == [thirdParty.id, native.id])
        #expect(relaunchedPaused.modules.allSatisfy { !$0.enabled })
        #expect(relaunchedPaused.pausedModuleIDs == [thirdParty.id, native.id])

        try relaunchedPaused.resumePausedModules()
        #expect(relaunchedPaused.modules.allSatisfy { $0.enabled })
        #expect(relaunchedPaused.pausedModuleIDs.isEmpty)

        // Disable native module, reload fresh store, and verify manifest on disk matches active set.
        try relaunchedPaused.setEnabled(false, id: native.id)
        let finalStore = ModuleStore(file: manifestFile) { _, _, _ in throw URLError(.notConnectedToInternet) }
        #expect(finalStore.modules.map(\.id) == [thirdParty.id, native.id])
        #expect(finalStore.modules.map(\.enabled) == [true, false])
        #expect(finalStore.modules[0].scripts[thirdPartyScriptURL] == thirdPartyScriptBody)
        #expect(finalStore.modules[1].values["tag"] == "prod-v2")
    }

    @Test func surgeAndLoonRoutingFollowsSavedPermissionsAndProfileGroups() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("modules.json")
        let address = "https://modules.example.test/reader.lpx"
        let store = ModuleStore(file: file) { url, _, _ in
            #expect(url.absoluteString == address)
            return Data("[Rule]\nDOMAIN-SUFFIX,reader.example.test".utf8)
        }
        var loon = MitmModule()
        loon.url = address
        loon.enabled = true
        loon.allowPolicy = true
        try store.save(try await store.download(loon))

        var surge = MitmModule()
        surge.enabled = true
        surge.source = """
        #!arguments=filter:YES
        [Rule]
        DOMAIN-WILDCARD,*edge*.reader.example.test,REJECT-NO-DROP,pre-matching,extended-matching //!REQUIREMENT "'{{{filter}}}' != 'NO'"
        DOMAIN,static.example.test,REJECT
        """
        try store.save(surge)
        let fallback = "rules: ['MATCH,DIRECT']"
        let profile = "proxy-groups: [{name: PROXY, type: select, proxies: [DIRECT]}]\n" + fallback
        func route(_ yaml: String) throws -> [String] {
            // Feed the bytes published for the extension straight into the core.
            let cases = ["cdn-edge-2.reader.example.test", "static.example.test", "other.example.test"]
            let results = try RuleTester.evaluate(
                cases.map { RuleTestCase(destination: $0) }, yaml: yaml, modules: Data(contentsOf: file)
            )
            #expect(results.allSatisfy { $0.isConclusive })
            #expect(results.last?.match?.module == false)
            return results.map(\.policy)
        }
        #expect(try route(fallback) == ["DIRECT", "DIRECT", "DIRECT"])
        #expect(try route(profile) == ["PROXY", "DIRECT", "DIRECT"])

        // Surge pre-matching outranks the earlier Loon module only with permission.
        let reopened = ModuleStore(file: file)
        var saved = try #require(reopened.modules.first { $0.id == surge.id })
        saved.allowPolicy = true
        try reopened.save(saved)
        #expect(try route(profile) == ["REJECT", "REJECT", "DIRECT"])
        saved = try #require(reopened.modules.first { $0.id == surge.id })
        saved.values["filter"] = "NO"
        try reopened.save(saved)
        #expect(try route(profile) == ["PROXY", "REJECT", "DIRECT"])
        #expect(try route(fallback) == ["DIRECT", "REJECT", "DIRECT"])
        try reopened.setEnabled(false, id: surge.id)
        #expect(try route(profile) == ["PROXY", "DIRECT", "DIRECT"])
    }

    @Test func loonScriptSwitchControlsCachedResourcesAndTypedReplayAfterRelaunch() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("modules.json")
        let plugin = root.appendingPathComponent("reader.lpx")
        let script = "https://assets.example.test/reader.js"
        try """
        [Argument]
        active = switch,false
        label = input,"untitled"
        limit = input,3,type=number
        compact = switch,false
        [MITM]
        hostname = reader.example.test
        [Script]
        http-response /books$ script-path=\(script),argument=[{label},{limit},{compact}],enable={active}
        [Rewrite]
        response if ${url} ~= /status$/ then response.body.mock("text", "ready", 201)
        """.write(to: plugin, atomically: true, encoding: .utf8)
        let store = ModuleStore(file: file) { url, _, _ in
            #expect(url.absoluteString == script)
            return Data("$done({body:JSON.stringify([$argument.label,$argument.limit,$argument.compact])})".utf8)
        }
        var draft = MitmModule()
        draft.source = try MitmModule.readSource(from: plugin)
        draft.enabled = true
        // A comma or unmatched bracket in the label must not swallow the following enable option.
        draft.values = ["label": "volumes, [A", "limit": "12", "compact": "true"]
        try store.save(draft)
        var edit = try #require(store.modules.first)
        let before = try ModuleStore.inspect(edit)
        #expect(edit.format == "Loon")
        #expect(edit.scriptURLs.isEmpty)
        let original = try Data(contentsOf: file)
        edit.values["active"] = "true"
        #expect(throws: ModuleStoreError.missingScripts) { try store.save(edit) }
        #expect(try Data(contentsOf: file) == original)

        let downloaded = try await store.download(edit)
        let changes = ModuleAuthorizationChanges(from: before, to: try ModuleStore.inspect(downloaded))
        #expect(changes.added.contains(.scriptRules))
        #expect(changes.added.contains(.download("assets.example.test")))
        try store.save(downloaded)
        let offline = ModuleStore(file: file) { _, _, _ in throw URLError(.notConnectedToInternet) }
        var saved = try #require(offline.modules.first)
        #expect(saved.values == edit.values)
        var sample = ModuleDebugSample()
        sample.url = "https://reader.example.test/books"
        sample.values = saved.values
        let result = try sample.run(saved)
        #expect(result.error.isEmpty)
        #expect(result.after?.response.body == #"["volumes, [A",12,true]"#)

        saved.values["active"] = "false"
        try offline.save(saved)
        let disabled = try #require(ModuleStore(file: file).modules.first)
        #expect(disabled.enabled && disabled.scripts.isEmpty && disabled.scriptURLs.isEmpty)
        sample.values = disabled.values
        let unchanged = try sample.run(disabled)
        #expect(unchanged.error.isEmpty && unchanged.inScope && unchanged.matches.isEmpty)
        #expect(unchanged.after?.response.body == sample.responseBody)
        sample.url = "https://reader.example.test/status"
        let status = try sample.run(disabled)
        #expect(status.localReply && status.after?.response.status == 201 && status.after?.response.body == "ready")
    }

    @Test func stashTilesShareOneDownloadAndRequireReviewForScheduleChanges() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("modules.json")
        let source = """
        name: Library
        tiles:
          - {name: books, title: Books, argument: books, interval: 600}
          - {name: authors, title: Authors, argument: authors, interval: 900}
        script-providers:
          books: {url: ../shared.js}
          authors: {url: ../shared.js}
        """
        let address = "https://modules.example.test/reader/status.stoverride"
        let script = "https://modules.example.test/shared.js"
        // One fetch on install and one on refresh, even though both tiles need the script.
        try await confirmation(expectedCount: 2) { fetchedScript in
            let store = ModuleStore(file: file) { url, _, automatic in
                switch url.absoluteString {
                case address:
                    let update = source.replacingOccurrences(of: "interval: 600", with: "interval: 60")
                    return Data((automatic ? update : source).utf8)
                case script:
                    fetchedScript()
                    return Data("$done({title:$argument})".utf8)
                default:
                    throw URLError(.fileDoesNotExist)
                }
            }
            var remote = MitmModule()
            remote.url = address
            remote.automaticallyUpdates = true
            remote.enabled = true
            try store.save(try await store.download(remote))
            let installed = try Data(contentsOf: file)
            await store.refreshDueRemoteModules(at: Date.now.addingTimeInterval(86_401))
            let review = try #require(store.pendingReviews[remote.id])
            #expect(review.scopeChanged && !review.resourcesChanged)
            #expect(try Data(contentsOf: file) == installed)
        }
        let restored = try #require(ModuleStore(file: file).modules.first)
        #expect(restored.format == "Stash")
        #expect(restored.scriptURLs == [script] && restored.scripts.count == 1)
        #expect(restored.panels.map(\.job) == ["books", "authors"])
        #expect(restored.panels.map(\.interval) == [600, 900])
        #expect(try ModuleStore.inspect(restored).details?.jobCount == 2)
    }

    @Test func remoteModuleReviewGuardAndMitmCaptureStoreLifecycleE2E() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let manifestFile = root.appendingPathComponent("modules.json")

        let initialSource = """
        mitm:
          domain: [safe.example.org]
          ports: [443]
          rules:
            - url: '^https://safe[.]example[.]org/v1$'
              action: reject
        """
        let expandedSource = """
        mitm:
          domain: [safe.example.org, extra.example.org]
          ports: [443]
          rules:
            - url: '^https://extra[.]example[.]org/v1$'
              action: reject
        """

        // 1. Remote automatic update expands MITM scope -> blocked for manual review, manifest unchanged.
        let store = ModuleStore(file: manifestFile) { _, _, automatic in
            Data((automatic ? expandedSource : initialSource).utf8)
        }
        var remote = MitmModule()
        remote.url = "https://updates.example.test/module.yaml"
        remote.enabled = true
        remote.automaticallyUpdates = true
        try store.save(try await store.download(remote))
        let persistedBeforeRefresh = try Data(contentsOf: manifestFile)

        await store.refreshDueRemoteModules(at: Date.now.addingTimeInterval(86_401))
        let review = try #require(store.pendingReviews[remote.id])
        #expect(review.scopeChanged)
        #expect(review.added.contains(.traffic("https://extra.example.org:443")))
        #expect(try Data(contentsOf: manifestFile) == persistedBeforeRefresh)

        // 2. MitmCaptureStore reads published capture entries, rotates generation on clear, and isolates old files.
        let captureDir = root.appendingPathComponent("MITM", isDirectory: true)
        try fm.createDirectory(at: captureDir, withIntermediateDirectories: true)

        func writeCapture(name: String, timestamp: Int64, url: String) throws {
            let payload: [String: Any] = [
                "timestamp": timestamp,
                "phase": "response",
                "action": "response-js",
                "rule": "^https://safe[.]example[.]org/v1$",
                "url": url,
                "outcome": "modified",
                "durationMs": 3.5,
                "before": ["startLine": "HTTP/1.1 200 OK", "headers": "Content-Type: application/json", "body": "{\"v\":1}", "bodyState": "complete"],
                "after": ["startLine": "HTTP/1.1 200 OK", "headers": "Content-Type: application/json", "body": "{\"v\":2}", "bodyState": "complete"],
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            try data.write(to: captureDir.appendingPathComponent(name))
        }

        try writeCapture(name: "1778484600000-0000000000000000001-1-initial.json", timestamp: 1_778_484_600_000, url: "https://safe.example.org/v1?a=1")
        try writeCapture(name: "1778484601000-0000000000000000002-1-initial.json", timestamp: 1_778_484_601_000, url: "https://safe.example.org/v1?a=2")

        let captureStore = MitmCaptureStore(directory: captureDir)
        let loaded = try await captureStore.loadRecent()
        #expect(loaded.count == 2)
        #expect(loaded[0].url == "https://safe.example.org/v1?a=2")
        #expect(loaded[1].url == "https://safe.example.org/v1?a=1")

        try await captureStore.clear()
        #expect(try await captureStore.loadRecent().isEmpty)

        // A late capture from the old generation is ignored; one matching the new generation is visible.
        let activeGeneration = try String(contentsOf: captureDir.appendingPathComponent(".cleared-through"), encoding: .utf8).trimmed
        try writeCapture(name: "1778484602000-0000000000000000003-1-initial.json", timestamp: 1_778_484_602_000, url: "https://safe.example.org/stale")
        try writeCapture(name: "1778484603000-0000000000000000004-1-\(activeGeneration).json", timestamp: 1_778_484_603_000, url: "https://safe.example.org/fresh")

        let freshCaptureStore = MitmCaptureStore(directory: captureDir)
        let afterClear = try await freshCaptureStore.loadRecent()
        #expect(afterClear.map(\.url) == ["https://safe.example.org/fresh"])
    }
}
