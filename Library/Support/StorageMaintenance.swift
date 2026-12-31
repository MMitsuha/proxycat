import Foundation

/// Filesystem maintenance for the App Group container: cache sizing,
/// cache clearing, and saved-log retention. Kept separate from
/// `FilePath` (which only resolves locations) so path resolution stays
/// side-effect free.
public enum StorageMaintenance {
    /// Only count files that Clear Cache can actually remove.
    public static func cacheSize() -> Int64 {
        cacheSize(in: FilePath.workingDirectory)
    }

    static func cacheSize(in workingDirectory: URL) -> Int64 {
        let protected = protectedWorkingDirectoryNames
        let workingPath = workingDirectory.standardizedFileURL.path
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: workingDirectory,
            includingPropertiesForKeys: Array(keys),
            options: [],
            errorHandler: nil
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if isUnderProtectedTopLevel(url: url, workingPath: workingPath, protected: protected) {
                continue
            }
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { continue }
            total += Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
        }
        return total
    }

    /// Reuse the retention scan unless a removal was attempted. In that
    /// case, read back the actual directory, including any failed deletions.
    public static func savedLogs(afterApplying policy: LogRetention) -> [SavedLogFileInfo] {
        savedLogs(in: FilePath.logsDirectory, activePaths: FilePath.activeLogFilePaths(), policy: policy)
    }

    static func savedLogs(in directory: URL, activePaths: Set<String>, policy: LogRetention) -> [SavedLogFileInfo] {
        var entries = readSavedLogs(in: directory, activePaths: activePaths)
        if prune(entries, keeping: policy.rawValue) {
            entries = readSavedLogs(in: directory, activePaths: activePaths)
        }
        return entries.sorted(by: orderByStartedAtDesc)
    }

    private static let logPruningQueue = DispatchQueue(label: "io.proxycat.log-pruning", qos: .utility)

    /// Activation and Settings callbacks run on the main thread. Read the live
    /// session markers on the worker, immediately before scanning the directory.
    public static func scheduleLogPruning(policy: LogRetention) {
        guard policy != .keepAll else { return }
        logPruningQueue.async { pruneSavedLogs(policy: policy) }
    }

    /// Enforce the saved-log retention policy for unified session files.
    /// Files the extension is currently writing to are always
    /// preserved — deleting an open inode silently keeps growing it.
    /// This performs synchronous file I/O. UI callers use scheduleLogPruning.
    public static func pruneSavedLogs(
        policy: LogRetention,
        activePaths: Set<String> = FilePath.activeLogFilePaths()
    ) {
        guard policy.rawValue > 0 else { return }
        let entries = readSavedLogs(in: FilePath.logsDirectory, activePaths: activePaths)
        _ = prune(entries, keeping: policy.rawValue)
    }

    private static func readSavedLogs(in directory: URL, activePaths: Set<String>) -> [SavedLogFileInfo] {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return [] }

        // On Apple platforms the marker can contain /var while Foundation
        // enumerates the same directory as /private/var. Resolve once per
        // active file and reuse the directory for every listed session.
        let canonical = directory.resolvingSymlinksInPath().standardizedFileURL
        let live = Set(activePaths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { return nil }
            return SavedLogFileInfo.parse(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? .distantPast,
                isActive: live.contains(canonical.appendingPathComponent(url.lastPathComponent).path)
            )
        }
    }

    private static func prune(_ entries: [SavedLogFileInfo], keeping keep: Int) -> Bool {
        guard keep > 0, entries.count > keep else { return false }
        let candidates = entries.lazy.filter { !$0.isActive }
        var attemptedRemoval = false

        // Use the session start and filename so writes to an active
        // session cannot change which completed files are pruned.
        for entry in candidates.sorted(by: orderByStartedAtDesc).dropFirst(keep) {
            attemptedRemoval = true
            try? FileManager.default.removeItem(at: entry.url)
        }
        return attemptedRemoval
    }

    /// Shared comparator used by both `pruneSavedLogs` and the
    /// SavedLogsView listing so the on-disk file the user sees at
    /// position N is exactly the file that survives at position N
    /// after a retention sweep. Newer session → earlier in the list;
    /// fileName breaks ties so same-second collisions stay stable.
    public static func orderByStartedAtDesc(_ lhs: SavedLogFileInfo, _ rhs: SavedLogFileInfo) -> Bool {
        if lhs.startedAt != rhs.startedAt {
            return lhs.startedAt > rhs.startedAt
        }
        return lhs.fileName < rhs.fileName
    }

    public static func isManagedSavedLogFile(_ url: URL) -> Bool {
        SavedLogFileInfo.isSessionFile(url.lastPathComponent)
    }

    /// Authority, module grants and profile YAML are outside Working.
    /// The kernel owns capture and selection state inside Working.
    public static func clearCache() throws {
        try clearCache(in: FilePath.workingDirectory)
    }

    static func clearCache(
        in workingDirectory: URL,
        additionalProtected: Set<String> = [],
        coordinationTimeout: TimeInterval = 3
    ) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: workingDirectory.path, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        try BundledAssets.withInstallCoordination(
            in: workingDirectory,
            fm: fm,
            timeout: coordinationTimeout
        ) {
            let protected = protectedWorkingDirectoryNames.union(additionalProtected)
            let entries = try fm.contentsOfDirectory(at: workingDirectory, includingPropertiesForKeys: nil)
            for entry in entries {
                let name = entry.lastPathComponent
                if protected.contains(name) || BundledAssets.isInstallStagingFileName(name) { continue }
                do {
                    try fm.removeItem(at: entry)
                } catch where error.isFileNotFound {
                    continue
                }
            }
        }
    }

    private static var protectedWorkingDirectoryNames: Set<String> {
        BundledAssets.protectedTopLevelNames
            .union([
                "capture", "selector-cache.json",
                BundledAssets.legacyUIBackup,
                BundledAssets.installFifoName,
            ])
    }

    private static func isUnderProtectedTopLevel(
        url: URL,
        workingPath: String,
        protected: Set<String>
    ) -> Bool {
        let entryPath = url.standardizedFileURL.path
        let prefix = workingPath.hasSuffix("/") ? workingPath : workingPath + "/"
        guard entryPath.hasPrefix(prefix),
              let firstComponent = entryPath.dropFirst(prefix.count).split(separator: "/").first
        else { return false }
        let name = String(firstComponent)
        return protected.contains(name) || BundledAssets.isInstallStagingFileName(name)
    }
}
