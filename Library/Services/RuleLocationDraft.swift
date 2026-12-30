import Foundation

public struct RuleLocationDraft: Sendable {
    public let profile: Profile
    public let rule: RuleTestResult.Location
    public let yaml: String
    public let policy: String
    public let choices: [String]

    private struct Options: Decodable {
        let policy: String
        let choices: [String]
    }

    init(profile: Profile, rule: RuleTestResult.Location, yaml: String) throws {
        guard !rule.module, rule.line > 0,
              let options: Options = try? CoreBridge.call("rules.location", [
                  "yaml": yaml, "position": rule.position, "line": rule.line,
                  "scope": rule.scope ?? "", "text": rule.text,
              ]) else { throw ProfileError.contentChanged }
        self.profile = profile
        self.rule = rule
        self.yaml = yaml
        policy = options.policy
        choices = options.choices.uniqued()
    }

    func replacingPolicy(with target: String) throws -> String {
        guard !policy.isEmpty, !target.isEmpty, choices.contains(target),
              let patched: String = try? CoreBridge.call("rules.location", [
                  "yaml": yaml, "position": rule.position, "line": rule.line,
                  "scope": rule.scope ?? "", "text": rule.text, "target": target,
              ]) else {
            throw RuleEditError()
        }
        return patched
    }

    public func preview(target: String, test: RuleTestCase) async throws -> (before: RuleTestResult, after: RuleTestResult) {
        let patched = try replacingPolicy(with: target)
        let pair = try await RuleTester.compareInputs([test], before: yaml, after: patched, profileID: profile.id)
        return (pair.before[0], pair.after[0])
    }

    private struct RuleEditError: LocalizedError {
        var errorDescription: String? {
            String(localized: "This rule cannot be changed safely. Edit it in YAML.")
        }
    }
}

extension ProfileStore {
    public func ruleDraft(for profile: Profile, rule: RuleTestResult.Location) async throws -> RuleLocationDraft {
        let yaml = try await readCurrentYAML(of: profile)
        return try await Task.detached(priority: .userInitiated) {
            try RuleLocationDraft(profile: profile, rule: rule, yaml: yaml)
        }.value
    }

    public func saveRulePolicy(_ target: String, in draft: RuleLocationDraft) async throws {
        let patched = try await Task.detached(priority: .userInitiated) {
            try draft.replacingPolicy(with: target)
        }.value
        try await updateContent(of: draft.profile, yaml: patched, expectedYAML: draft.yaml)
    }
}
