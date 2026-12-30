import Foundation
import Testing
@testable import Library

@MainActor
struct ModuleImpactTests {
    private let store = ModuleStore(file: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))

    @Test func nativePreviewExpandsArgumentsAndSeparatesPermissions() throws {
        var draft = SurgeModule()
        draft.source = """
        #!name=Preview
        #!desc=Local fixture
        #!arguments=site:old.example.test
        #!arguments=target:REJECT
        [MITM]
        hostname = %APPEND% {{{site}}}:8443
        [Header Rewrite]
        http-response ^https://example header-del X-Test
        [Rule]
        DOMAIN,{{{site}}},{{{target}}}
        """
        draft.values = ["site": "new.example.test"]
        let info = try store.preview(draft)
        #expect(info.name == "Preview")
        #expect(info.description == "Local fixture")
        #expect(info.arguments == ["site": "old.example.test", "target": "REJECT"])
        #expect(info.needsHTTPS)
        #expect(info.hosts == ["new.example.test:8443"])
        #expect(info.headers == ["http-response ^https://example header-del X-Test"])
        #expect(info.rules == ["DOMAIN,new.example.test,REJECT"])
        #expect(!draft.enabled && !draft.allowHTTPS && !draft.allowPolicy)
        draft.enabled = true
        #expect(throws: Error.self) { try store.review([draft], profileID: nil) }
        draft.allowPolicy = true
        #expect(throws: Error.self) { try store.review([draft], profileID: nil) }
        draft.values["undeclared"] = "test"
        #expect(throws: Error.self) { try store.preview(draft) }
    }

    @Test(arguments: [
        "mitm: {enable: true}", "[Rule]", "[MITM]\nhostname = %APPEND%",
        "[Rule]\nDOMAIN,ok.test,DIRECT\n[URL Rewrite]\n^https://example.test/ - reject",
        "[MITM]\nhostname = api.example.test\nskip-server-cert-verify = true",
        "[Script]\ntask = type=cron, script-path=local.js",
        "#!system=linux\n[Rule]\nDOMAIN,example.test,DIRECT",
        "[Header Rewrite]\nhttp-request . header-add Host test",
        "[Header Rewrite]\nhttp-request [ header-del X-Test"
    ])
    func rejectsPartialOrInapplicableSources(_ source: String) async {
        var draft = SurgeModule()
        draft.source = source
        #expect(throws: Error.self) { try store.preview(draft) }
        await #expect(throws: Error.self) { try await store.save(draft) }
        #expect(store.modules.isEmpty)
    }

    @Test func rulesFollowEffectiveScopeAndTargetValidation() throws {
        let profileID = UUID()
        func rule(_ domain: String, _ target: String, _ id: UUID?) -> SurgeModule {
            var draft = SurgeModule(profileID: id)
            draft.source = "[Rule]\nDOMAIN,\(domain),\(target)"
            draft.enabled = true
            draft.allowPolicy = true
            return draft
        }
        let global = rule("global.test", "DIRECT", nil)
        let scoped = rule("scope.test", "Group", profileID)
        var disabled = rule("disabled.test", "Missing", profileID)
        disabled.enabled = false
        let catalog = [scoped, rule("other.test", "Missing", UUID()), disabled, global]
        let yaml = "rules: ['MATCH,DIRECT']"
        let globals = try store.review(catalog, profileID: nil, yaml: yaml)
        #expect(!globals.needsHTTPS)
        #expect(globals.rules == ["DOMAIN,global.test,DIRECT"])
        #expect(throws: Error.self) { try store.review(catalog, profileID: profileID, yaml: yaml) }
        let valid = yaml + "\nproxy-groups: [{name: Group, type: select, proxies: [DIRECT]}]"
        let result = try store.review(catalog, profileID: profileID, yaml: valid)
        #expect(result.rules == ["DOMAIN,global.test,DIRECT", "DOMAIN,scope.test,Group"])
    }

    @Test func insertReplacementAndRemovalCanBroadenOtherModules() throws {
        let id = UUID()
        func hosts(_ assignment: String, profileID: UUID? = nil) -> SurgeModule {
            var module = SurgeModule(profileID: profileID)
            module.source = "[MITM]\nhostname = " + assignment
            module.enabled = true
            module.allowHTTPS = true
            module.caFingerprint = String(repeating: "a", count: 64)
            return module
        }
        let exclusion = hosts("-private.example.test")
        let wildcard = hosts("%APPEND% *.example.test", profileID: id)
        let insert = hosts("%INSERT% private.example.test", profileID: id)
        let replace = hosts("*.test", profileID: id)
        let catalog = [wildcard, exclusion]
        #expect(try store.review(catalog, profileID: nil).hosts == ["-private.example.test"])
        #expect(try store.review(catalog, profileID: id).hosts == ["-private.example.test", "*.example.test"])
        let inserted = try store.review(catalog + [insert], profileID: id)
        #expect(inserted.hosts == ["private.example.test", "-private.example.test", "*.example.test"])
        #expect(try store.review(catalog + [insert, replace], profileID: id).hosts == ["*.test"])
        #expect(try store.review([wildcard], profileID: id).hosts == ["*.example.test"])
    }
}
