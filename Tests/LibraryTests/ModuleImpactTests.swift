import Foundation
import Testing
@testable import Library

struct ModuleImpactTests {
    private func module(_ host: String, enabled: Bool = true) -> MitmModule {
        var module = MitmModule()
        module.enabled = enabled
        module.name = host
        module.source = """
        mitm:
          domain: [\(host)]
          rules:
            - url: '^https://'
              action: reject
        """
        return module
    }

    @Test func projectionUsesExpandedDomainsAndUserGrants() throws {
        var input = module("'{{host}}'")
        input.source = "parameters: [{key: host, default: old.example.org}]\n" + input.source
        input.values["host"] = "new.example.org"
        input.networkHosts = ["API.example.org", "api.example.org"]
        let impact = try ModuleStore.inspect(input)
        let compiled = try #require(impact.details)
        #expect(compiled.scopes.first?.domains == ["new.example.org"])
        #expect(compiled.scopes.first?.ports == [443])
        #expect(compiled.ruleCount == 1)
        #expect(compiled.scriptRuleCount == 0)
        #expect(impact.networkHosts == ["api.example.org"])
        #expect(impact.downloadHosts.isEmpty)
        #expect(impact.resourceBytes == Int64(input.source.utf8.count))
    }

    @Test func policyProjectionReflectsPermissionInsteadOfRawSource() throws {
        var input = MitmModule()
        input.source = """
        [Rule]
        DOMAIN,example.org,DIRECT
        [Host]
        static.example.org = 192.0.2.1
        """
        let denied = try ModuleStore.inspect(input)
        #expect(denied.details?.routeCount == 0)
        #expect(denied.details?.hostOverrides.isEmpty == true)
        input.allowPolicy = true
        input.allowControl = true
        let granted = try ModuleStore.inspect(input)
        #expect(granted.details?.routeCount == 1)
        #expect(granted.details?.hostOverrides == ["static.example.org"])
        let changes = ModuleAuthorizationChanges(from: denied, to: granted)
        #expect(changes.added.contains(.policy))
        #expect(changes.added.contains(.control))
        #expect(changes.added.contains(.override("static.example.org")))
    }

    @Test func overlapRespectsEnabledOrderProtocolPortsAndExclusions() throws {
        func scope(_ host: String, port: UInt16 = 443, plain: Bool = false,
                   exclude: [String] = [], all: Bool = false) -> ModuleImpact.Scope {
            .init(domains: [host], exclude: exclude, ports: all ? [] : [port], allPorts: all, httpOnly: plain)
        }
        func entry(_ scopes: [ModuleImpact.Scope], enabled: Bool = true, bypass: [String] = []) -> ModuleImpact {
            .init(module: module("test.example.org", enabled: enabled),
                  details: .init(scopes: scopes, bypass: bypass, hostOverrides: [], ruleCount: 1,
                                 scriptRuleCount: 0, jobCount: 0, routeCount: 0))
        }
        let entries = try ModuleImpact.ordered([
            entry([scope("*.example.org", exclude: ["excluded.example.org"])]),
            entry([scope("api.example.org")], enabled: false),
            entry([scope("API.example.org")]),
            entry([scope("excluded.example.org")]),
            entry([scope("site.example.org", plain: true)]),
            entry([scope("other.example.org", port: 8443)]),
            entry([scope("nested.sub.example.org")]),
            entry([scope("skip.example.org")], bypass: ["skip.example.org"]),
            entry([scope("test.example.net", all: true),
                   scope("unrelated.example.net", port: 8443, exclude: ["test.example.net"])]),
            entry([scope("test.example.net", port: 8443)]),
            entry([scope("test.example.net", port: 443)])
        ])
        #expect(entries.map(\.order) == [1, nil, 2, 3, 4, 5, 6, 7, 8, 9, 10])
        #expect(entries.map(\.overlaps) == [
            ["api.example.org"], [], ["api.example.org"], [], [], [], [], [],
            ["test.example.net"], [], ["test.example.net"]
        ])
    }

    @Test func updatesCompareTrafficGrantsAndDownloadHostsWithoutURLs() throws {
        var original = module("old.example.org")
        original.networkHosts = ["network.example.org"]
        let before = try ModuleStore.inspect(original)
        var updated = before.module
        updated.source = module("new.example.org").source
        updated.networkHosts = []
        updated.autoQUIC = false
        updated.url = "https://downloads.example.org/private?token=redacted"
        updated.updatedAt = .now
        let after = try ModuleStore.inspect(updated)
        let changes = ModuleAuthorizationChanges(from: before, to: after)
        #expect(changes.scopeChanged)
        #expect(changes.resourcesChanged)
        #expect(changes.added.contains(.traffic("https://new.example.org:443")))
        #expect(changes.added.contains(.download("downloads.example.org")))
        #expect(changes.removed.contains(.traffic("https://old.example.org:443")))
        #expect(changes.removed.contains(.network("network.example.org")))
        #expect(changes.removed.contains(.quic))
        #expect(!String(describing: changes).contains("token"))
        var sameHost = after.module
        sameHost.url = "https://downloads.example.org/changed"
        sameHost.updatedAt = .now
        let moved = try ModuleStore.inspect(sameHost)
        let newURL = ModuleAuthorizationChanges(from: after, to: moved)
        #expect(newURL.resourcesChanged)
        #expect(newURL.added.isEmpty && newURL.removed.isEmpty)
        #expect(ModuleAuthorizationChanges(from: before, to: before).isEmpty)
    }

    @MainActor @Test func blockedUpdatePreservesSavedScopeAndExposesReview() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = module("old.example.org").source
        let replacement = module("new.example.org").source
        let store = ModuleStore(file: root.appendingPathComponent("modules.json")) { _, _, automatic in
            Data((automatic ? replacement : original).utf8)
        }
        var remote = MitmModule()
        remote.url = "https://downloads.example.org/module.yaml"
        remote.enabled = true
        remote.automaticallyUpdates = true
        try store.save(try await store.download(remote))
        await store.refreshDueRemoteModules(at: Date.now.addingTimeInterval(86_401))
        let review = try #require(store.pendingReviews[remote.id])
        #expect(review.added.contains(.traffic("https://new.example.org:443")))
        #expect(store.modules.first?.source == original)
        var edited = try #require(store.modules.first)
        edited.automaticallyUpdates = false
        try store.save(edited)
        #expect(store.pendingReviews.isEmpty)
    }

    @MainActor @Test func newResourceReviewDoesNotContactHostOrClaimIncompleteScopeWasRemoved() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = module("old.example.org").source
        let updated = """
        hostname = example.test
        ^https://example.test/demo url script-response-body https://cdn.example.org/a.js?token=private
        """
        let store = ModuleStore(file: root.appendingPathComponent("modules.json")) { url, _, automatic in
            #expect(url.host == "downloads.example.org")
            return Data((automatic ? updated : original).utf8)
        }
        var remote = MitmModule()
        remote.url = "https://downloads.example.org/module.yaml"
        remote.enabled = true
        remote.automaticallyUpdates = true
        try store.save(try await store.download(remote))
        await store.refreshDueRemoteModules(at: Date.now.addingTimeInterval(86_401))
        let review = try #require(store.pendingReviews[remote.id])
        #expect(review.resourcesChanged)
        #expect(!review.scopeChanged)
        #expect(review.added == [.download("cdn.example.org")])
        #expect(review.removed.isEmpty)
        #expect(store.modules.first?.source == original)
    }

    @MainActor @Test func pauseRestoresOnlyUnchangedPreviouslyEnabledModulesAcrossLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("modules.json")
        let store = ModuleStore(file: file)
        let first = module("one.example.org")
        let second = module("two.example.org")
        let disabled = module("off.example.org", enabled: false)
        let manual = module("changed.example.org")
        for entry in [first, disabled, second, manual] { try store.save(entry) }
        let stale = try #require(store.modules.first)
        try store.pauseEnabledModules()
        #expect(store.modules.allSatisfy { !$0.enabled })
        #expect(throws: ModuleStoreError.changed) { try store.save(stale) }
        let relaunched = ModuleStore(file: file)
        #expect(relaunched.pausedModuleIDs == [first.id, second.id, manual.id])
        var edited = relaunched.modules[2]
        edited.networkHosts = ["new.example.org"]
        try relaunched.save(edited)
        try relaunched.setEnabled(true, id: manual.id)
        try relaunched.setEnabled(false, id: manual.id)
        #expect(relaunched.pausedModuleIDs == [first.id])
        try relaunched.resumePausedModules()
        let resumed = ModuleStore(file: file)
        #expect(resumed.modules.map(\.id) == [first.id, disabled.id, second.id, manual.id])
        #expect(resumed.modules.map(\.enabled) == [true, false, false, false])
        #expect(resumed.pausedModuleIDs.isEmpty)
        #expect(resumed.modules[2].networkHosts == ["new.example.org"])
    }

    @MainActor @Test func failedResumeLeavesEntireCatalogPaused() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("modules.json")
        let store = ModuleStore(file: file)
        try store.save(module("valid.example.org"))
        var invalid = module("old.example.org")
        invalid.revision = UUID()
        invalid.source = "invalid"
        try JSONEncoder().encode(store.modules + [invalid]).write(to: file)
        store.reload()
        try store.pauseEnabledModules()
        let paused = try Data(contentsOf: file)
        #expect(throws: (any Error).self) { try store.resumePausedModules() }
        #expect(try Data(contentsOf: file) == paused)
        #expect(store.modules.allSatisfy { !$0.enabled })
        #expect(store.pausedModuleIDs.count == 2)
    }
}
