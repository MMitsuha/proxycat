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
}
