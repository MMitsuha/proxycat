import Foundation

/// Only original Surge text, user choices and management metadata cross the
/// app-group boundary. The native parser owns all derived policy.
public struct SurgeModule: Identifiable, Codable, Equatable, Sendable {
    public static let maximumSourceBytes = 2 * 1024 * 1024
    public let id: UUID
    public var revision: UUID
    public var profileID: UUID? {
        didSet { if profileID != oldValue { clearGrants() } }
    }
    public var name = ""
    public var enabled = false
    public var source = "" {
        didSet { if !source.utf8.elementsEqual(oldValue.utf8) { clearGrants() } }
    }
    public var url = "" {
        didSet {
            if !url.utf8.elementsEqual(oldValue.utf8) {
                updatedAt = nil
                clearGrants()
            }
        }
    }
    public var values: [String: String] = [:] {
        didSet { if !Self.sameValues(values, oldValue) { clearGrants() } }
    }
    public var allowPolicy = false
    public var allowHTTPS = false
    public var caFingerprint = ""
    public var automaticallyUpdates = false
    public var updatedAt: Date?

    public init(profileID: UUID? = nil) {
        id = UUID()
        // Only a never-published draft may insert a new row. Every successful
        // write replaces its revision, including before a later deletion.
        revision = id
        self.profileID = profileID
    }

    public mutating func clearGrants() {
        allowPolicy = false
        allowHTTPS = false
        caFingerprint = ""
    }

    /// Swift string equality normalizes Unicode. Meow approves the original bytes.
    private static func sameValues(_ lhs: [String: String], _ rhs: [String: String]) -> Bool {
        lhs.count == rhs.count && lhs.allSatisfy { key, value in
            guard let index = rhs.index(forKey: key) else { return false }
            return rhs[index].key.utf8.elementsEqual(key.utf8)
                && rhs[index].value.utf8.elementsEqual(value.utf8)
        }
    }

    func sameExecution(as other: SurgeModule) -> Bool {
        id == other.id && profileID == other.profileID && enabled == other.enabled &&
            source.utf8.elementsEqual(other.source.utf8) && Self.sameValues(values, other.values) &&
            allowPolicy == other.allowPolicy && allowHTTPS == other.allowHTTPS && caFingerprint == other.caFingerprint
    }

    public static func readSource(from url: URL) throws -> String {
        guard url.isFileURL else { throw ModuleStoreError.invalidURL }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try sourceText(read(url, limit: maximumSourceBytes))
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else { throw ModuleStoreError.tooLarge }
        return data
    }

    static func sourceText(_ data: Data) throws -> String {
        guard data.count <= maximumSourceBytes else { throw ModuleStoreError.tooLarge }
        guard !data.isEmpty else { throw ProfileError.emptyResponse }
        guard let source = String(data: data, encoding: .utf8) else { throw ModuleStoreError.notText }
        return source
    }
}

public struct SurgeReview: Decodable, Sendable {
    public let name, description: String
    public let arguments: [String: String]
    public let hosts, headers, rules: [String]
    public let needsHTTPS: Bool
}

enum ModuleStoreError: LocalizedError, Equatable {
    case invalidURL, tooLarge, notText, changed, unreadable, certificate

    var errorDescription: String? {
        switch self {
        case .invalidURL: String(localized: "Enter an HTTPS URL without credentials.", bundle: .main)
        case .tooLarge: CocoaError(.fileReadTooLarge).localizedDescription
        case .notText: CocoaError(.fileReadInapplicableStringEncoding).localizedDescription
        case .changed: CocoaError(.fileWriteFileExists).localizedDescription
        case .unreadable: String(localized: "Could not read the profile or module rules.", bundle: .main)
        case .certificate: String(localized: "Install and trust the local MITM certificate first.", bundle: .main)
        }
    }
}
