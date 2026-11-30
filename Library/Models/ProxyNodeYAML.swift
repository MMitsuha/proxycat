import Foundation
import Libmihomo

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
        var error: NSError?
        let data = LibmihomoProxyEditorSchema(&error)
        if let error { throw error }
        return try JSONDecoder().decode([String: [ProxyNodeOption]].self, from: data ?? Data())
    }

    public static func catalog(in yaml: String) throws -> ProxyNodeCatalog {
        var error: NSError?
        let data = LibmihomoReadProxyNodes(yaml, &error)
        if let error { throw error }
        return try JSONDecoder().decode(ProxyNodeCatalog.self, from: data ?? Data())
    }

    public static func parse(link: String) throws -> ImportedProxyNode {
        var error: NSError?
        let data = LibmihomoImportProxyLink(link, &error)
        if let error { throw error }
        return try JSONDecoder().decode(ImportedProxyNode.self, from: data ?? Data())
    }

    public static func applying(
        _ fields: [String: String?], to yaml: String, originalName: String?, template: String?, group: String?
    ) throws -> String {
        let changes = try JSONEncoder().encode(fields)
        var error: NSError?
        let result = LibmihomoPatchProxyNode(yaml, originalName ?? "", template ?? "", group ?? "", changes, &error)
        if let error { throw error }
        return result
    }
}
