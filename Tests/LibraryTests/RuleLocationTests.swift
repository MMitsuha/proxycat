import Foundation
import Testing
@testable import Library

struct RuleLocationTests {
    @Test func nativeRangesExcludeLineBreaks() throws {
        let yaml = "# 🐈\r\nrules:\r\n  - MATCH,代理\n"
        let range = try #require(YAMLLine.range(3, in: yaml))
        #expect((yaml as NSString).substring(with: range) == "  - MATCH,代理")
        #expect(YAMLLine.range(0, in: yaml) == nil)
        #expect(YAMLLine.range(4, in: yaml) == nil)
    }

    @Test func patchOnlyTheTestedRule() throws {
        let profile = Profile(name: "Test", fileName: "test.yaml")
        let yaml = "# 🐈\r\nrules:\r\n  - MATCH,DIRECT # DIRECT\r\n"
        let result = try RuleTester.evaluate([.init(destination: "example.org")], yaml: yaml)
        let rule = try #require(result.first?.match)
        #expect(rule.line == 3)
        let draft = try RuleLocationDraft(profile: profile, rule: rule, yaml: yaml)
        #expect(draft.policy == "DIRECT")
        #expect(try draft.replacingPolicy(with: "REJECT") == "# 🐈\r\nrules:\r\n  - MATCH,REJECT # DIRECT\r\n")
        #expect(throws: (any Error).self) {
            try RuleLocationDraft(profile: profile, rule: rule, yaml: "\n" + yaml)
        }
        #expect(throws: (any Error).self) {
            try draft.replacingPolicy(with: "REJECT,extra")
        }
    }
}

extension RuleLocationTests {
    @MainActor @Test func changePreviewAndSaveCheckTheOriginalYAML() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime").path))
        let source = "rules:\n  - MATCH,DIRECT # preserve this\n"
        let profile = try await store.importYAML(source, name: "Rule test")
        let test = RuleTestCase(destination: "example.org")
        let result = try RuleTester.evaluate([test], yaml: source)
        let rule = try #require(result.first?.match)
        let draft = try await store.ruleDraft(for: profile, rule: rule)
        let preview = try await draft.preview(target: "REJECT", test: test)
        #expect(preview.before.policy == "DIRECT")
        #expect(preview.after.policy == "REJECT")
        #expect(try await store.readCurrentYAML(of: profile) == source)
        try await store.saveRulePolicy("REJECT", in: draft)
        let after = try #require(store.profiles.first)
        #expect(try await store.readCurrentYAML(of: after) == "rules:\n  - MATCH,REJECT # preserve this\n")
        await #expect(throws: (any Error).self) {
            try await store.saveRulePolicy("DIRECT", in: draft)
        }
        #expect(try await store.readCurrentYAML(of: after) == "rules:\n  - MATCH,REJECT # preserve this\n")
    }
}
