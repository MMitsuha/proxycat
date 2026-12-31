import Darwin
import Foundation
import os
import Testing
@testable import Library

@Suite final class TrafficArchiveTests {
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let first = UUID().uuidString
    private let second = UUID().uuidString
    private let start: Date
    private let calendar: Calendar

    init() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        calendar = utc
        start = try #require(utc.date(from: .init(year: 2026, month: 12, day: 1, hour: 23, minute: 59, second: 53)))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func row(_ up: Int64, _ down: Int64 = 0, id: String = "1", node: String = "Tokyo") -> CoreStatus.Row {
        .init(id: id, up: up, down: down, chains: [node, "Asia", "Streaming"],
              rule: "DOMAIN-SUFFIX", host: "Video.Private.Example.")
    }

    private func record(_ archive: inout TrafficArchive, _ second: Int, _ up: Int64, _ down: Int64 = 0,
                        rows: [CoreStatus.Row]? = nil, profile: String? = nil,
                        epoch: String = "a", force: Bool = false, timeZone: TimeZone? = nil,
                        connections: Int? = nil) throws {
        let sample = rows ?? [row(up, down)]
        let status = CoreStatus(epoch: epoch, up: 0, down: 0, upTotal: up, downTotal: down,
                                connections: Int64(connections ?? sample.count), resident: 0, available: 0, cursor: 0,
                                logs: [], profileID: profile ?? first, rows: sample)
        try archive.record(status, network: "wifi", now: start.addingTimeInterval(Double(second)),
                           force: force, timeZone: timeZone ?? calendar.timeZone)
    }

    private func load() throws -> TrafficAnalysis {
        try TrafficAnalysis.load(directory: directory, now: start.addingTimeInterval(60), calendar: calendar)
    }

    @Test func rolloverReopenResetAndConsentUseIndependentBaselines() throws {
        let old = directory.appendingPathComponent("2026-11-01.json")
        try Data("{}".utf8).write(to: old)
        var archive = TrafficArchive(directory: directory)
        try record(&archive, 0, 100)
        #expect(!FileManager.default.fileExists(atPath: old.path))
        try record(&archive, 5, 112)
        try TrafficArchive.configure(directory: directory, domains: true, reset: false)
        try record(&archive, 10, 132, profile: second)
        try record(&archive, 15, 157, profile: second, force: true)
        let history = try load()
        #expect(history.days.map(\.day) == ["2026-12-01", "2026-12-02"])
        #expect(history.hours[23].up == 12)
        #expect(history.hours[0].up == 45)
        #expect(history.entries(for: .profile).map(\.id) == [second, first])
        #expect(history.entries(for: .profile).map(\.bytes.up) == [45, 12])
        #expect(history.entries(for: .network).first?.bytes.up == 57)
        #expect(history.entries(for: .node).first?.bytes.up == 57)
        #expect(history.entries(for: .group).map(\.id) == ["Streaming"])
        #expect(history.entries(for: .rule).map(\.id) == ["DOMAIN-SUFFIX"])
        #expect(history.entries(for: .route).map(\.id) == ["proxy"])
        #expect(history.entries(for: .domain).first?.bytes.up == 25)
        #expect(history.entries(for: .domain).first?.id == "video.private.example")
        archive = TrafficArchive(directory: directory)
        try record(&archive, 20, 157)
        try record(&archive, 25, 162, force: true)
        #expect(try load().hours[0].up == 50)
        try record(&archive, 30, 166)
        try TrafficArchive.configure(directory: directory, domains: true, reset: true)
        try archive.finish()
        #expect(try load().isEmpty)
        try record(&archive, 35, 180)
        try record(&archive, 40, 187, force: true)
        #expect(try load().hours[0].up == 7)
        #expect(try load().entries(for: .domain).first?.bytes.up == 7)
    }

    @Test func movingWestAndBackPreservesBothLocalDays() throws {
        var archive = TrafficArchive(directory: directory)
        let west = try #require(TimeZone(secondsFromGMT: -3600))
        try record(&archive, 10, 100) // Dec 2, 00:00:03 UTC
        try record(&archive, 15, 112)
        try record(&archive, 20, 132, timeZone: west) // Dec 1, 23:00:13 local
        try record(&archive, 25, 157, force: true)
        let history = try load()
        #expect(history.days.map(\.day) == ["2026-12-01", "2026-12-02"])
        #expect(history.hours[23].up == 20)
        #expect(history.hours[0].up == 37)
        #expect(history.entries(for: .node).first?.bytes.up == 57)
    }

    @Test func stableRowsWithActivityOnlyInTheSecondHalfUseRealDeltas() throws {
        var archive = TrafficArchive(directory: directory)
        func sample(_ increment: Int64) -> [CoreStatus.Row] {
            (0..<1024).map {
                row(10_000 + ($0 < 512 ? 0 : increment), id: String($0), node: $0 < 512 ? "Idle" : "Active")
            }
        }
        try record(&archive, 10, 0, rows: sample(0))
        try record(&archive, 15, 2000, rows: sample(2))
        try record(&archive, 20, 4000, rows: sample(3), force: true)
        let history = try load()
        #expect(history.entries(for: .node).map(\.id) == ["Active"])
        #expect(history.entries(for: .node).first?.bytes.up == 1536)
        #expect(history.entries(for: .network).first?.bytes.up == 4000)
    }

    @Test func oversubscribedSamplesRotateWithoutCreditingSkippedIntervals() throws {
        var archive = TrafficArchive(directory: directory)
        // The idle third tick must not reset the next sampling position.
        for (tick, increment) in [0, 1, 1, 2].enumerated() {
            let rows = (0..<1024).map {
                row(50_000 + Int64(increment), id: String($0), node: $0 < 512 ? "First" : "Second")
            }
            try record(&archive, 10 + tick * 5, Int64(increment * 1024), rows: rows, force: true)
        }
        let nodes = try load().entries(for: .node)
        #expect(nodes.map(\.id) == ["First", "Second"])
        #expect(nodes.map(\.bytes.up) == [512, 512])
    }

    @Test func rotatingPartialWindowsNeverCreditUnseenLifetimeCounters() throws {
        var archive = TrafficArchive(directory: directory)
        let older = row(9_000, id: "older")
        let reappearing = row(50_000, id: "reappearing")
        try record(&archive, 10, 100, rows: [older, reappearing], connections: 3)
        try record(&archive, 15, 200, rows: [older, row(80_000, id: "later")], connections: 3)
        try record(&archive, 20, 300, rows: [older, reappearing], connections: 3)
        try record(&archive, 25, 400, rows: [older, row(50_007, id: "reappearing")], force: true, connections: 3)
        let history = try load()
        #expect(history.entries(for: .node).first?.bytes.up == 7)
        #expect(history.entries(for: .network).first?.bytes.up == 300)
    }

    @Test func coreRouteClassifiesCustomAdaptersAndKeepsNamedRuleSets() throws {
        let json = """
        [
          {"id":"a","up":7,"down":0,"chains":["Local"],"rule":"RULE-SET (Media)","host":"","route":"direct"},
          {"id":"b","up":8,"down":0,"chains":["Blocked"],"rule":"MATCH","host":"","route":"reject"},
          {"id":"c","up":9,"down":0,"chains":["Remote"],"rule":"MATCH","host":"","route":null},
          {"id":"d","up":1,"down":0,"chains":["DIRECT"],"rule":"MATCH","host":""}
        ]
        """
        let rows = try JSONDecoder().decode([CoreStatus.Row].self, from: Data(json.utf8))
        var archive = TrafficArchive(directory: directory)
        try record(&archive, 10, 0, rows: [])
        try record(&archive, 15, 25, rows: rows, force: true)
        let history = try load()
        let routes = Dictionary(uniqueKeysWithValues: history.entries(for: .route).map { ($0.id, $0.bytes.up) })
        #expect(routes == ["direct": 8, "reject": 8, "proxy": 9])
        #expect(history.entries(for: .rule).first { $0.id == "RULE-SET (Media)" }?.bytes.up == 7)
    }

    @Test func optOutRedactsDiskPendingWritesAndCSV() throws {
        var archive = TrafficArchive(directory: directory)
        try TrafficArchive.configure(directory: directory, domains: true, reset: false)
        try record(&archive, 0, 0)
        try record(&archive, 5, 10)
        try record(&archive, 6, 20)
        try TrafficArchive.configure(directory: directory, domains: false, reset: false)
        try TrafficArchive.configure(directory: directory, domains: true, reset: false)
        try archive.finish()
        let file = directory.appendingPathComponent("2026-12-01.json")
        #expect(try !String(contentsOf: file, encoding: .utf8).contains("private.example"))
        let history = try load()
        #expect(history.entries(for: .node).first?.bytes.up == 20)
        #expect(history.entries(for: .domain).isEmpty)
        #expect(!String(decoding: history.csv(daily: [], includeDomains: true), as: UTF8.self).contains("private.example"))
    }

    @Test func duplicateMissingAndResetConnectionsNeverInflateTotals() throws {
        var archive = TrafficArchive(directory: directory)
        try record(&archive, 0, 300, 400, rows: [row(200, 300)])
        try record(&archive, 5, 400, 500, rows: [row(245, 355), row(245, 355)])
        try record(&archive, 10, 410, 510, rows: [])
        try record(&archive, 15, 420, 520, rows: [row(245, 480)])
        try record(&archive, 20, 425, 10, rows: [row(245, 5)])
        try record(&archive, 25, 900, 900, epoch: "new", force: true)
        let history = try load()
        #expect(history.entries(for: .node).first?.bytes == TrafficAmount(up: 45, down: 60))
        #expect(history.entries(for: .network).first?.bytes == TrafficAmount(up: 125, down: 130))
        #expect(history.entries(for: .domain).isEmpty)
    }

    @Test func connectionBudgetIsProportionalAndOverflowGoesToOther() throws {
        var archive = TrafficArchive(directory: directory)
        try record(&archive, 0, 0, rows: [])
        try record(&archive, 5, 20, 30, rows: [row(20, 40, node: "DIRECT"), row(60, 20, id: "2")])
        let history = try load()
        #expect(history.entries(for: .route).first { $0.id == "direct" }?.bytes == TrafficAmount(up: 5, down: 20))
        #expect(history.entries(for: .route).first { $0.id == "proxy" }?.bytes == TrafficAmount(up: 15, down: 10))
        let rows = (0..<1024).map { row(1, id: "new\($0)", node: "N\($0)") }
        try record(&archive, 10, 1044, 30, rows: rows)
        try record(&archive, 15, 2068, 30, rows: Array(rows.suffix(512)), force: true)
        let today = try load().filtered(to: "2026-12-02"..."2026-12-02")
        #expect(today.entries(for: .node).count == 129)
        #expect(today.entries(for: .node).first { $0.id.isEmpty }?.bytes.up == 384)
        #expect(today.entries(for: .network).first?.bytes.up == 2048)
        #expect(today.entries(for: .route).first?.bytes.up == 512)
    }

    @Test(arguments: ["10.0.0.1", "fe80::1", "https://user:pw@example.com", "a/b", "", "a b"])
    func invalidDomainsAreNeverArchived(_ value: String) {
        #expect(TrafficSampler.domain(value) == nil)
    }

    @Test func lockFileSetsCloseOnExecAndRespectsExpiration() throws {
        let fd = try TrafficArchive.openLockFile(in: directory)
        defer { Darwin.close(fd) }
        let flags = fcntl(fd, F_GETFD)
        #expect(flags >= 0)
        #expect((flags & FD_CLOEXEC) != 0)

        // Hold the lock from another descriptor so `locked` experiences contention.
        #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
        defer { flock(fd, LOCK_UN) }

        // Non-retrying tick fails immediately with EWOULDBLOCK.
        do {
            try TrafficArchive.locked(directory, retry: false) {
                Issue.record("Should not enter critical section while lock is held")
            }
            Issue.record("Expected EWOULDBLOCK")
        } catch let error as POSIXError {
            #expect(error.code == .EWOULDBLOCK)
        }

        // Retrying lock aborts promptly with CancellationError when activity expires.
        let expired = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
            expired.withLock { $0 = true }
        }
        let started = ContinuousClock.now
        do {
            try TrafficArchive.locked(directory, retry: true, isExpired: { expired.withLock { $0 } }) {
                Issue.record("Should not enter critical section after expiration")
            }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}
        #expect(ContinuousClock.now - started < .milliseconds(200))
    }

    @Test func expiringActivityGateHandlesNormalImmediateAndRaceExpiration() throws {
        // Normal path: body runs while activity stays alive, and activity finishes after body returns.
        let activityFinished = DispatchSemaphore(value: 0)
        var bodyRan = false
        let normalGate = ExpiringActivityGate()
        try normalGate.run(using: { handler in
            DispatchQueue.global().async {
                handler(false)
                activityFinished.signal()
            }
        }) {
            #expect(activityFinished.wait(timeout: .now()) == .timedOut)
            bodyRan = true
        }
        #expect(bodyRan)
        #expect(activityFinished.wait(timeout: .now() + .seconds(2)) == .success)

        // Immediate expiration: OS denies activity with expired == true; body never runs.
        let deniedGate = ExpiringActivityGate()
        do {
            try deniedGate.run(using: { handler in
                DispatchQueue.global().async {
                    handler(true)
                }
            }) {
                Issue.record("Body must not execute when activity starts expired")
            }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}

        // Expiration racing right after begin: onExpire fires and background activity still unblocks.
        let raceFinished = DispatchSemaphore(value: 0)
        let expiredCallbackFired = OSAllocatedUnfairLock(initialState: false)
        let raceGate = ExpiringActivityGate()
        do {
            try raceGate.run(using: { handler in
                DispatchQueue.global().async {
                    // Signal expired on another thread right as begin runs.
                    let beganLock = DispatchSemaphore(value: 0)
                    DispatchQueue.global().async {
                        handler(false)
                        raceFinished.signal()
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(5)) {
                        handler(true)
                        beganLock.signal()
                    }
                    _ = beganLock.wait(timeout: .now() + .seconds(1))
                }
            }, onExpire: {
                expiredCallbackFired.withLock { $0 = true }
            }) {
                // If body entered before expiry, wait briefly for expiration flag to flip.
                let limit = ContinuousClock.now + .milliseconds(200)
                while !raceGate.isExpired, ContinuousClock.now < limit {
                    usleep(1_000)
                }
                if raceGate.isExpired {
                    throw CancellationError()
                }
            }
            Issue.record("Expected CancellationError")
        } catch is CancellationError {}
        #expect(raceFinished.wait(timeout: .now() + .seconds(2)) == .success)
        #expect(expiredCallbackFired.withLock { $0 })
    }
}
