import Foundation

public struct Profile: Identifiable, Equatable, Hashable, Codable, Sendable {
    public var id: UUID
    public var name: String
    public var fileName: String
    public var remoteURL: URL?
    public var lastUpdated: Date?
    // Both keys are absent from legacy profiles. Keep user entries separate
    // from the provider snapshot so a refresh never destroys local edits.
    public internal(set) var subscriptionUsage: SubscriptionUsage?
    public internal(set) var subscriptionDefaults: SubscriptionValues?

    public var subscription: SubscriptionValues {
        let manual = subscriptionDefaults ?? .init()
        guard let usage = subscriptionUsage else { return manual }
        // Keep older reports visible if a provider stops sending headers,
        // while allowing the user to supply current values in the meantime.
        func resolve<T>(_ reported: T?, _ fallback: T?) -> T? {
            usage.isStale ? (fallback ?? reported) : (reported ?? fallback)
        }
        return SubscriptionValues(
            usedBytes: resolve(usage.usedBytes, manual.usedBytes),
            quotaBytes: resolve(usage.quotaBytes, manual.quotaBytes),
            expiresAt: resolve(usage.expiresAt, manual.expiresAt),
            resetsAt: resolve(usage.resetsAt, manual.resetsAt)
        )
    }

    // Omit the default from the index and backups so old profiles decode
    // as eligible without changing their backup checksum.
    private var automaticUpdatesOverride: Bool?

    public var automaticallyUpdates: Bool {
        get { automaticUpdatesOverride ?? true }
        set { automaticUpdatesOverride = newValue ? nil : false }
    }

    public init(
        id: UUID = .init(), name: String, fileName: String, remoteURL: URL? = nil,
        lastUpdated: Date? = nil, automaticallyUpdates: Bool = true
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.remoteURL = remoteURL
        self.lastUpdated = lastUpdated
        automaticUpdatesOverride = automaticallyUpdates ? nil : false
    }
}

public struct ValidatedProfileYAML: Equatable, Sendable {
    public let content: String

    /// Internal so only the validation pipeline inside Library can mint
    /// the token; callers in the app layer must go through
    /// `ProfileStore.validateYAML` / `importYAML`.
    init(content: String) {
        self.content = content
    }
}

public enum ProfileError: LocalizedError, Equatable {
    case notRemote
    case invalidURL
    case httpStatus(Int)
    case emptyResponse
    case contentChanged
    case tunnelRequiresProfile
    case profileDeleted

    public var errorDescription: String? {
        switch self {
        case .notRemote: return String(localized: "Profile has no remote URL", bundle: .main)
        case .invalidURL: return String(localized: "URL is not valid", bundle: .main)
        case let .httpStatus(code): return String(localized: "Server returned HTTP \(code)", bundle: .main)
        case .emptyResponse: return String(localized: "Server returned an empty body", bundle: .main)
        case .contentChanged: return String(localized: "The profile has changed. Keep a copy of your edits and reopen the profile.", bundle: .main)
        case .tunnelRequiresProfile: return String(localized: "Disconnect the VPN before removing the last profile.", bundle: .main)
        case .profileDeleted: return String(localized: "The profile was deleted while it was being saved.", bundle: .main)
        }
    }
}

/// A YAML document rejected by meow-rs's parser. Kept as a distinct type
/// so callers (notably the LAN web editor) can report bad input as a
/// client error instead of blaming a storage failure.
public struct ProfileValidationError: LocalizedError, Sendable {
    public let message: String

    public init(message: String) {
        self.message = message
    }

    public var errorDescription: String? { message }
}

public enum ProfileRestoreError: LocalizedError, Equatable {
    case duplicateProfileID(UUID)
    case duplicateFileName(String)
    case invalidFileName(String)
    case missingContent(String)

    public var errorDescription: String? {
        switch self {
        case let .duplicateProfileID(id):
            return String(localized: "Backup contains duplicate profile id \(id.uuidString).", bundle: .main)
        case let .duplicateFileName(fileName):
            return String(localized: "Backup contains duplicate profile file \(fileName).", bundle: .main)
        case let .invalidFileName(fileName):
            return String(localized: "Backup contains invalid profile file \(fileName).", bundle: .main)
        case let .missingContent(name):
            return String(localized: "Backup is missing YAML for \(name).", bundle: .main)
        }
    }
}
