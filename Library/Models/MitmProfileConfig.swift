import Foundation

public struct MitmProfileConfig: Equatable, Sendable {
    public enum EncryptedSNIPolicy: String, CaseIterable, Identifiable, Codable, Sendable {
        case skip
        case mitm
        case reject

        public var id: String { rawValue }
    }

    public var isEnabled: Bool
    public var domains: [String]
    public var ports: [UInt16]
    public var encryptedSNIPolicy: EncryptedSNIPolicy
    public internal(set) var rulesReadOnlyReason: String?
    public internal(set) var unrepresentedRules = 0
    public var rules: [MitmRewriteRule]

    public init(
        isEnabled: Bool = false,
        domains: [String] = [],
        ports: [UInt16] = [80, 443],
        encryptedSNIPolicy: EncryptedSNIPolicy = .skip,
        rules: [MitmRewriteRule] = []
    ) {
        self.isEnabled = isEnabled
        self.domains = domains
        self.ports = ports
        self.encryptedSNIPolicy = encryptedSNIPolicy
        self.rules = rules
    }

    public init(
        isEnabled: Bool = false,
        domains: [String] = [],
        ports: [UInt16] = [80, 443],
        encryptedSNIPolicy: EncryptedSNIPolicy = .skip,
        rulesYAML: String
    ) {
        self.init(
            isEnabled: isEnabled,
            domains: domains,
            ports: ports,
            encryptedSNIPolicy: encryptedSNIPolicy,
            rules: MitmProfileConfigYAML.parseRulesYAML(rulesYAML)
        )
    }
}

public struct MitmRewriteRule: Identifiable, Sendable {
    public enum Action: String, CaseIterable, Identifiable, Codable, Sendable {
        case reject
        case reject200 = "reject-200"
        case rejectImg = "reject-img"
        case rejectDict = "reject-dict"
        case rejectArray = "reject-array"
        case redirect302 = "302"
        case redirect307 = "307"
        case requestHeader = "request-header"
        case requestBody = "request-body"
        case requestJS = "request-js"
        case requestJSBinary = "request-js-binary"
        case responseHeader = "response-header"
        case responseBody = "response-body"
        case responseJS = "response-js"
        case responseJSBinary = "response-js-binary"

        public var id: String { rawValue }

        public var usesScript: Bool {
            self == .requestJS || self == .requestJSBinary || self == .responseJS || self == .responseJSBinary
        }

        public var usesPatternReplacement: Bool {
            switch self {
            case .requestHeader, .requestBody, .responseHeader, .responseBody:
                return true
            case .reject, .reject200, .rejectImg, .rejectDict, .rejectArray, .redirect302, .redirect307, .requestJS, .requestJSBinary, .responseJS, .responseJSBinary:
                return false
            }
        }

        public var requiresNewValue: Bool {
            switch self {
            case .redirect302, .redirect307, .requestHeader, .requestBody, .responseHeader, .responseBody:
                return true
            case .reject, .reject200, .rejectImg, .rejectDict, .rejectArray, .requestJS, .requestJSBinary, .responseJS, .responseJSBinary:
                return false
            }
        }
    }

    public let id: UUID
    public var url: String
    public var action: Action
    public var old: String
    public var new: String
    public var script: String
    public var networkHosts: [String]
    public var author: String
    public var description: String
    // Keep the YAML key optional so editing or moving legacy rules preserves its absence.
    private(set) var explicitEnabled: Bool?
    public var isEnabled: Bool {
        get { explicitEnabled ?? true }
        set { explicitEnabled = newValue }
    }

    public init(
        id: UUID = UUID(),
        url: String = "",
        action: Action = .reject,
        old: String = "",
        new: String = "",
        script: String = "",
        networkHosts: [String] = [],
        author: String = "",
        description: String = "",
        isEnabled: Bool? = nil
    ) {
        self.id = id
        self.url = url
        self.action = action
        self.old = old
        self.new = new
        self.script = script
        self.networkHosts = networkHosts
        self.author = author
        self.description = description
        self.explicitEnabled = isEnabled
    }
}

extension MitmRewriteRule: Equatable {
    public static func == (lhs: MitmRewriteRule, rhs: MitmRewriteRule) -> Bool {
        lhs.url == rhs.url
            && lhs.action == rhs.action
            && lhs.old == rhs.old
            && lhs.new == rhs.new
            && lhs.script == rhs.script
            && lhs.networkHosts == rhs.networkHosts
            && lhs.author == rhs.author
            && lhs.description == rhs.description
            && lhs.isEnabled == rhs.isEnabled
    }
}

public enum MitmProfileConfigError: LocalizedError, Equatable {
    case invalidPort(String)
    case missingEnabledPort
    case missingRuleURL
    case missingRuleNewValue(String)
    case missingRuleScript

    public var errorDescription: String? {
        switch self {
        case let .invalidPort(value):
            return String(localized: "MITM port \(value) is not valid.", bundle: .main)
        case .missingEnabledPort:
            return String(localized: "Add at least one MITM port before enabling MITM.", bundle: .main)
        case .missingRuleURL:
            return String(localized: "Every MITM rewrite rule needs a URL pattern.", bundle: .main)
        case let .missingRuleNewValue(action):
            return String(localized: "MITM action \(action) needs a replacement value.", bundle: .main)
        case .missingRuleScript:
            return String(localized: "Enter a JavaScript function named rewrite.", bundle: .main)
        }
    }
}
