import Foundation

public enum FilePath {
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "FilePath")

    /// Container shared between the host app and the Network Extension.
    /// On a properly-signed device this is the App-Group container. On
    /// the simulator (or any build without the entitlement) we fall back
    /// to the app's own Documents so the UI still works for testing —
    /// the extension's IPC won't function across processes in that case
    /// and a warning is logged once.
    public static var sharedDirectory: URL { resolvedShared }

    // `static let` is dispatch_once-protected, so the resolution and
    // accompanying warning fire exactly once per process regardless of
    // how many threads first touch sharedDirectory simultaneously.
    private static let resolvedShared: URL = {
        if AppConfiguration.supportsVPN, let url = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppConfiguration.appGroupID
        ) {
            return url
        }
        #if os(macOS)
        logger.warning("App group container unavailable for \(AppConfiguration.appGroupID); using local Application Support")
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = root.appendingPathComponent("ProxyCat", isDirectory: true)
        #else
        logger.warning("App group container unavailable for \(AppConfiguration.appGroupID); falling back to per-process Documents - IPC across host/extension will not work in this build")
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let url = docs.appendingPathComponent("FallbackAppGroup", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    /// Breaking core change. Never overwrite or activate the previous engine’s files.
    public static var coreDirectory: URL { directory("Meow", in: sharedDirectory) }

    public static var profilesDirectory: URL { directory("Profiles", in: coreDirectory) }

    /// Location of one profile YAML inside `Profiles/`. Centralizes the
    /// directory + filename composition used by the store, backup
    /// pipeline, editor, and share export.
    public static func profileURL(named fileName: String) -> URL {
        profilesDirectory.appendingPathComponent(fileName)
    }

    public static var workingDirectory: URL { directory("Working", in: coreDirectory) }

    /// The engine opens its recorder archive relative to its own home.
    /// Set the directory policy before the API can accept a save command.
    public static func prepareCaptureDirectory() throws {
        try prepareCaptureDirectory(in: workingDirectory)
    }

    static func prepareCaptureDirectory(in working: URL) throws {
        let url = working.appendingPathComponent("capture", isDirectory: true)
        let fm = FileManager.default
        for part in [working, url] where (try? fm.destinationOfSymbolicLink(atPath: part.path)) != nil {
            throw CocoaError(.fileWriteNoPermission)
        }
        try fm.createPrivateDirectory(at: url)
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try fm.setAttributes(attributes, ofItemAtPath: url.path)
    }

    public static var logsDirectory: URL { directory("Logs", in: sharedDirectory) }

    public static var activeProxyCatLogMarkerFile: URL {
        logsDirectory.appendingPathComponent(AppConfiguration.activeProxyCatLogMarkerFileName)
    }

    public static var activeProxyCatLogLivenessFile: URL {
        logsDirectory.appendingPathComponent(AppConfiguration.activeProxyCatLogLivenessFileName)
    }

    public static func activeLogFilePaths() -> Set<String> {
        activeLogFilePaths(in: logsDirectory)
    }

    static func activeLogFilePaths(in directory: URL) -> Set<String> {
        let marker = directory.appendingPathComponent(AppConfiguration.activeProxyCatLogMarkerFileName)
        let liveness = directory.appendingPathComponent(AppConfiguration.activeProxyCatLogLivenessFileName)
        guard let path = activeLogPath(from: marker, liveness: liveness, logsDirectory: directory) else {
            return []
        }
        return [path]
    }

    private static func activeLogPath(from marker: URL, liveness: URL, logsDirectory: URL) -> String? {
        guard let data = try? Data(contentsOf: marker),
              let raw = String(data: data, encoding: .utf8)
        else { return nil }

        // `ProxyCatLogPersistence.start` opens the companion FIFO read end
        // before writing the marker file. When the owning process crashes or
        // is jetsammed, the kernel closes the read end so `O_WRONLY|O_NONBLOCK`
        // returns ENXIO, proving the marker is stale and safe to remove.
        let isLive = (try? TunnelActivity.isRunning(at: liveness)) == true
        guard isLive else {
            if (try? TunnelActivity.isRunning(at: liveness)) != true,
               (try? Data(contentsOf: marker)) == data {
                try? FileManager.default.removeItem(at: marker)
            }
            return nil
        }

        return resolvedActiveLogPath(
            storedPath: raw.trimmed,
            logsDirectory: logsDirectory
        )
    }

    /// Resolve the path stored in an extension-written marker.
    ///
    /// App container UUIDs change when the app is reinstalled or updated,
    /// while the extension's marker file can survive with its old
    /// absolute path. Prefer the stored path when it still exists, then
    /// fall back to the same filename inside the current logs directory.
    nonisolated static func resolvedActiveLogPath(
        storedPath: String,
        logsDirectory: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String? {
        guard !storedPath.isEmpty else { return nil }
        if fileExists(storedPath) {
            return storedPath
        }

        let name = URL(fileURLWithPath: storedPath).lastPathComponent
        guard !name.isEmpty, name != "/" else { return nil }
        let candidate = logsDirectory.appendingPathComponent(name).path
        return fileExists(candidate) ? candidate : nil
    }

    /// ProfileStore and the extension resolve all engine inputs under Meow.
    public static var runtimeSettingsFilePath: String {
        coreDirectory.appendingPathComponent(AppConfiguration.runtimeSettingsFileName).path
    }

    public static var moduleFilePath: URL {
        coreDirectory.appendingPathComponent("surge.json")
    }

    /// Host preferences and daily traffic are independent of core profiles.
    public static var hostSettingsFilePath: String {
        sharedDirectory.appendingPathComponent(AppConfiguration.hostSettingsFileName).path
    }

    /// Local metadata for iCloud sync. Kept in the App Group so the app
    /// preserves the user's sync preference across launches, but not
    /// read by the Network Extension or mirrored to iCloud.
    public static var iCloudSyncStateFilePath: String {
        coreDirectory.appendingPathComponent(AppConfiguration.iCloudSyncStateFileName).path
    }

    /// Path of the rolling daily-traffic log JSON. Read/written only by
    /// the host app's `DailyUsageStore`.
    public static var dailyUsageFilePath: String {
        sharedDirectory.appendingPathComponent(AppConfiguration.dailyUsageFileName).path
    }

    private static func directory(_ name: String, in parent: URL) -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
