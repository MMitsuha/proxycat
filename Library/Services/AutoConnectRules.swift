import Foundation
@preconcurrency import NetworkExtension

enum AutoConnectRules {
    static func matches(_ config: AutoConnectConfig, on manager: NETunnelProviderManager) -> Bool {
        if !config.enabled {
            return !manager.isOnDemandEnabled
        }
        guard manager.isEnabled, manager.isOnDemandEnabled else { return false }
        let current = manager.onDemandRules ?? []
        let expected = build(from: config)
        guard current.count == expected.count else { return false }
        return zip(current, expected).allSatisfy { lhs, rhs in
            lhs.action == rhs.action
                && lhs.interfaceTypeMatch == rhs.interfaceTypeMatch
                && (lhs.ssidMatch ?? []) == (rhs.ssidMatch ?? [])
        }
    }

    static func configure(_ config: AutoConnectConfig, on manager: NETunnelProviderManager) {
        manager.isOnDemandEnabled = config.enabled
        manager.onDemandRules = build(from: config)
    }

    static func build(from config: AutoConnectConfig) -> [NEOnDemandRule] {
        var rules: [NEOnDemandRule] = []

        // SSID-specific rules first; first-match wins, so they always
        // override the cellular and fallback rules below.
        for entry in config.ssidRules where !entry.ssid.isEmpty {
            let rule = makeRule(for: entry.action)
            rule.interfaceTypeMatch = .wiFi
            rule.ssidMatch = [entry.ssid]
            rules.append(rule)
        }

        #if os(iOS)
        let cellular = makeRule(for: config.cellular)
        cellular.interfaceTypeMatch = .cellular
        rules.append(cellular)
        #endif

        // Final fallback — `.any` matches anything not yet matched,
        // including Wi-Fi networks the user has not named.
        let fallback = makeRule(for: config.fallback)
        fallback.interfaceTypeMatch = .any
        rules.append(fallback)

        return rules
    }

    private static func makeRule(for action: AutoConnectAction) -> NEOnDemandRule {
        switch action {
        case .connect: return NEOnDemandRuleConnect()
        case .disconnect: return NEOnDemandRuleDisconnect()
        case .ignore: return NEOnDemandRuleIgnore()
        }
    }
}
