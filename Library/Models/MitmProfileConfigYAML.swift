import Foundation

public enum MitmProfileConfigYAML {
    // The same YAML decoder used on the Go side identifies the source fields
    // that can be edited. Swift only sends the differences from the loaded draft.
    private struct Fields: Codable {
        var present: Bool?
        var unrepresentedRules: Int?
        var rulesReadOnlyReason: String?
        var enable: Bool?
        var domain: [String]?
        var ports: [UInt16]?
        var policy: MitmProfileConfig.EncryptedSNIPolicy?
        var rules: [RuleFields]?

        enum CodingKeys: String, CodingKey {
            case present, unrepresentedRules, rulesReadOnlyReason, enable, domain, ports, rules
            case policy = "encrypted-sni-policy"
        }

        var config: MitmProfileConfig {
            var value = MitmProfileConfig(
                isEnabled: enable ?? false, domains: domain ?? [], ports: ports ?? [],
                encryptedSNIPolicy: policy ?? .skip, rules: rules?.map(\.rule) ?? []
            )
            value.rulesReadOnlyReason = rulesReadOnlyReason
            value.unrepresentedRules = unrepresentedRules ?? 0
            return value
        }
    }

    private struct RuleFields: Codable {
        var url: String
        var action: MitmRewriteRule.Action
        var old: String?
        var new: String?
        var script: String?
        var networkHosts: [String]?
        var author: String?
        var description: String?
        var enabled: Bool?

        enum CodingKeys: String, CodingKey {
            case url, action, old, new, script, author, description, enabled
            case networkHosts = "network-hosts"
        }

        init(_ rule: MitmRewriteRule) {
            url = rule.url
            action = rule.action
            if action.usesPatternReplacement && !rule.old.isEmpty { old = rule.old }
            if action.usesNewValue && !rule.new.isEmpty { new = rule.new }
            if action.usesScript {
                script = rule.script
                if !rule.networkHosts.isEmpty { networkHosts = rule.networkHosts }
            }
            if !rule.author.isEmpty { author = rule.author }
            if !rule.description.isEmpty { description = rule.description }
            enabled = rule.explicitEnabled
        }

        var rule: MitmRewriteRule {
            MitmRewriteRule(
                url: url, action: action, old: old ?? "", new: new ?? "", script: script ?? "",
                networkHosts: networkHosts ?? [], author: author ?? "", description: description ?? "", isEnabled: enabled
            )
        }
    }

    private static func read(_ source: String) throws -> Fields {
        try JSONDecoder().decode(Fields.self, from: LibmihomoBridge.readMitmEditorConfig(source))
    }

    public static func editableConfig(from profileYAML: String) throws -> MitmProfileConfig {
        try read(profileYAML).config
    }

    public static func config(from profileYAML: String) -> MitmProfileConfig {
        (try? editableConfig(from: profileYAML)) ?? MitmProfileConfig()
    }

    public static func replacingConfig(
        in profileYAML: String, with config: MitmProfileConfig, originalYAML: String? = nil
    ) throws -> String {
        let source = originalYAML ?? profileYAML
        let fields = try read(source)
        let original = fields.config
        let inserting = fields.present != true
        var changes = Fields()
        if inserting || original.isEnabled != config.isEnabled { changes.enable = config.isEnabled }
        if inserting || original.ports != config.ports { changes.ports = config.ports }
        if inserting || original.domains != config.domains { changes.domain = config.domains }
        if inserting || original.encryptedSNIPolicy != config.encryptedSNIPolicy { changes.policy = config.encryptedSNIPolicy }
        if inserting || original.rules != config.rules {
            for rule in config.rules where !original.rules.contains(rule) {
                if rule.url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw MitmProfileConfigError.missingRuleURL
                }
                guard rule.isEnabled else { continue }
                if rule.action.requiresNewValue && rule.new.isEmpty {
                    throw MitmProfileConfigError.missingRuleNewValue(rule.action.rawValue)
                }
                if rule.action.usesScript {
                    try LibmihomoBridge.validateMitmRuleScript(rule.script)
                }
            }
            changes.rules = config.rules.map(RuleFields.init)
        }
        let patched = try LibmihomoBridge.patchMitmEditorConfig(
            original: source, latest: profileYAML, changes: JSONEncoder().encode(changes)
        )
        if changes.enable != nil || changes.ports != nil {
            let merged = try editableConfig(from: patched)
            if merged.isEnabled && merged.ports.isEmpty { throw MitmProfileConfigError.missingEnabledPort }
        }
        return patched
    }

    public static func parsePortsText(_ text: String) throws -> [UInt16] {
        let parts = text
            .split { character in
                character == "," || character.isWhitespace
            }
            .map(String.init)

        var ports: [UInt16] = []
        var seen = Set<UInt16>()
        for part in parts {
            guard let intValue = Int(part), (1...65_535).contains(intValue) else {
                throw MitmProfileConfigError.invalidPort(part)
            }
            let port = UInt16(intValue)
            if seen.insert(port).inserted {
                ports.append(port)
            }
        }
        return ports
    }

    public static func formatPorts(_ ports: [UInt16]) -> String {
        ports.map(String.init).joined(separator: ", ")
    }

    public static func parseDomainsText(_ text: String) -> [String] {
        text
            .components(separatedBy: .newlines)
            .flatMap { line -> [String] in
                let expression = line.trimmingCharacters(in: .whitespaces)
                let lower = expression.lowercased()
                if lower.hasPrefix("geosite:") || lower.hasPrefix("rule-set:") {
                    return [expression]
                }
                return expression.components(separatedBy: ",")
            }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    public static func formatDomains(_ domains: [String]) -> String {
        domains.joined(separator: "\n")
    }

    public static func normalizedRulesYAML(_ text: String) -> String {
        var lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: .newlines)
        while lines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeFirst() }
        while lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { lines.removeLast() }
        if let header = lines.first?.trimmingCharacters(in: .whitespaces),
           header.hasPrefix("rules:"),
           header.dropFirst("rules:".count).trimmingCharacters(in: .whitespaces).first.map({ $0 == "#" }) ?? true {
            return lines.dropFirst().map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }.joined(separator: "\n")
        }
        return lines.joined(separator: "\n")
    }

    public static func parseRulesYAML(_ text: String) -> [MitmRewriteRule] {
        let list = normalizedRulesYAML(text)
        let body = list.components(separatedBy: "\n").map { "    " + $0 }.joined(separator: "\n")
        return config(from: "mitm:\n  rules:\n" + body).rules
    }
}
