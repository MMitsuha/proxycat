import Foundation

public struct ICloudBackupProfile: Codable, Equatable, Sendable {
    public var profile: Profile
    public var yaml: String

    private enum CodingKeys: String, CodingKey {
        case profile
        case yaml
    }

    public init(profile: Profile, yaml: String) {
        self.profile = profile
        self.yaml = yaml
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let profile = try container.decode(Profile.self, forKey: .profile)
        try Self.validateRemoteURL(profile.remoteURL)
        let yaml = try container.decode(String.self, forKey: .yaml)
        self.init(profile: profile, yaml: yaml)
    }

    init(validating profile: Profile, yaml: String) throws {
        try Self.validateRemoteURL(profile.remoteURL)
        let validated = try ProfileStore.validateYAMLSynchronously(yaml)
        self.init(profile: profile, yaml: validated.content)
    }

    /// Rejects non-HTTP(S) schemes (such as `file://` or `data:`) so a
    /// tampered cloud snapshot cannot inject local URLs into `RemoteProfileFetcher`.
    nonisolated static func validateRemoteURL(_ url: URL?) throws {
        guard let url else { return }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            throw ProfileError.invalidURL
        }
    }
}

public struct ICloudBackupContent: Codable, Equatable, Sendable {
    public var runtimeSettings: RuntimeSettings.Snapshot
    public var hostSettings: HostSettings
    public var profiles: [ICloudBackupProfile]

    public init(
        runtimeSettings: RuntimeSettings.Snapshot,
        hostSettings: HostSettings,
        profiles: [ICloudBackupProfile]
    ) {
        self.runtimeSettings = runtimeSettings
        self.hostSettings = hostSettings
        self.profiles = profiles
    }
}

public struct ICloudBackupSnapshot: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public var schemaVersion: Int
    public var id: UUID
    public var createdAt: Date
    public var sourceDeviceID: UUID
    public var appVersion: String?
    public var content: ICloudBackupContent

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        id: UUID = UUID(),
        createdAt: Date = Date(),
        sourceDeviceID: UUID,
        appVersion: String?,
        content: ICloudBackupContent
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.createdAt = createdAt
        self.sourceDeviceID = sourceDeviceID
        self.appVersion = appVersion
        self.content = content
    }

    public static func make(
        profiles: [Profile],
        contentsByID: [UUID: String],
        runtimeSettings: RuntimeSettings.Snapshot,
        hostSettings: HostSettings,
        sourceDeviceID: UUID,
        appVersion: String?,
        createdAt: Date = Date()
    ) throws -> ICloudBackupSnapshot {
        let restoredProfiles = try ProfileStore.validatedRestoreProfiles(profiles, contentsByID: contentsByID)
        let entries = try restoredProfiles.map { profile in
            guard let yaml = contentsByID[profile.id] else {
                throw ProfileRestoreError.missingContent(profile.name)
            }
            return try ICloudBackupProfile(validating: profile, yaml: yaml)
        }
        return ICloudBackupSnapshot(
            createdAt: createdAt,
            sourceDeviceID: sourceDeviceID,
            appVersion: appVersion,
            content: ICloudBackupContent(
                runtimeSettings: runtimeSettings,
                hostSettings: hostSettings,
                profiles: entries
            )
        )
    }

    public static func checksum(for content: ICloudBackupContent) throws -> String {
        // Devices may check a subscription at different times. Its URL,
        // update policy and actual YAML still participate in conflict detection.
        var normalized = content
        for index in normalized.profiles.indices where normalized.profiles[index].profile.remoteURL != nil {
            normalized.profiles[index].profile.lastUpdated = nil
            normalized.profiles[index].profile.subscriptionUsage = nil
        }
        return try canonicalEncoder.encode(normalized).sha256Hex
    }

    nonisolated static var canonicalEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    nonisolated static var fileEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    nonisolated static var decoder: JSONDecoder {
        JSONDecoder()
    }
}

public struct ICloudBackupSummary: Codable, Equatable, Sendable {
    public var id: UUID
    public var createdAt: Date
    public var sourceDeviceID: UUID
    public var profileCount: Int
    public var appVersion: String?

    public init(snapshot: ICloudBackupSnapshot) {
        self.id = snapshot.id
        self.createdAt = snapshot.createdAt
        self.sourceDeviceID = snapshot.sourceDeviceID
        self.profileCount = snapshot.content.profiles.count
        self.appVersion = snapshot.appVersion
    }
}

public enum ICloudBackupPhase: Equatable, Sendable {
    case disabled
    case unavailable
    case ready
    case syncing
    case conflict
    case error(String)
}

public enum ICloudBackupError: LocalizedError, Equatable {
    case unavailable
    case missingBackup
    case unsupportedVersion(Int)
    case conflict
    case unreadableProfileCatalog

    public var errorDescription: String? {
        switch self {
        case .unavailable:
            return String(localized: "iCloud Drive is unavailable. Sign in to iCloud and enable iCloud Drive for ProxyCat.", bundle: .main)
        case .missingBackup:
            return String(localized: "No iCloud backup was found.", bundle: .main)
        case let .unsupportedVersion(version):
            return String(localized: "This iCloud backup uses unsupported schema version \(version).", bundle: .main)
        case .conflict:
            return String(localized: "Local data differs from the iCloud backup. Choose Back Up Now or Restore from iCloud.", bundle: .main)
        case .unreadableProfileCatalog:
            return String(localized: "The local profile catalog could not be read.", bundle: .main)
        }
    }
}
