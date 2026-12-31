import Foundation
import Testing
@testable import Library

@Suite final class ProxyCatLogPersistenceTests {
    private let tempDir: URL

    init() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("io.proxycat.log-test.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.tempDir = dir
    }

    deinit {
        try? FileManager.default.removeItem(at: tempDir)
    }

    @Test(arguments: [
        (LogLevel.debug, ["DEBUG", "INFO", "WARN", "ERROR"]),
        (.info, ["INFO", "WARN", "ERROR"]),
        (.warning, ["WARN", "ERROR"]),
        (.error, ["ERROR"]),
        (.silent, [])
    ])
    func savesDiagnosticsAtOrAboveSelectedLevel(minimum: LogLevel, expected: [String]) throws {
        let persistence = ProxyCatLogPersistence(minimumLevel: { minimum })
        let path = try persistence.start(directory: tempDir)
        for level in [LogLevel.debug, .info, .warning, .error] {
            persistence.append(level: level, category: "PTP", message: "message")
        }
        persistence.stop()

        let contents = try String(contentsOfFile: path, encoding: .utf8)
        let lines = contents.split(separator: "\n").filter { $0.contains("[PTP]") }
        #expect(lines.count == expected.count)
        for (line, label) in zip(lines, expected) {
            #expect(line.hasSuffix("[\(label)] [PTP] message"))
        }
    }

    @Test func coreBatchRespectsCursorThresholdAndEventTime() throws {
        let persistence = ProxyCatLogPersistence(minimumLevel: { .warning })
        let path = try persistence.start(directory: tempDir)
        let messages: [CoreStatus.Message] = [
            .init(id: 1, level: 3, time: 1_000_000_000, message: "already saved"),
            .init(id: 2, level: 1, time: 1_000_000_000, message: "filtered"),
            .init(id: 3, level: 2, time: 1_000_000_000, message: "warning"),
        ]
        persistence.append(messages, since: 1)
        persistence.append(messages, since: 3)
        persistence.stop()
        let contents = try String(contentsOfFile: path, encoding: .utf8)
        let lines = contents.split(separator: "\n").filter { $0.contains("[meow-rs]") }
        #expect(lines.count == 1)
        #expect(lines.first?.hasSuffix(":01.000 [WARN] [meow-rs] warning") == true)
    }

    @Test func writesProxyCatPrefixedUTF8SessionLog() throws {
        let date = Date(timeIntervalSince1970: 1_778_484_600)
        let file = try PersistentLogFile(
            directory: tempDir,
            prefix: AppConfiguration.proxyCatLogFilePrefix,
            sessionName: "proxycat",
            openedAt: date
        )

        file.append(level: "INFO", category: "PTP", message: "startTunnel", at: date)
        file.close(sessionName: "proxycat", at: date)

        #expect(file.url.lastPathComponent.hasPrefix("proxycat-"))
        #expect(file.url.pathExtension == "log")

        let text = try String(contentsOf: file.url, encoding: .utf8)
        #expect(text.contains("=== proxycat session started "))
        #expect(text.contains("[INFO] [PTP] startTunnel"))
        #expect(text.contains("=== proxycat session ended "))
    }

    @Test func sameSecondCollisionGetsNumericSuffix() throws {
        let date = Date(timeIntervalSince1970: 1_778_484_600)
        let first = try PersistentLogFile(
            directory: tempDir,
            prefix: AppConfiguration.proxyCatLogFilePrefix,
            sessionName: "proxycat",
            openedAt: date
        )
        let second = try PersistentLogFile(
            directory: tempDir,
            prefix: AppConfiguration.proxyCatLogFilePrefix,
            sessionName: "proxycat",
            openedAt: date
        )

        first.close(sessionName: "proxycat", at: date)
        second.close(sessionName: "proxycat", at: date)

        #expect(first.url.lastPathComponent.hasPrefix("proxycat-"))
        #expect(second.url.lastPathComponent.hasPrefix("proxycat-"))
        #expect(second.url.lastPathComponent.hasSuffix("-1.log"))
    }

    @Test func activeLogMarkerReflectsLiveSessionAndCleansUpAfterCrash() throws {
        let marker = tempDir.appendingPathComponent(AppConfiguration.activeProxyCatLogMarkerFileName)
        let liveness = tempDir.appendingPathComponent(AppConfiguration.activeProxyCatLogLivenessFileName)

        // 1. Live session: marker is reported active while the persistence instance holds the FIFO open.
        let livePath: String = try {
            let persistence = ProxyCatLogPersistence(minimumLevel: { .info })
            let path = try persistence.start(directory: tempDir)
            #expect(FileManager.default.fileExists(atPath: marker.path))
            #expect(try TunnelActivity.isRunning(at: liveness))
            #expect(FilePath.activeLogFilePaths(in: tempDir) == [path])

            let listedWhileLive = StorageMaintenance.savedLogs(
                in: tempDir,
                activePaths: FilePath.activeLogFilePaths(in: tempDir),
                policy: .keepAll
            )
            #expect(listedWhileLive.first?.isActive == true)

            // Drop `persistence` WITHOUT calling `stop()` to simulate an extension crash/jetsam:
            // `.active-proxycat-log-path` stays on disk, while the kernel closes the FIFO reader fd.
            return path
        }()

        // 2. Post-crash: marker file still exists on disk, but FIFO probe returns ENXIO -> stale.
        #expect(FileManager.default.fileExists(atPath: marker.path))
        #expect(try !TunnelActivity.isRunning(at: liveness))
        #expect(FilePath.activeLogFilePaths(in: tempDir).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))

        // 3. Crashed session's log file is no longer pinned as LIVE and is eligible for pruning.
        let newer = (10...20).map { tempDir.appendingPathComponent("proxycat-20990101-1200\($0).log") }
        for url in newer { try Data().write(to: url) }
        let afterPrune = StorageMaintenance.savedLogs(
            in: tempDir,
            activePaths: FilePath.activeLogFilePaths(in: tempDir),
            policy: .last10
        )
        #expect(afterPrune.allSatisfy { !$0.isActive })
        #expect(!FileManager.default.fileExists(atPath: livePath))

        // 4. Legacy stale marker without any companion FIFO is also treated as stale and removed.
        let legacyLog = newer[0]
        try Data((legacyLog.path + "\n").utf8).write(to: marker)
        try? FileManager.default.removeItem(at: liveness)
        #expect(FilePath.activeLogFilePaths(in: tempDir).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }
}
