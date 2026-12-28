import Foundation

/// Filesystem maintenance for the App Group container: cache sizing,
/// cache clearing, and saved-log retention. Kept separate from
/// `FilePath` (which only resolves locations) so path resolution stays
/// side-effect free.
public enum StorageMaintenance {
    /// Total bytes consumed by mihomo's home directory — the rule-provider
    /// cache.db, the GeoIP / GeoSite / ASN databases, and the downloaded
    /// external UI bundle. Returns 0 on enumeration errors. Profile YAMLs
    /// live in a sibling directory and are not counted. Compile-time
    /// bundled assets (see BundledAssets) are also excluded since they
    /// don't represent reclaimable space.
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

    /// Enforce the user's saved-log retention policy. Counts only
    /// managed per-session log files in `logsDirectory`, grouping
    /// mihomo and proxycat logs separately so "last 10" keeps both
    /// sides of roughly the last 10 sessions.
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

        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true
            else { return nil }
            return SavedLogFileInfo.parse(
                url: url,
                size: Int64(values.fileSize ?? 0),
                modifiedAt: values.contentModificationDate ?? .distantPast,
                isActive: activePaths.contains(url.path)
            )
        }
    }

    private static func prune(_ entries: [SavedLogFileInfo], keeping keep: Int) -> Bool {
        guard keep > 0, entries.count > keep else { return false }
        let candidates = entries.lazy.filter { !$0.isActive }
        var attemptedRemoval = false

        // Sort by startedAt desc, with a filename tiebreak so two
        // sessions that opened in the same wall-clock second
        // (writer appends `-N` to the second one's filename) have a
        // deterministic order. Pruning then picks the same survivor
        // every run, which matters because the user may delete by
        // hand from the list and expect retention to keep "the same
        // ones" next time. Retention drops the oldest *sessions* —
        // going by mtime would let an active session's last write
        // reorder old, finished sessions and accidentally evict a
        // sibling kind on the same disk write.
        for entries in Dictionary(grouping: candidates, by: \.kind).values {
            guard entries.count > keep else { continue }
            attemptedRemoval = true
            let sorted = entries.sorted(by: orderByStartedAtDesc)
            for entry in sorted.dropFirst(keep) {
                try? FileManager.default.removeItem(at: entry.url)
            }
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
        SavedLogFileInfo.Kind.matching(filename: url.lastPathComponent) != nil
    }

    static let cacheClearTokenName = ".cache-clear-token"

    /// Removes everything inside `workingDirectory` so mihomo will
    /// re-fetch its caches on the next start. Profiles are untouched,
    /// and any compile-time bundled assets (see BundledAssets) are
    /// preserved so the user doesn't lose embedded geo databases /
    /// external UI to a Clear Cache tap.
    ///
    /// Also writes a fresh `.cache-clear-token` so the iOS Network
    /// Extension drops its process-private `cache.db` on next start.
    public static func clearCache() throws {
        try clearCache(in: FilePath.workingDirectory)
    }

    static func clearCache(in workingDirectory: URL) throws {
        let fm = FileManager.default
        let protected = protectedWorkingDirectoryNames
        let entries = try fm.contentsOfDirectory(at: workingDirectory, includingPropertiesForKeys: nil)
        for entry in entries {
            if protected.contains(entry.lastPathComponent) { continue }
            try fm.removeItem(at: entry)
        }
        let tokenURL = workingDirectory.appendingPathComponent(cacheClearTokenName)
        try Data(UUID().uuidString.utf8).write(to: tokenURL, options: .atomic)
    }

    private static var protectedWorkingDirectoryNames: Set<String> {
        BundledAssets.protectedTopLevelNames
            .union([
                FilePath.mitmCertificateFile.lastPathComponent,
                FilePath.mitmPrivateKeyFile.lastPathComponent,
                BundledAssets.legacyUIBackup,
                BundledAssets.installFifoName,
                cacheClearTokenName,
            ])
    }

    private static func isUnderProtectedTopLevel(
        url: URL,
        workingPath: String,
        protected: Set<String>
    ) -> Bool {
        guard !protected.isEmpty else { return false }
        let entryPath = url.standardizedFileURL.path
        let prefix = workingPath.hasSuffix("/") ? workingPath : workingPath + "/"
        guard entryPath.hasPrefix(prefix),
              let firstComponent = entryPath.dropFirst(prefix.count).split(separator: "/").first
        else { return false }
        return protected.contains(String(firstComponent))
    }
}
