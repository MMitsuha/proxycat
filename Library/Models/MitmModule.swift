import Foundation

/// The flat JSON representation is also the input to the tunnel's module compiler.
public struct MitmModule: Identifiable, Codable, Equatable, Sendable {
    public static let maximumSourceBytes = 2 * 1024 * 1024
    public let id: UUID
    public var name = ""
    public var enabled = false
    public var source = ""
    public var url = "" {
        didSet {
            if url != oldValue { updatedAt = nil }
        }
    }
    public var values: [String: String] = [:]
    public var networkHosts: [String] = []
    public var autoQUIC = true
    public var allowPolicy = false
    public var allowControl = false
    public var automaticallyUpdates = false
    public internal(set) var scripts: [String: String] = [:]
    // Only used in the atomic catalog snapshot, never in an editor draft.
    struct ScriptReference: Codable, Equatable, Sendable {
        let index: Int
        let url: String
    }
    var scriptRefs: [String: ScriptReference]?
    public internal(set) var files: [String: Data] = [:]
    public internal(set) var updatedAt: Date?
    public internal(set) var format = ""
    public internal(set) var description = ""
    public internal(set) var parameters: [ModuleParameter] = []
    public internal(set) var warnings: [String] = []
    public internal(set) var scriptURLs: [String] = []
    public internal(set) var fileURLs: [String] = []
    public internal(set) var panels: [ModulePanel] = []

    /// Nil only on a new unsaved draft. A delayed refresh must not replace a newer edit.
    var revision: UUID?
    var scopeKey: String?

    public init() {
        id = UUID()
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(UUID.self, forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        enabled = try fields.decode(Bool.self, forKey: .enabled)
        source = try fields.decode(String.self, forKey: .source)
        url = try fields.decode(String.self, forKey: .url)
        values = try fields.decode([String: String].self, forKey: .values)
        networkHosts = try fields.decode([String].self, forKey: .networkHosts)
        autoQUIC = try fields.decode(Bool.self, forKey: .autoQUIC)
        scripts = try fields.decode([String: String].self, forKey: .scripts)
        scriptRefs = try fields.decodeIfPresent([String: ScriptReference].self, forKey: .scriptRefs)
        updatedAt = try fields.decodeIfPresent(Date.self, forKey: .updatedAt)
        format = try fields.decode(String.self, forKey: .format)
        description = try fields.decode(String.self, forKey: .description)
        parameters = try fields.decode([ModuleParameter].self, forKey: .parameters)
        warnings = try fields.decode([String].self, forKey: .warnings)
        scriptURLs = try fields.decode([String].self, forKey: .scriptURLs)
        revision = try fields.decodeIfPresent(UUID.self, forKey: .revision)
        scopeKey = try fields.decodeIfPresent(String.self, forKey: .scopeKey)
        // Old snapshots must not gain permissions or start contacting their source.
        allowPolicy = try fields.decodeIfPresent(Bool.self, forKey: .allowPolicy) ?? false
        allowControl = try fields.decodeIfPresent(Bool.self, forKey: .allowControl) ?? false
        automaticallyUpdates = try fields.decodeIfPresent(Bool.self, forKey: .automaticallyUpdates) ?? false
        files = try fields.decodeIfPresent([String: Data].self, forKey: .files) ?? [:]
        fileURLs = try fields.decodeIfPresent([String].self, forKey: .fileURLs) ?? []
        panels = try fields.decodeIfPresent([ModulePanel].self, forKey: .panels) ?? []
    }

    public static func readSource(from url: URL) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: maximumSourceBytes + 1) ?? Data()
        guard data.count <= maximumSourceBytes else { throw ModuleStoreError.tooLarge }
        guard !data.isEmpty else { throw ModuleStoreError.invalid }
        guard let source = String(data: data, encoding: .utf8) else { throw ModuleStoreError.notText }
        return source
    }
}

public struct ModulePanel: Identifiable, Codable, Equatable, Sendable {
    public var id: String { name }
    public let name, title, content, icon, iconColor, job: String
    public let interval: Int
}

public struct ModuleParameter: Identifiable, Codable, Equatable, Sendable {
    public var id: String { key }
    public let key: String
    public let title: String
    public let defaultValue: String
    public let kind: String
    public let choices: [String]

    private enum CodingKeys: String, CodingKey {
        case key, title, kind, choices
        case defaultValue = "default"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        key = try fields.decode(String.self, forKey: .key)
        title = try fields.decodeIfPresent(String.self, forKey: .title) ?? key
        defaultValue = try fields.decodeIfPresent(String.self, forKey: .defaultValue) ?? ""
        kind = try fields.decodeIfPresent(String.self, forKey: .kind) ?? "text"
        choices = try fields.decodeIfPresent([String].self, forKey: .choices) ?? []
    }
}

enum ModuleStoreError: LocalizedError, Equatable {
    case invalidURL, tooLarge, notText, missingScripts, missingFiles, changed, unreadable, invalid, review, routeLimit

    var errorDescription: String? {
        switch self {
        case .invalidURL: String(localized: "Enter an HTTPS URL without credentials.", bundle: .main)
        case .tooLarge: String(localized: "The module or its resources exceed the size limit.", bundle: .main)
        case .routeLimit: String(localized: "Enabled modules can contain up to 4096 routing rules and 512 host overrides in total.", bundle: .main)
        case .notText: String(localized: "The module source must be UTF-8 text.", bundle: .main)
        case .missingScripts: String(localized: "Download the referenced scripts before enabling this module.", bundle: .main)
        case .missingFiles: String(localized: "Download the referenced files before enabling this module.", bundle: .main)
        case .review: String(localized: "Module update requires manual review.", bundle: .main)
        case .changed: String(localized: "The module list has changed. Reopen the module and try again.", bundle: .main)
        case .unreadable: String(localized: "The module list is unreadable.", bundle: .main)
        case .invalid: String(localized: "Invalid module.", bundle: .main)
        }
    }
}
