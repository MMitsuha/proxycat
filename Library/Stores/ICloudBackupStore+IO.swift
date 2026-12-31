import Foundation
import os

extension ICloudBackupStore {
    nonisolated static var appVersion: String? {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
    }

    nonisolated static func validatedContents(of snapshot: ICloudBackupSnapshot) throws -> [UUID: String] {
        guard snapshot.schemaVersion == ICloudBackupSnapshot.currentSchemaVersion else {
            throw ICloudBackupError.unsupportedVersion(snapshot.schemaVersion)
        }
        let profiles = snapshot.content.profiles.map(\.profile)
        try ProfileStore.validateProfileIdentities(profiles)
        for profile in profiles {
            try ICloudBackupProfile.validateRemoteURL(profile.remoteURL)
        }
        return Dictionary(uniqueKeysWithValues: snapshot.content.profiles.map { ($0.profile.id, $0.yaml) })
    }

    nonisolated static func profileEntries(from profiles: [Profile], in directory: URL) async throws -> [ICloudBackupProfile] {
        try await Task.detached(priority: .userInitiated) {
            // Never follow a linked catalog or profile into private storage.
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw ICloudBackupError.unreadableProfileCatalog
            }
            return try profiles.map { profile in
                let url = directory.appendingPathComponent(profile.fileName)
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ICloudBackupError.unreadableProfileCatalog
                }
                let yaml = try String(contentsOf: url, encoding: .utf8)
                return try ICloudBackupProfile(validating: profile, yaml: yaml)
            }
        }.value
    }

    nonisolated static func backupFileURL() async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            guard fm.ubiquityIdentityToken != nil else {
                throw ICloudBackupError.unavailable
            }
            guard let container = fm.url(forUbiquityContainerIdentifier: AppConfiguration.iCloudContainerID) else {
                throw ICloudBackupError.unavailable
            }
            let directory = container
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("ProxyCat", isDirectory: true)
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory.appendingPathComponent(AppConfiguration.iCloudBackupFileName)
        }.value
    }

    nonisolated static func readSnapshotIfExists(at url: URL) async throws -> ICloudBackupSnapshot? {
        try await Task.detached(priority: .userInitiated) {
            // A cloud-only item may have no local file until a coordinated read
            // downloads it. Only confirmed absence may trigger a first upload.
            let snapshot: ICloudBackupSnapshot?
            do {
                snapshot = try NSFileCoordinator.coordinateRead(at: url) { try readSnapshot(at: $0) }
            } catch where error.isFileNotFound {
                return nil
            }
            // Validate outside file coordination. A rejected profile must never look like an absent backup.
            return try validatedSnapshot(snapshot)
        }.value
    }

    nonisolated static func validatedSnapshot(_ snapshot: ICloudBackupSnapshot?) throws -> ICloudBackupSnapshot? {
        guard let snapshot else { return nil }
        _ = try validatedContents(of: snapshot)
        for entry in snapshot.content.profiles {
            _ = try ProfileStore.validateYAMLSynchronously(entry.yaml)
        }
        return snapshot
    }

    private nonisolated static func readSnapshot(at url: URL) throws -> ICloudBackupSnapshot? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where error.isFileNotFound {
            return nil
        }
        return try ICloudBackupSnapshot.decoder.decode(ICloudBackupSnapshot.self, from: data)
    }

    nonisolated static func writeSnapshot(
        _ snapshot: ICloudBackupSnapshot,
        replacing expected: ICloudBackupSnapshot?,
        to url: URL,
        permit: OSAllocatedUnfairLock<Bool>
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            _ = try validatedContents(of: snapshot)
            let data = try ICloudBackupSnapshot.fileEncoder.encode(snapshot)
            do {
                try NSFileCoordinator.coordinateWrite(at: url) { locatedURL in
                    let current = try readSnapshot(at: locatedURL)
                    guard current == expected else { throw SyncInterruption.cloudBackupChanged(current) }
                    // Revocation and publication are mutually exclusive. Coordination,
                    // reading and encoding can all block without holding this lock.
                    try permit.withLock { allowed in
                        guard allowed else { throw SyncInterruption.disabled }
                        try data.write(to: locatedURL, options: .atomic)
                    }
                }
            } catch SyncInterruption.cloudBackupChanged(let current) {
                // Only offer to replace a valid backup. Release coordination before running the core.
                throw SyncInterruption.cloudBackupChanged(try validatedSnapshot(current))
            }
        }.value
    }
}
