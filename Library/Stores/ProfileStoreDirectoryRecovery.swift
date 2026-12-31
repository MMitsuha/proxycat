import Foundation

/// An interrupted atomic swap can leave a restore directory beside the live catalog.
/// Only a catalog admitted by the core can supersede another copy.
enum ProfileStoreDirectoryRecovery {
    private static let logger = ProxyCatLogger(
        subsystem: "io.proxycat.Library",
        category: "ProfileStoreRecovery"
    )

    @discardableResult
    static func recover(root: URL, fileManager fm: FileManager = .default) -> Bool {
        let live = root.appendingPathComponent("Profiles", isDirectory: true)
        guard fm.fileExists(atPath: root.path) else { return true }
        do {
            let entries = try fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
            let candidates = restoreDirectories(in: entries)
            guard !candidates.isEmpty else { return true }

            // Leave rejected or incomplete staging intact for manual recovery.
            let valid = try candidates.filter { try hasCompleteCatalog($0, fileManager: fm) }
            if try !hasCompleteCatalog(live, fileManager: fm) {
                guard let candidate = valid.first else {
                    logger.error("No complete profile catalog available for recovery")
                    return false
                }
                try Task.checkCancellation()
                try promote(candidate, to: live, fileManager: fm)
                logger.warning("Recovered profile catalog from \(candidate.lastPathComponent)")
            }

            // Cleanup is safe only after verifying or recovering the live catalog.
            for candidate in valid where fm.fileExists(atPath: candidate.path) {
                try Task.checkCancellation()
                try? fm.removeItem(at: candidate)
            }
            return true
        } catch {
            logger.error("Could not recover profile catalog: \(error.localizedDescription)")
            return false
        }
    }

    private static func restoreDirectories(in entries: [URL]) -> [URL] {
        let prefix = "Profiles.restore-"
        return entries.filter { url in
            let name = url.lastPathComponent
            return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { lhs, rhs in
            let leftDate = try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let rightDate = try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return (leftDate ?? .distantPast) > (rightDate ?? .distantPast)
        }
    }

    private static func hasCompleteCatalog(_ directory: URL, fileManager fm: FileManager) throws -> Bool {
        guard fm.fileExists(atPath: directory.path),
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
        else { return false }
        let index = directory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        guard fm.fileExists(atPath: index.path),
              try index.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true
        else { return false }
        let data = try Data(contentsOf: index)
        guard let profiles = try? JSONDecoder().decode([Profile].self, from: data),
              (try? ProfileStore.validateProfileIdentities(profiles)) != nil
        else { return false }

        return try profiles.allSatisfy { profile in
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(profile.fileName)
            guard fm.fileExists(atPath: file.path),
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let yaml = String(data: try Data(contentsOf: file), encoding: .utf8)
            else { return false }
            return (try? ProfileStore.validateYAMLSynchronously(yaml)) != nil
        }
    }

    private static func promote(_ candidate: URL, to live: URL, fileManager fm: FileManager) throws {
        var displaced: URL?
        if fm.fileExists(atPath: live.path) {
            guard try live.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileWriteFileExists)
            }
            let entries = try fm.contentsOfDirectory(at: live, includingPropertiesForKeys: nil)
            if entries.isEmpty {
                try fm.removeItem(at: live)
            } else {
                // Preserve partially recoverable YAML and metadata at a path outside cleanup.
                guard entries.contains(where: {
                    $0.lastPathComponent == AppConfiguration.profileIndexFileName || $0.isYAMLFile
                }) else { throw CocoaError(.fileWriteFileExists) }
                let damaged = live.deletingLastPathComponent()
                    .appendingPathComponent("Profiles.damaged-\(UUID().uuidString)", isDirectory: true)
                try fm.moveItem(at: live, to: damaged)
                displaced = damaged
            }
        }
        do {
            try fm.moveItem(at: candidate, to: live)
        } catch {
            if let displaced, !fm.fileExists(atPath: live.path) {
                try fm.moveItem(at: displaced, to: live)
            }
            throw error
        }
    }
}
