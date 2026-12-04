import Foundation
import Testing
@testable import Library

@Suite struct MitmCaptureStoreTests {
    @Test func loadsPublishedSnapshotsInOrderAndClearsOnlyManagedFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = MitmCaptureStore(directory: directory)
        #expect(try await store.loadRecent().isEmpty)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = "1700000000000-1700000000000000000-1.json"
        let second = "1700000000000-1700000000000000001-2.json"
        let future = "9900000000000-1700000000000000001-2.json"
        let corrupt = "1700000000001-1700000000001000000-3.json"
        let unrelated = "other.json"
        let temporary = ".1700000000001-1700000000001000000-4.tmp"
        let fixture = """
        {
          "timestamp": 1700000000000, "phase": "response", "action": "response-body",
          "rule": "sample", "url": "http://localhost/sample", "outcome": "modified", "durationMs": 0.25,
          "before": {"startLine": "HTTP/1.1 200 OK", "headers": "X-Test: a", "body": "one", "bodyState": "text"},
          "after": {"startLine": "HTTP/1.1 200 OK", "headers": "X-Test: a", "body": "two", "bodyState": "text"}
        }
        """
        for name in [first, second, unrelated, temporary] {
            try Data(fixture.utf8).write(to: directory.appending(path: name))
        }
        try Data("broken".utf8).write(to: directory.appending(path: corrupt))
        let loaded = try await store.loadRecent()
        #expect(loaded.map(\.id) == [second, first])
        let entry = try #require(loaded.first)
        #expect(entry.date == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(entry.durationMs == 0.25)
        #expect(entry.before.body == "one")
        #expect(entry.after.body == "two")

        try FileManager.default.removeItem(at: directory.appending(path: second))
        #expect(try await store.loadRecent().map(\.id) == [first])
        try Data(fixture.utf8).write(to: directory.appending(path: future))
        try await store.clear()
        #expect(try await store.loadRecent().isEmpty)
        let markerName = ".cleared-through"
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == [unrelated, temporary, markerName])
        let generation = try String(contentsOf: directory.appending(path: markerName), encoding: .utf8)
        // An old writer publishes late; a new match has an earlier wall-clock timestamp.
        let later = "1600000000000-1700000000001000001-5-\(generation).json"
        try Data(fixture.utf8).write(to: directory.appending(path: future))
        try Data(fixture.utf8).write(to: directory.appending(path: later))
        let reopened = MitmCaptureStore(directory: directory)
        #expect(try await reopened.loadRecent().map(\.id) == [later])

        try await reopened.clear()
        #expect(try await reopened.loadRecent().isEmpty)

        // A legacy timestamp marker affects only legacy files, never new matches.
        try Data("1800000000000".utf8).write(to: directory.appending(path: markerName), options: .atomic)
        let initial = "1600000000000-1700000000001000001-5-initial.json"
        for name in [first, future, initial] {
            try Data(fixture.utf8).write(to: directory.appending(path: name))
        }
        #expect(try await reopened.loadRecent().map(\.id) == [future, initial])
    }
}
