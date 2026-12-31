import Foundation
import Testing
@testable import Library

@Suite struct DailyUsageTests {
    // MARK: - dayKey

    @Test func dayKeyFormat() {
        var components = DateComponents()
        components.year = 2026
        components.month = 5
        components.day = 3
        let cal = Calendar(identifier: .gregorian)
        let date = cal.date(from: components)!

        #expect(DailyUsage.dayKey(for: date, calendar: cal) == "2026-05-03")
    }

    @Test func dayKeyPadsSingleDigits() {
        var components = DateComponents()
        components.year = 2026
        components.month = 1
        components.day = 7
        let cal = Calendar(identifier: .gregorian)
        let date = cal.date(from: components)!

        #expect(DailyUsage.dayKey(for: date, calendar: cal) == "2026-01-07")
    }

    @Test func dayKeyEnforcesGregorianAcrossNonGregorianCalendars() throws {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))

        // Japanese Imperial era boundary: Heisei 31 (2019-04-30) -> Reiwa 1 (2019-05-01).
        let heiseiEnd = try #require(utc.date(from: DateComponents(year: 2019, month: 4, day: 30, hour: 12)))
        let reiwaStart = try #require(utc.date(from: DateComponents(year: 2019, month: 5, day: 1, hour: 12)))
        var japanese = Calendar(identifier: .japanese)
        japanese.timeZone = utc.timeZone
        #expect(DailyUsage.dayKey(for: heiseiEnd, calendar: japanese) == "2019-04-30")
        #expect(DailyUsage.dayKey(for: reiwaStart, calendar: japanese) == "2019-05-01")
        #expect(DailyUsage.dayKey(for: heiseiEnd, calendar: japanese) < DailyUsage.dayKey(for: reiwaStart, calendar: japanese))

        // Buddhist calendar (year +543).
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = utc.timeZone
        let sample = try #require(utc.date(from: DateComponents(year: 2026, month: 5, day: 3, hour: 12)))
        #expect(DailyUsage.dayKey(for: sample, calendar: buddhist) == "2026-05-03")

        // Chinese calendar leap month 2 in 2023: regular 2nd month vs leap 2nd month must not collide.
        var chinese = Calendar(identifier: .chinese)
        chinese.timeZone = utc.timeZone
        let chineseRegular = try #require(utc.date(from: DateComponents(year: 2023, month: 3, day: 15, hour: 12)))
        let chineseLeap = try #require(utc.date(from: DateComponents(year: 2023, month: 4, day: 14, hour: 12)))
        #expect(DailyUsage.dayKey(for: chineseRegular, calendar: chinese) == "2023-03-15")
        #expect(DailyUsage.dayKey(for: chineseLeap, calendar: chinese) == "2023-04-14")

        // Hebrew calendar leap year Adar I vs Adar II in 2024.
        var hebrew = Calendar(identifier: .hebrew)
        hebrew.timeZone = utc.timeZone
        let adarI = try #require(utc.date(from: DateComponents(year: 2024, month: 3, day: 1, hour: 12)))
        let adarII = try #require(utc.date(from: DateComponents(year: 2024, month: 4, day: 1, hour: 12)))
        #expect(DailyUsage.dayKey(for: adarI, calendar: hebrew) == "2024-03-01")
        #expect(DailyUsage.dayKey(for: adarII, calendar: hebrew) == "2024-04-01")

        // Time zone from the supplied calendar must still be honored.
        let instant = try #require(utc.date(from: DateComponents(year: 2026, month: 5, day: 3, hour: 20)))
        var tokyo = Calendar(identifier: .japanese)
        tokyo.timeZone = try #require(TimeZone(secondsFromGMT: 9 * 3600))
        #expect(DailyUsage.dayKey(for: instant, calendar: japanese) == "2026-05-03")
        #expect(DailyUsage.dayKey(for: instant, calendar: tokyo) == "2026-05-04")

        // Window filtering remains Gregorian even with non-Gregorian calendars.
        let entries = [
            DailyUsageEntry(day: "2019-04-30", up: 10, down: 20),
            DailyUsageEntry(day: "2019-05-01", up: 30, down: 40),
        ]
        #expect(DailyUsage.entriesInWindow(entries, days: 2, endingAt: reiwaStart, calendar: japanese).map(\.day) == ["2019-04-30", "2019-05-01"])
    }

    // MARK: - delta

    @Test func deltaFirstSampleSeedsBaselineWithoutCrediting() {
        let d = DailyUsage.delta(previousUp: nil, previousDown: nil, nextUp: 5_000, nextDown: 10_000)
        #expect(d.up == 0)
        #expect(d.down == 0)
    }

    @Test func deltaMonotonicallyIncreasingTotals() {
        let d = DailyUsage.delta(previousUp: 1_000, previousDown: 2_000, nextUp: 1_500, nextDown: 2_750)
        #expect(d.up == 500)
        #expect(d.down == 750)
    }

    @Test func deltaTreatsCounterResetAsFreshSession() {
        // Extension restarted: cumulative dropped below the previous
        // value. Persisted-counter logic must treat the new totals as
        // bytes the user just transferred since the reset.
        let d = DailyUsage.delta(previousUp: 10_000_000, previousDown: 50_000_000, nextUp: 1_500, nextDown: 4_000)
        #expect(d.up == 1_500)
        #expect(d.down == 4_000)
    }

    @Test func deltaPartialResetIsTreatedAsReset() {
        // Defensive: if only one direction's total drops, still treat
        // the whole sample as a reset rather than crediting one but
        // not the other.
        let d = DailyUsage.delta(previousUp: 100, previousDown: 200, nextUp: 90, nextDown: 250)
        #expect(d.up == 90)
        #expect(d.down == 250)
    }

    // MARK: - merge

    @Test func mergeAppendsNewDay() {
        let merged = DailyUsage.merge(
            entries: [],
            addingDayKey: "2026-05-03",
            up: 100,
            down: 200
        )
        #expect(merged.count == 1)
        #expect(merged[0].day == "2026-05-03")
        #expect(merged[0].up == 100)
        #expect(merged[0].down == 200)
    }

    @Test func mergeAccumulatesIntoExistingDay() {
        let initial = [DailyUsageEntry(day: "2026-05-03", up: 100, down: 200)]
        let merged = DailyUsage.merge(
            entries: initial,
            addingDayKey: "2026-05-03",
            up: 50,
            down: 25
        )
        #expect(merged.count == 1)
        #expect(merged[0].up == 150)
        #expect(merged[0].down == 225)
    }

    @Test func mergeKeepsEntriesSortedAscending() {
        let initial = [
            DailyUsageEntry(day: "2026-05-01", up: 10, down: 20),
            DailyUsageEntry(day: "2026-05-04", up: 10, down: 20),
        ]
        let merged = DailyUsage.merge(
            entries: initial,
            addingDayKey: "2026-05-02",
            up: 5,
            down: 5
        )
        #expect(merged.map(\.day) == ["2026-05-01", "2026-05-02", "2026-05-04"])
    }

    @Test func mergeDropsEntriesBeyondRetentionWindow() {
        var seed: [DailyUsageEntry] = []
        for i in 1 ... 5 {
            seed.append(DailyUsageEntry(day: String(format: "2026-05-%02d", i), up: 1, down: 1))
        }
        let merged = DailyUsage.merge(
            entries: seed,
            addingDayKey: "2026-05-06",
            up: 1,
            down: 1,
            retentionDays: 3
        )
        #expect(merged.count == 3)
        #expect(merged.map(\.day) == ["2026-05-04", "2026-05-05", "2026-05-06"])
    }

    // MARK: - entriesInWindow

    @Test func entriesInWindowReturnsOnlyWithinDays() {
        let entries = [
            DailyUsageEntry(day: "2026-04-25", up: 1, down: 1),
            DailyUsageEntry(day: "2026-04-30", up: 2, down: 2),
            DailyUsageEntry(day: "2026-05-01", up: 3, down: 3),
            DailyUsageEntry(day: "2026-05-03", up: 4, down: 4),
        ]
        var components = DateComponents()
        components.year = 2026
        components.month = 5
        components.day = 3
        let cal = Calendar(identifier: .gregorian)
        let endDate = cal.date(from: components)!

        // 7-day window ending 2026-05-03 = 2026-04-27..2026-05-03.
        // 2026-04-25 must NOT appear in the result.
        let windowed = DailyUsage.entriesInWindow(entries, days: 7, endingAt: endDate, calendar: cal)
        #expect(windowed.map(\.day) == ["2026-04-30", "2026-05-01", "2026-05-03"])
    }

    @Test func entriesInWindowExcludesSparseOldEntry() {
        // Regression: previous bucketedEntries used suffix-by-count. With
        // only two recorded days but a 7-day picker, the January entry
        // would have leaked into the summary.
        let entries = [
            DailyUsageEntry(day: "2026-01-15", up: 1_000_000_000, down: 0),
            DailyUsageEntry(day: "2026-05-03", up: 100, down: 0),
        ]
        var components = DateComponents()
        components.year = 2026
        components.month = 5
        components.day = 3
        let cal = Calendar(identifier: .gregorian)
        let endDate = cal.date(from: components)!

        let windowed = DailyUsage.entriesInWindow(entries, days: 7, endingAt: endDate, calendar: cal)
        #expect(windowed.map(\.day) == ["2026-05-03"])
    }

    @Test func entriesInWindowIncludesEndingDay() {
        let entries = [DailyUsageEntry(day: "2026-05-03", up: 1, down: 1)]
        var components = DateComponents()
        components.year = 2026
        components.month = 5
        components.day = 3
        let cal = Calendar(identifier: .gregorian)
        let endDate = cal.date(from: components)!
        let windowed = DailyUsage.entriesInWindow(entries, days: 1, endingAt: endDate, calendar: cal)
        #expect(windowed.count == 1)
    }

    @Test func entriesInWindowZeroDaysReturnsEmpty() {
        let entries = [DailyUsageEntry(day: "2026-05-03", up: 1, down: 1)]
        #expect(DailyUsage.entriesInWindow(entries, days: 0).isEmpty)
    }

    @MainActor @Test func malformedFrameDoesNotMoveBaselineAcrossMidnight() throws {
        let store = DailyUsageStore(loadingFrom: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path)
        let before = Date(timeIntervalSince1970: 86_399)
        let after = before.addingTimeInterval(2)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        func record(_ up: Int64, _ down: Int64, _ date: Date) {
            store.record(snapshot: .init(up: 0, down: 0, upTotal: up, downTotal: down, connections: 0), at: date, calendar: calendar)
        }

        record(100, 200, before)
        record(105, 210, before)
        record(-1, 250, after)
        record(115, 230, after)
        #expect(store.entries == [
            .init(day: "1970-01-01", up: 5, down: 10),
            .init(day: "1970-01-02", up: 10, down: 20),
        ])
    }

    @MainActor @Test func disconnectAndIdleFramesPreserveTheUsageBaseline() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let initial = DailyUsageLog(entries: [], lastObservedUpTotal: 100, lastObservedDownTotal: 200)
        try JSONFileStore.save(initial, to: file.path)
        let store = DailyUsageStore(loadingFrom: file.path)
        let client = CommandClient()
        let coordinator = TrafficCoordinator(commandClient: client, usageStore: store)
        coordinator.start()
        defer { withExtendedLifetime(coordinator) {} }

        let sample = TrafficSnapshot(up: 0, down: 0, upTotal: 110, downTotal: 220, connections: 0)
        client.receiveTraffic(sample, at: .now)
        client.disconnect()
        #expect(client.traffic == .zero)
        client.receiveTraffic(sample, at: .now)
        #expect(store.entries.first?.up == 10)
        #expect(store.entries.first?.down == 20)

        // A real zero status from the core does start a fresh baseline.
        client.receiveTraffic(.zero, at: .now)
        client.receiveTraffic(sample, at: .now)
        #expect(store.entries.first?.up == 120)
        #expect(store.entries.first?.down == 240)
    }

    @MainActor @Test func restartDuringSuspensionCountsTheNewProcessEvenWhenTotalsMatch() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let saved = DailyUsageLog(entries: [], lastObservedUpTotal: 40, lastObservedDownTotal: 80, counterEpoch: "old")
        try JSONFileStore.save(saved, to: url.path)
        let store = DailyUsageStore(loadingFrom: url.path)
        let sample = TrafficSnapshot(up: 0, down: 0, upTotal: 40, downTotal: 80, connections: 0, counterEpoch: "new")
        store.record(snapshot: sample)
        store.record(snapshot: sample)
        #expect(store.entries.first?.up == 40)
        #expect(store.entries.first?.down == 80)
    }

    @Test func trafficSumsStayRepresentableAcrossCounterResets() {
        let entries = DailyUsage.merge(
            entries: [.init(day: "2026-05-03", up: Int64.max - 2, down: 10)],
            addingDayKey: "2026-05-03", up: 4, down: 3
        )
        #expect(entries.first?.up == Int64.max)
        #expect(entries.first?.down == 13)
        #expect(entries.first?.total == Int64.max)
    }

    // MARK: - DailyUsageLog round-trip

    @Test func logCodableRoundTrip() throws {
        let log = DailyUsageLog(
            entries: [
                DailyUsageEntry(day: "2026-05-01", up: 10, down: 20),
                DailyUsageEntry(day: "2026-05-02", up: 30, down: 40),
            ],
            lastObservedUpTotal: 100,
            lastObservedDownTotal: 200
        )
        let data = try JSONEncoder().encode(log)
        let decoded = try JSONDecoder().decode(DailyUsageLog.self, from: data)
        #expect(decoded == log)
    }

    @Test func emptyLogIsTrulyEmpty() {
        let e = DailyUsageLog.empty
        #expect(e.entries.isEmpty)
        #expect(e.lastObservedUpTotal == nil)
        #expect(e.lastObservedDownTotal == nil)
    }

    // MARK: - DailyUsageEntry helpers

    @Test func totalIsSumOfUpAndDown() {
        let e = DailyUsageEntry(day: "2026-05-03", up: 100, down: 250)
        #expect(e.total == 350)
    }
}
