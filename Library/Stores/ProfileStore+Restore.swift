import Foundation

extension ProfileStore {
    func replaceAll(
        with profiles: [Profile],
        contentsByID: [UUID: String],
        activeProfileID requestedActiveProfileID: UUID?,
        validateYAML: @escaping @Sendable (String) async throws -> Void = { _ = try await ProfileStore.validateYAML($0) },
        beforeInstall: () throws -> Void = {},
        commitSettings: ((UUID?) throws -> Void)? = nil
    ) async throws {
        guard !isRestoring else { throw CancellationError() }
        isRestoring = true
        restoreGeneration += 1
        defer { isRestoring = false }
        let restored = try Self.validatedRestoreProfiles(profiles, contentsByID: contentsByID)
        let staging = root.appendingPathComponent("Profiles.restore-\(UUID().uuidString)", isDirectory: true)
        var item = StagedFile(at: staging)
        defer { item.cleanUp() }
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
            for profile in restored {
                guard let content = contentsByID[profile.id] else { throw ProfileRestoreError.missingContent(profile.name) }
                try await validateYAML(content)
                try Data(content.utf8).write(to: staging.appendingPathComponent(profile.fileName))
            }
            // Write the manifest last so interrupted staging cannot look complete.
            try JSONFileStore.save(restored, to: staging.appendingPathComponent(AppConfiguration.profileIndexFileName).path)
        }.value
        try Task.checkCancellation()
        try beforeInstall()
        if restored.isEmpty, requiresProfile() { throw ProfileError.tunnelRequiresProfile }
        let selection = Self.repairedActiveProfileID(profiles: restored, storedID: requestedActiveProfileID)
        try item.install(at: directory) {
            if let commitSettings {
                try commitSettings(selection)
            } else {
                try runtime.setActiveProfileID(selection)
            }
        }
        catalogLoaded = true
        failedSubscriptionUpdates.removeAll()
        subscriptionAlerts?.reconcile(restored)
        comparisons?.clear()
        publish(restored, active: selection, reloadActive: true)
    }

    nonisolated static func repairedActiveProfileID(profiles: [Profile], storedID: UUID?) -> UUID? {
        if let storedID, profiles.contains(where: { $0.id == storedID }) {
            return storedID
        }
        return profiles.first?.id
    }

    nonisolated static func validatedRestoreProfiles(
        _ profiles: [Profile],
        contentsByID: [UUID: String]
    ) throws -> [Profile] {
        try validateProfileIdentities(profiles)
        for profile in profiles {
            try ICloudBackupProfile.validateRemoteURL(profile.remoteURL)
            guard contentsByID[profile.id] != nil else {
                throw ProfileRestoreError.missingContent(profile.name)
            }
        }
        return profiles
    }

    nonisolated static func validateProfileIdentities(_ profiles: [Profile]) throws {
        var ids = Set<UUID>()
        var fileNames = Set<String>()
        for profile in profiles {
            guard ids.insert(profile.id).inserted else {
                throw ProfileRestoreError.duplicateProfileID(profile.id)
            }
            guard Self.isRestorableFileName(profile.fileName) else {
                throw ProfileRestoreError.invalidFileName(profile.fileName)
            }
            guard fileNames.insert(profile.fileName.lowercased()).inserted else {
                throw ProfileRestoreError.duplicateFileName(profile.fileName)
            }
        }
    }

    private nonisolated static func isRestorableFileName(_ fileName: String) -> Bool {
        let url = URL(fileURLWithPath: fileName)
        return !fileName.isEmpty && fileName == url.lastPathComponent && url.isYAMLFile
    }
}
