import Foundation
import Testing
@testable import Library

@Suite struct MitmProfileConfigTests {
    @Test func reorderingRulesPreservesOptionalMetadata() throws {
        let yaml = """
        mitm:
          rules:
            - url: legacy
            - url: annotated
              author: Test Author
              enabled: true
              description: First version
        """
        var config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.count == 2)
        config.rules.swapAt(0, 1)
        let saved = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(saved.ranges(of: "enabled:").count == 1)
        #expect(saved.contains("enabled: true"))
        #expect(saved.contains("author: Test Author"))
        #expect(saved.contains("description: First version"))
        #expect(try MitmProfileConfigYAML.editableConfig(from: saved).rules.map(\.url) == ["annotated", "legacy"])
    }

    @Test func editingOnlyRuleMetadataSurvivesReopening() throws {
        var yaml = "mitm:\n  rules:\n    - url: legacy\n"
        var config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.count == 1)
        #expect(config.rules[0].isEnabled)
        #expect(config.rules[0].author.isEmpty)
        #expect(config.rules[0].description.isEmpty)

        config.rules[0].author = "编辑者"
        yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.first?.author == "编辑者")
        #expect(!yaml.contains("enabled:"))

        config.rules[0].description = "Line one\nLine two"
        yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.first?.description == "Line one\nLine two")

        config.rules[0].isEnabled = false
        yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(yaml.contains("enabled: false"))
        config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.first?.isEnabled == false)

        config.rules[0].isEnabled = true
        yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(yaml.contains("enabled: true"))
        #expect(try MitmProfileConfigYAML.editableConfig(from: yaml).rules.first?.isEnabled == true)
    }

    @Test func changingPortsPreservesUnrecognizedRulesAndComments() throws {
        let yaml = """
        mode: rule
        mitm:
          ports: [443]
          rules:
            - {url: 'x', action: future-action, metadata: abc} # keep exactly
          custom: {enabled: true}
        """
        var config = MitmProfileConfigYAML.config(from: yaml)
        config.ports.append(8443)
        let updated = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(updated.components(separatedBy: "  rules:").last == yaml.components(separatedBy: "  rules:").last)
    }

    @Test func preservesConcurrentChangesToDifferentFields() throws {
        let original = "mitm:\n  enable: false\n  ports: [443]\n"
        let latest = original.replacingOccurrences(of: "false", with: "true")
        var config = try MitmProfileConfigYAML.editableConfig(from: original)
        config.ports = [8443]
        let updated = try MitmProfileConfigYAML.replacingConfig(in: latest, with: config, originalYAML: original)
        let merged = try MitmProfileConfigYAML.editableConfig(from: updated)
        #expect(merged.ports == [8443])
        #expect(merged.isEnabled)

        let conflicting = original.replacingOccurrences(of: "443", with: "80")
        #expect(throws: (any Error).self) {
            try MitmProfileConfigYAML.replacingConfig(in: conflicting, with: config, originalYAML: original)
        }
    }

    @Test func batchInputsPreserveGroupsAndAcceptPastedWindowsLines() throws {
        let domains = ["GEOSITE:cn,private", "rule-set:one,two", "+.example.com"]
        #expect(MitmProfileConfigYAML.parseDomainsText(domains.joined(separator: "\r\n")) == domains)
        #expect(try MitmProfileConfigYAML.parsePortsText("80, 443\r\n8443 443") == [80, 443, 8443])
    }

    @Test func legacyRulesInitializerAcceptsHeaderComment() {
        let yaml = "rules: # local rules\r\n  - url: example\r\n    action: reject"
        #expect(MitmProfileConfig(rulesYAML: yaml).rules == [MitmRewriteRule(url: "example")])
    }

    @Test func readOnlyRuleFieldsSurviveAValidatedSave() throws {
        let yaml = "mitm:\n  ports: [80]\n  rules: # ordered\n    - url: api\n      action: reject\n      label: private\n"
        var config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        #expect(config.unrepresentedRules == 1)
        #expect(config.rulesReadOnlyReason != nil)
        config.ports = [443]
        let updated = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(updated.hasSuffix("  rules: # ordered\n    - url: api\n      action: reject\n      label: private\n"))
        try LibmihomoBridge.validate(yaml: Data(updated.utf8))
    }

    @Test func parsesExistingMitmBlock() {
        let yaml = """
        mode: rule

        mitm:
          enable: true
          domain:
            - +.example.com
            - 'domain.com'
          ports: [80, 443, 8443]
          encrypted-sni-policy: reject
          rules:
            - url: '^https?://ads\\.example\\.com/.*'
              action: reject

        proxies: []
        """

        let config = MitmProfileConfigYAML.config(from: yaml)

        #expect(config.isEnabled)
        #expect(config.domains == ["+.example.com", "domain.com"])
        #expect(config.ports == [80, 443, 8443])
        #expect(config.encryptedSNIPolicy == .reject)
        #expect(config.rules == [
            MitmRewriteRule(
                url: "^https?://ads\\.example\\.com/.*",
                action: .reject
            ),
        ])
    }

    @Test func replacingExistingMitmBlockPreservesOtherProfileContent() throws {
        let yaml = """
        mode: rule
        log-level: info
        mitm:
          enable: false
          ports:
            - 443
        proxies:
          - { name: DIRECT, type: direct }
        """
        let config = MitmProfileConfig(
            isEnabled: true,
            domains: ["+.example.com"],
            ports: [443, 8443],
            encryptedSNIPolicy: .skip,
            rules: [
                MitmRewriteRule(
                    url: "^https?://example\\.com/.*",
                    action: .reject200
                ),
            ]
        )

        let updated = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)

        #expect(updated.contains("mode: rule"))
        #expect(updated.contains("log-level: info"))
        #expect(updated.contains("proxies:"))
        #expect(try MitmProfileConfigYAML.editableConfig(from: updated) == config)
    }

    @Test func appendsMitmBlockWhenMissing() throws {
        let yaml = """
        mode: rule
        proxies: []
        """
        let config = MitmProfileConfig(isEnabled: false, ports: [443], encryptedSNIPolicy: .skip)

        let updated = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)

        #expect(updated.hasPrefix(yaml + "\n"))
        #expect(try MitmProfileConfigYAML.editableConfig(from: updated) == config)
    }

    @Test func portTextValidationRejectsOutOfRangeValues() {
        do {
            _ = try MitmProfileConfigYAML.parsePortsText("443, 70000")
            Issue.record("Expected invalid port to throw")
        } catch let error as MitmProfileConfigError {
            #expect(error == .invalidPort("70000"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func enabledConfigRequiresAtLeastOnePort() {
        let config = MitmProfileConfig(isEnabled: true, ports: [])

        do {
            _ = try MitmProfileConfigYAML.replacingConfig(in: "mode: rule\n", with: config)
            Issue.record("Expected missing port to throw")
        } catch let error as MitmProfileConfigError {
            #expect(error == .missingEnabledPort)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func rendersRulesFromStructuredValues() throws {
        let config = MitmProfileConfig(
            isEnabled: true,
            ports: [80, 443],
            rules: [
                MitmRewriteRule(
                    url: "^https?://api\\.example\\.com/v1/(.*)",
                    action: .redirect302,
                    new: "https://api.example.com/v2/$1"
                ),
                MitmRewriteRule(
                    url: "^https?://example\\.com/score",
                    action: .responseBody,
                    old: "\"score\":\\d+",
                    new: "\"score\":999"
                ),
            ]
        )

        let updated = try MitmProfileConfigYAML.replacingConfig(in: "mode: rule\n", with: config)

        #expect(try MitmProfileConfigYAML.editableConfig(from: updated).rules == config.rules)
        try LibmihomoBridge.validate(yaml: Data(updated.utf8))
    }

    @Test func rewriteActionWithNewValueRequiresReplacement() {
        let config = MitmProfileConfig(
            rules: [
                MitmRewriteRule(url: "^https?://example\\.com/.*", action: .redirect302),
            ]
        )

        do {
            _ = try MitmProfileConfigYAML.replacingConfig(in: "mode: rule\n", with: config)
            Issue.record("Expected missing replacement to throw")
        } catch let error as MitmProfileConfigError {
            #expect(error == .missingRuleNewValue("302"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test(arguments: [MitmRewriteRule.Action.requestHeader, .responseHeader])
    func headerRemovalCanBeEditedAndReenabled(action: MitmRewriteRule.Action) throws {
        var yaml = """
        mitm:
          rules:
            - url: example.com
              action: \(action.rawValue)
              old: '^X-Remove:.*$'
        """
        var draft = try MitmProfileConfigYAML.editableConfig(from: yaml)
        #expect(draft.rules.count == 1)
        #expect(draft.rules[0].new.isEmpty)
        draft.rules[0].description = "Remove the example header"
        yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: draft)

        for enabled in [false, true] {
            draft = try MitmProfileConfigYAML.editableConfig(from: yaml)
            draft.rules[0].isEnabled = enabled
            yaml = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: draft)
            let reopened = try MitmProfileConfigYAML.editableConfig(from: yaml)
            #expect(reopened.rules == draft.rules)
            #expect(!yaml.contains("new:"))
            try LibmihomoBridge.validate(yaml: Data(yaml.utf8))
        }
    }

    @Test func editAndReopenMultilineJavaScriptRules() throws {
        let yaml = """
        mode: rule
        mitm:
          rules:
            - url: localhost/settings
              action: request-js
              script: |-
                function rewrite(message) {
                  return message
                }
        """
        var config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        #expect(config.rulesReadOnlyReason == nil)
        let request = try #require(config.rules.first)
        #expect(request.action == .requestJS)
        #expect(request.script.contains("\n  return message\n"))
        config.rules[0].script = request.script.replacingOccurrences(of: "  return", with: "  // request\n  return")
        config.rules.append(MitmRewriteRule(url: request.url, action: .responseJS, script: request.script))
        config.rules.append(MitmRewriteRule(
            url: "localhost/upload", action: .requestJSBinary, script: request.script,
            networkHosts: ["api.example.test"]
        ))
        let binaryAction = try #require(MitmRewriteRule.Action(rawValue: "response-js-binary"))
        config.rules.append(MitmRewriteRule(url: "localhost/binary", action: binaryAction, script: request.script))
        let saved = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        #expect(try MitmProfileConfigYAML.editableConfig(from: saved) == config)
        try LibmihomoBridge.validate(yaml: Data(saved.utf8))
    }

    @Test func rejectsInvalidJavaScriptOnSave() {
        let rule = MitmRewriteRule(url: "localhost", action: .requestJS, script: "function rewrite(")
        #expect(throws: (any Error).self) {
            try MitmProfileConfigYAML.replacingConfig(in: "", with: MitmProfileConfig(rules: [rule]))
        }
    }

    @Test func disabledScriptRuleCanBeEditedAndMustValidateOnReenable() throws {
        let yaml = """
        mitm:
          rules:
            - url: example
              action: request-js
              enabled: false
              script: 'function rewrite('
        """
        var config = try MitmProfileConfigYAML.editableConfig(from: yaml)
        try #require(config.rules.count == 1)
        config.rules[0].description = "Work in progress"
        let saved = try MitmProfileConfigYAML.replacingConfig(in: yaml, with: config)
        config = try MitmProfileConfigYAML.editableConfig(from: saved)
        try #require(config.rules.first?.description == "Work in progress")
        #expect(config.rules[0].script == "function rewrite(")
        config.rules[0].isEnabled = true
        #expect(throws: (any Error).self) {
            try MitmProfileConfigYAML.replacingConfig(in: saved, with: config)
        }
    }
}
