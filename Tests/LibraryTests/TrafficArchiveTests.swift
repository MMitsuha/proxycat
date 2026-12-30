import Foundation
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
                        epoch: String = "a", force: Bool = false) throws {
        let sample = rows ?? [row(up, down)]
        let status = CoreStatus(epoch: epoch, up: 0, down: 0, upTotal: up, downTotal: down,
                                connections: Int64(sample.count), resident: 0, available: 0, cursor: 0,
                                logs: [], profileID: profile ?? first, rows: sample)
        try archive.record(status, network: "wifi", now: start.addingTimeInterval(Double(second)),
                           force: force, timeZone: calendar.timeZone)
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
}
