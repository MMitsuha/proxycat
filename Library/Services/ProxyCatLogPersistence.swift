import Foundation

public final class ProxyCatLogPersistence: @unchecked Sendable {
    public static let shared = ProxyCatLogPersistence(minimumLevel: { CoreBridge.recordingLogLevel })

    private let lock = NSLock()
    private let minimumLevel: @Sendable () -> LogLevel
    private var current: PersistentLogFile?
    private var markerURL: URL?
    private var livenessURL: URL?
    private var livenessHandle: FileHandle?

    init(minimumLevel: @escaping @Sendable () -> LogLevel) {
        self.minimumLevel = minimumLevel
    }

    @discardableResult
    public func start(directory: URL = FilePath.logsDirectory) throws -> String {
        if let path = lock.withLock({ refreshActiveMarkerLocked() }) {
            return path
        }

        let file = try PersistentLogFile(
            directory: directory,
            prefix: AppConfiguration.proxyCatLogFilePrefix,
            sessionName: "proxycat"
        )
        let marker = directory.appendingPathComponent(AppConfiguration.activeProxyCatLogMarkerFileName)
        let liveness = directory.appendingPathComponent(AppConfiguration.activeProxyCatLogLivenessFileName)

        let existingPath: String? = lock.withLock {
            if let path = refreshActiveMarkerLocked() {
                return path
            }
            current = file
            markerURL = marker
            livenessURL = liveness
            // Open the FIFO read end before writing the marker so observers
            // never see a live marker without an open reader. If this process
            // crashes or is jetsammed, the kernel closes the fd automatically.
            livenessHandle = try? TunnelActivity.markRunning(at: liveness)
            Self.writeActiveMarker(marker, path: file.url.path)
            return nil
        }
        if let existingPath {
            file.close(sessionName: "proxycat")
            try? FileManager.default.removeItem(at: file.url)
            return existingPath
        }
        return file.url.path
    }

    public func append(level: LogLevel, category: String, message: String) {
        let file = lock.withLock { current }
        guard let file, level.rawValue >= minimumLevel().rawValue else { return }
        append(to: file, level: level, category: category, message: message, at: .now)
    }

    /// Read the live recording threshold once per batch, avoiding a core
    /// round trip for each line in a burst.
    func append(_ messages: [CoreStatus.Message], since cursor: UInt64) {
        guard !messages.isEmpty, let file = lock.withLock({ current }) else { return }
        let minimum = minimumLevel()
        for message in messages where message.id > cursor && message.level >= minimum.rawValue {
            let entry = message.entry
            append(to: file, level: entry.level, category: "meow-rs", message: entry.message, at: entry.timestamp)
        }
    }

    private func append(to file: PersistentLogFile, level: LogLevel, category: String, message: String, at date: Date) {
        let label: String
        switch level {
        case .debug: label = "DEBUG"
        case .info: label = "INFO"
        case .warning: label = "WARN"
        case .error: label = "ERROR"
        case .silent: return
        }
        file.append(level: label, category: category, message: message, at: date)
    }

    public func stop() {
        let (file, marker, handle): (PersistentLogFile?, URL?, FileHandle?) = lock.withLock {
            defer {
                current = nil
                markerURL = nil
                livenessURL = nil
                livenessHandle = nil
            }
            return (current, markerURL, livenessHandle)
        }

        guard let file else { return }
        if let marker {
            Self.removeActiveMarker(marker, path: file.url.path)
        }
        try? handle?.close()
        file.close(sessionName: "proxycat")
    }

    private func refreshActiveMarkerLocked() -> String? {
        guard let path = current?.url.path else { return nil }
        if livenessHandle == nil, let livenessURL {
            livenessHandle = try? TunnelActivity.markRunning(at: livenessURL)
        }
        if let markerURL { Self.writeActiveMarker(markerURL, path: path) }
        return path
    }

    private static func writeActiveMarker(_ markerURL: URL, path: String) {
        let data = Data((path + "\n").utf8)
        try? data.write(to: markerURL, options: .atomic)
    }

    private static func removeActiveMarker(_ markerURL: URL, path: String) {
        guard let data = try? Data(contentsOf: markerURL),
              String(data: data, encoding: .utf8) == path + "\n"
        else { return }
        try? FileManager.default.removeItem(at: markerURL)
    }
}
