import Foundation

public struct ProxyNodeCatalog: Sendable, Decodable {
    public let nodes: [[String: String]]
    public let groups: [String]
}

public struct ImportedProxyNode: Sendable, Decodable {
    public let fields: [String: String]
    // The full converted node retains options outside the form, including transports.
    public let template: String
}

public struct ProxyNodeOption: Sendable, Decodable, Identifiable {
    public enum Kind: String, Sendable, Decodable {
        case string, integer, number, bool, object, array, any
    }

    public let key: String
    public let kind: Kind
    public let children: [ProxyNodeOption]
    public let itemKind: Kind?
    public let required: Bool
    public let choices: [String]
    public var id: String { key }

    public init(key: String, kind: Kind, children: [ProxyNodeOption] = [], itemKind: Kind? = nil,
                choices: [String] = [], required: Bool = false) {
        self.key = key
        self.kind = kind
        self.children = children
        self.itemKind = itemKind
        self.choices = choices
        self.required = required
    }

    private enum CodingKeys: String, CodingKey { case key, kind, children, itemKind, choices, required }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(key: try values.decode(String.self, forKey: .key),
                  kind: try values.decode(Kind.self, forKey: .kind),
                  children: try values.decodeIfPresent([Self].self, forKey: .children) ?? [],
                  itemKind: try values.decodeIfPresent(Kind.self, forKey: .itemKind),
                  choices: try values.decodeIfPresent([String].self, forKey: .choices) ?? [],
                  required: try values.decodeIfPresent(Bool.self, forKey: .required) ?? false)
    }
}

public enum ProxyNodeYAML {
    public static func optionSchema() throws -> [String: [ProxyNodeOption]] {
        try CoreBridge.call("nodes.schema")
    }

    public static func catalog(in yaml: String) throws -> ProxyNodeCatalog {
        try CoreBridge.call("nodes.catalog", ["yaml": yaml])
    }

    public static func parse(link: String) throws -> ImportedProxyNode {
        try CoreBridge.call("nodes.parse", ["link": link])
    }

    public static func applying(
        _ fields: [String: String?], to yaml: String, originalName: String?, template: String?, group: String?
    ) throws -> String {
        // Keep an explicit null for removal distinct from an omitted (unchanged) field.
        let changes = fields.mapValues { value -> Any in
            if let value { return value }
            return NSNull()
        }
        return try CoreBridge.call("nodes.apply", [
            "yaml": yaml, "originalName": originalName ?? "", "template": template ?? "",
            "group": group ?? "", "fields": changes,
        ])
    }
}
