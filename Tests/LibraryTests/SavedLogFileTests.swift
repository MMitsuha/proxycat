import Foundation
import Testing
@testable import Library

@Suite struct SavedLogFileTests {
    @Test func listingRetainsActiveFilesAndTheLatestSessionsOfEachKind() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let files = (10...21).map { directory.appendingPathComponent("mihomo-20260511-1200\($0).log") }
        let host = directory.appendingPathComponent("proxycat-20260511-120000.log")
        let unmanaged = directory.appendingPathComponent("notes.log")
        for file in files + [host, unmanaged] { try Data().write(to: file) }

        let all = StorageMaintenance.savedLogs(in: directory, activePaths: [], policy: .keepAll)
        #expect(all.count == files.count + 1)
        let active = try #require(all.first { $0.fileName == files[0].lastPathComponent })
        let logs = StorageMaintenance.savedLogs(in: directory, activePaths: [active.url.path], policy: .last10)
        #expect(logs.filter(\.isActive).map(\.fileName) == [active.fileName])
        #expect(logs.filter { $0.kind == .proxycat }.map(\.fileName) == [host.lastPathComponent])
        let retained = logs.filter { $0.kind == .mihomo && !$0.isActive }
        #expect(retained.map(\.fileName) == files.suffix(10).reversed().map(\.lastPathComponent))
        #expect(!FileManager.default.fileExists(atPath: files[1].path))
        #expect(FileManager.default.fileExists(atPath: unmanaged.path))
    }

    @Test func displaysLegacyAndOffsetMihomoLinesInTheViewerTimeZone() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let samples = [
            ("2026-03-08T09:59:59.999 [INFO] 中文  ", "2026-03-08T01:59:59.999-08:00 [INFO] 中文  "),
            ("2026-03-08T18:00:00.130+08:00 [WARN] x", "2026-03-08T03:00:00.130-07:00 [WARN] x"),
            ("=== mihomo session started 2026-03-08T00:30:00Z ===", "=== mihomo session started 2026-03-07T16:30:00-08:00 ==="),
            ("=== mihomo session ended 2026-03-08T18:00:01+08:00 ===", "=== mihomo session ended 2026-03-08T03:00:01-07:00 ==="),
        ]
        for (raw, expected) in samples {
            let line = SavedLogLine(number: 1, text: raw)
            #expect(line.displayText(kind: .mihomo, timeZone: zone) == expected)
            #expect(line.displayText(kind: .proxycat, timeZone: zone) == raw)
        }
    }

    @Test func leavesNonTimestampedLinesIntact() {
        for raw in ["", "malformed", "continued at 2026-03-08T09:59:59Z", "2026-03-08T09:59:59.999 user data"] {
            let line = SavedLogLine(number: 2, text: raw)
            #expect(line.displayText(kind: .mihomo, timeZone: .gmt) == raw)
        }
    }

    @Test func decodesUTF8ChineseWithoutReplacement() {
        let text = "2026-05-11T02:00:00.000 [info] 连接成功，节点=日本\n"
        let decoded = SavedLogFileReader.decodeUTF8(Data(text.utf8))
        #expect(decoded.text == text)
        #expect(decoded.replacedInvalidUTF8 == false)
    }

    @Test func stripsUTF8BOM() {
        var data = Data([0xEF, 0xBB, 0xBF])
        data.append(Data("中文日志\n".utf8))

        let decoded = SavedLogFileReader.decodeUTF8(data)

        #expect(decoded.text == "中文日志\n")
        #expect(decoded.replacedInvalidUTF8 == false)
    }

    @Test func replacesInvalidUTF8InsteadOfFailing() {
        let decoded = SavedLogFileReader.decodeUTF8(Data([0xE4, 0xB8]))

        #expect(decoded.text == "\u{FFFD}")
        #expect(decoded.replacedInvalidUTF8 == true)
    }

    @Test func buildsStableLineNumbersAndDropsOnlyFinalEmptyLine() {
        let lines = SavedLogFileReader.makeLines(from: "one\n\nthree\n")

        #expect(lines == [
            SavedLogLine(number: 1, text: "one"),
            SavedLogLine(number: 2, text: ""),
            SavedLogLine(number: 3, text: "three"),
        ])
    }

    @Test func managedLogFilePrefixesIncludeMihomoAndProxyCat() {
        #expect(StorageMaintenance.isManagedSavedLogFile(URL(fileURLWithPath: "/tmp/mihomo-20260511-120000.log")))
        #expect(StorageMaintenance.isManagedSavedLogFile(URL(fileURLWithPath: "/tmp/proxycat-20260511-120000.log")))
        #expect(!StorageMaintenance.isManagedSavedLogFile(URL(fileURLWithPath: "/tmp/other-20260511-120000.log")))
        #expect(!StorageMaintenance.isManagedSavedLogFile(URL(fileURLWithPath: "/tmp/proxycat-20260511-120000.txt")))
    }

    @Test func loadsSmallFile() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxycat-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("first\nsecond\n".utf8).write(to: url)

        let document = try SavedLogFileReader.load(path: url.path)

        #expect(document.lines.map(\.text) == ["first", "second"])
        #expect(document.size == 13)
    }

    @Test func rejectsFilesAboveViewLimit() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("proxycat-log-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(repeating: 0x41, count: 128).write(to: url)

        do {
            _ = try SavedLogFileReader.load(path: url.path, maxBytes: 16)
            Issue.record("Expected an oversized-log error")
        } catch let error as SavedLogFileReadError {
            #expect(error == .fileTooLarge(128))
        }
    }
}

@Suite struct SavedLogFileInfoTests {
    @Test func parsesLegacyMihomoFilenameAsUTC() throws {
        let url = URL(fileURLWithPath: "/tmp/mihomo-20260511-141233.log")
        let info = SavedLogFileInfo.parse(
            url: url,
            size: 1024,
            modifiedAt: .distantPast,
            isActive: false
        )
        let expected = try Date.ISO8601FormatStyle().parse("2026-05-11T14:12:33Z")
        #expect(info?.kind == .mihomo)
        #expect(info?.url == url)
        #expect(info?.size == 1024)
        #expect(info?.startedAt == expected)
        #expect(info?.isActive == false)
    }

    @Test func parsesOffsetAndCollisionSuffixInMihomoFilenames() throws {
        let expected = try Date.ISO8601FormatStyle().parse("2026-05-11T14:12:33Z")
        for timestamp in ["20260511-221233+0800", "20260511-071233-0700-2", "20260511-141233+0000-1"] {
            let info = SavedLogFileInfo.parse(
                url: URL(fileURLWithPath: "/tmp/mihomo-\(timestamp).log"),
                size: 0,
                modifiedAt: .distantPast,
                isActive: false
            )
            #expect(info?.startedAt == expected)
        }
    }

    @Test func parsesProxyCatFilename() {
        let info = SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/proxycat-20260511-141233.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: true
        )
        #expect(info?.startedAt == makeLocalDate(year: 2026, month: 5, day: 11, hour: 14, minute: 12, second: 33))
        #expect(info?.kind == .proxycat)
        #expect(info?.isActive == true)
    }

    @Test func toleratesSameSecondCollisionSuffix() {
        // Writer appends `-1`, `-2`, …, `-99` when multiple sessions
        // start in the same wall-clock second. The suffix must not
        // affect the parsed startedAt.
        let suffixed = SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/mihomo-20260511-141233-2.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        )
        let plain = SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/mihomo-20260511-141233.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        )
        #expect(suffixed?.startedAt == plain?.startedAt)
    }

    @Test func rejectsUnknownPrefix() {
        #expect(SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/other-20260511-120000.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        ) == nil)
    }

    @Test func rejectsMalformedTimestamp() {
        // Prefix matches but the date portion is garbage — the
        // pruner relies on this returning nil to skip suspect
        // files instead of letting them poison the retention sort.
        #expect(SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/mihomo-not-a-date.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        ) == nil)
    }

    @Test func rejectsTimestampWithoutTimePart() {
        #expect(SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/mihomo-20260511.log"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        ) == nil)
    }

    @Test func rejectsNonLogExtension() {
        #expect(SavedLogFileInfo.parse(
            url: URL(fileURLWithPath: "/tmp/mihomo-20260511-120000.txt"),
            size: 0,
            modifiedAt: .distantPast,
            isActive: false
        ) == nil)
    }

    @Test func kindMatchingOnlyChecksPrefixAndExtension() {
        // The cheap "is this our file" check used by isManagedSavedLogFile
        // intentionally doesn't validate the date — that's parse()'s job.
        #expect(SavedLogFileInfo.Kind.matching(filename: "mihomo-anything.log") == .mihomo)
        #expect(SavedLogFileInfo.Kind.matching(filename: "proxycat-something.log") == .proxycat)
        #expect(SavedLogFileInfo.Kind.matching(filename: "mihomo-anything.txt") == nil)
        #expect(SavedLogFileInfo.Kind.matching(filename: "random.log") == nil)
    }

    private func makeLocalDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = .current
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.minute = minute
        components.second = second
        return components.date!
    }
}
