import Foundation
import Testing
@testable import Library

@Suite struct TrafficAnalysisTests {
    private let amount = TrafficAmount(up: 5, down: 7)

    private func day(_ key: String, node: String = "Node") -> TrafficAnalysis.Day {
        var hours = Array(repeating: TrafficAmount(), count: 24)
        hours[12] = amount
        return .init(day: key, generation: "a", consent: "b", hours: hours, breakdown: [
            "node": [node: amount],
            "domain": ["private.example": amount],
            "profile": ["id": amount],
        ])
    }

    @Test func rangeIsInclusiveAndEachHourAggregatesOnlySelectedDays() {
        let history = TrafficAnalysis(
            days: [day("2026-11-29"), day("2026-11-30"), day("2026-12-01"), day("2026-12-02")],
            domainsEnabled: true
        )
        let selected = history.filtered(to: "2026-11-30"..."2026-12-01")
        #expect(selected.hours.count == 24)
        #expect(selected.hours[12].total == 24)
        #expect(selected.hours[13].total == 0)
        #expect(selected.entries(for: .node).first?.bytes == TrafficAmount(up: 10, down: 14))
        #expect(selected.entries(for: .route).isEmpty)
        #expect(history.filtered(to: "2026-12-01"..."2026-12-01").hours[12].total == 12)
    }

    @Test func csvRequiresSeparateDomainConsentAndQuotesFormulaLikeLabels() {
        let row = day("2026-02-01", node: "  =TEST(\"a\",1)\nTokyo")
        let data = TrafficAnalysis(days: [row], domainsEnabled: true)
        let csv = String(decoding: data.csv(
            daily: [.init(day: row.day, up: 60, down: 100)], profileNames: ["id": "Example"]
        ), as: UTF8.self)
        #expect(csv.contains("\"2026-02-01\",daily,\"\",60,100\r\n"))
        #expect(csv.contains(",hour,\"12:00\",5,7"))
        #expect(csv.contains(",profile,\"Example\",5,7"))
        #expect(csv.contains(",node,\"'  =TEST(\"\"a\"\",1)\nTokyo\",5,7"))
        #expect(!csv.contains("private.example"))
        #expect(String(decoding: data.csv(daily: [], includeDomains: true), as: UTF8.self).contains("private.example"))
        let disabled = TrafficAnalysis(days: [row], domainsEnabled: false)
        #expect(disabled.entries(for: .domain).isEmpty)
        #expect(!String(decoding: disabled.csv(daily: [], includeDomains: true), as: UTF8.self).contains("private.example"))
    }

    @Test func archiveHonorsPolicyRetentionAndMalformedDays() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 1)))
        let hours = Array(repeating: ["up": 2, "down": 5], count: 24)
        let rows = ["domain": ["sample.example": ["up": 2, "down": 5]], "node": ["Sample": ["up": 2, "down": 5]]]
        for (key, generation) in [("2026-11-01", "live"), ("2026-11-02", "live"), ("2026-11-10", "retired"), ("2026-12-01", "live")] {
            let raw: [String: Any] = ["day": key, "generation": generation, "consent": "ok", "hours": hours, "breakdown": rows]
            try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent(key + ".json"))
        }
        try Data("invalid".utf8).write(to: directory.appendingPathComponent("2026-11-15.json"))
        func load(_ consent: String) throws -> TrafficAnalysis {
            try JSONEncoder().encode(["generation": "live", "consent": consent])
                .write(to: directory.appendingPathComponent("policy.json"))
            return try TrafficAnalysis.load(directory: directory, now: now, calendar: calendar)
        }
        let off = try load("")
        #expect(!off.domainsEnabled)
        #expect(off.days.map(\.day) == ["2026-11-02", "2026-12-01"])
        #expect(off.days.allSatisfy { $0.breakdown["domain"] == nil })
        #expect(off.entries(for: .node).first?.bytes.total == 14)
        let stale = try load("new")
        #expect(stale.domainsEnabled)
        #expect(stale.entries(for: .domain).isEmpty)
        #expect(try load("ok").entries(for: .domain).first?.bytes.total == 14)
    }

    @Test func archiveKeepsGregorianDayKeysForNonGregorianCalendars() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(utc.date(from: DateComponents(year: 2019, month: 5, day: 1, hour: 12)))
        let hours = Array(repeating: ["up": 1, "down": 2], count: 24)
        try JSONEncoder().encode(["generation": "live", "consent": ""])
            .write(to: directory.appendingPathComponent("policy.json"))
        for key in ["2019-04-30", "2019-05-01"] {
            let raw: [String: Any] = ["day": key, "generation": "live", "consent": "", "hours": hours, "breakdown": [:]]
            try JSONSerialization.data(withJSONObject: raw).write(to: directory.appendingPathComponent(key + ".json"))
        }

        for identifier in [Calendar.Identifier.japanese, .buddhist, .chinese, .hebrew] {
            var calendar = Calendar(identifier: identifier)
            calendar.timeZone = utc.timeZone
            let loaded = try TrafficAnalysis.load(directory: directory, now: now, calendar: calendar)
            #expect(loaded.days.map(\.day) == ["2019-04-30", "2019-05-01"])
            let startKey = DailyUsage.dayKey(for: now.addingTimeInterval(-86_400), calendar: calendar)
            let endKey = DailyUsage.dayKey(for: now, calendar: calendar)
            #expect(loaded.filtered(to: startKey...endKey).days.map(\.day) == ["2019-04-30", "2019-05-01"])
        }
    }
}
