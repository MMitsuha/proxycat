import Foundation
import Testing
@testable import Library

@Suite struct WidgetStateTests {
    private func makeSnapshot(
        state: WidgetVPNState = .connected,
        updatedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) -> WidgetStateSnapshot {
        WidgetStateSnapshot(
            state: state,
            profileName: "Test Profile",
            downloadSpeed: 1_048_576,
            uploadSpeed: 512,
            connections: 7,
            todayUp: 100,
            todayDown: 200,
            sessionUpTotal: 300,
            sessionDownTotal: 400,
            updatedAt: updatedAt
        )
    }

    @Test func snapshotSurvivesARoundTrip() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-state-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }

        let snapshot = makeSnapshot()
        try WidgetState.save(snapshot, to: url)
        let loaded = WidgetState.load(from: url)
        #expect(loaded == snapshot)
        #expect(loaded?.todayTotal == 300)
        #expect(loaded?.sessionTotal == 700)
    }

    @Test func loadReturnsNilForAMissingFile() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-state-missing-\(UUID().uuidString).json")
        #expect(WidgetState.load(from: url) == nil)
    }

    @Test func loadReturnsNilForCorruptData() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("widget-state-corrupt-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not json".utf8).write(to: url)
        #expect(WidgetState.load(from: url) == nil)
    }

    @Test func emptySnapshotIsDisconnectedAndNotLive() {
        let empty = WidgetStateSnapshot.empty
        #expect(empty.state == .disconnected)
        #expect(empty.profileName.isEmpty)
        #expect(!empty.isLive)
        #expect(empty.isStale())
    }

    @Test func livenessRequiresAFreshConnectedSnapshot() {
        let now = Date()
        #expect(makeSnapshot(updatedAt: now).isLive)
        #expect(!makeSnapshot(state: .disconnected, updatedAt: now).isLive)
        #expect(!makeSnapshot(state: .connecting, updatedAt: now).isLive)
        let stale = now.addingTimeInterval(-WidgetStateSnapshot.staleTolerance - 1)
        #expect(makeSnapshot(updatedAt: stale).isStale(now: now))
        #expect(!makeSnapshot(updatedAt: stale.addingTimeInterval(1)).isStale(now: now))
    }

    @Test func headlessToggleHasItsOwnGracePeriod() throws {
        var snapshot = makeSnapshot(state: .disconnected)
        let tap = snapshot.updatedAt.addingTimeInterval(600)
        snapshot.recordState(.connecting, at: tap)
        let saved = try JSONEncoder().encode(snapshot)
        let loaded = try JSONDecoder().decode(WidgetStateSnapshot.self, from: saved)
        #expect(loaded.isStale(now: tap))
        #expect(loaded.hasRecentTransition(now: tap.addingTimeInterval(59)))
        #expect(!loaded.hasRecentTransition(now: tap.addingTimeInterval(61)))
    }

    @Test func legacyTransitionUsesSnapshotTime() throws {
        let original = makeSnapshot(state: .disconnecting)
        let data = try JSONEncoder().encode(original)
        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json.removeValue(forKey: "stateChangedAt")
        let legacy = try JSONDecoder().decode(WidgetStateSnapshot.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.hasRecentTransition(now: original.updatedAt))
        #expect(!legacy.hasRecentTransition(now: original.updatedAt.addingTimeInterval(61)))
    }

    @Test func completedTransitionImmediatelyOffersTheOppositeAction() {
        let now = Date()
        var starting = makeSnapshot(state: .connecting, updatedAt: now)
        starting.reconcile(activity: .running(since: now), now: now)
        #expect(starting.state == .connected)
        #expect(starting.state.isActive)

        var stopping = makeSnapshot(state: .disconnecting, updatedAt: now)
        stopping.reconcile(activity: .stopped, now: now)
        #expect(stopping.state == .disconnected)
        #expect(!stopping.state.isActive)
        #expect(stopping.connections == 0)
    }

    @Test func unfinishedTransitionsKeepTheirOriginalDeadline() {
        let tap = Date()
        let deadline = tap.addingTimeInterval(60)
        var starting = makeSnapshot(state: .connecting, updatedAt: tap)
        starting.reconcile(activity: .stopped, now: tap)
        #expect(starting.state == .connecting)
        #expect(starting.transitionDeadline == deadline)
        starting.reconcile(activity: .stopped, now: deadline)
        #expect(starting.state == .disconnected)

        let running = TunnelActivity.Status.running(since: tap.addingTimeInterval(-10))
        var stopping = makeSnapshot(state: .disconnecting, updatedAt: tap)
        stopping.reconcile(activity: running, now: tap)
        #expect(stopping.state == .disconnecting)
        stopping.reconcile(activity: running, now: deadline)
        #expect(stopping.state == .connected)
    }

    @Test func backgroundReconnectDiscardsOnlyPreviousSessionMetrics() {
        let start = Date()
        let running = TunnelActivity.Status.running(since: start)
        // The app slept through the entire reconnect, so even the old
        // connected state agrees with the lock and the old sample is fresh.
        var cached = makeSnapshot(updatedAt: start.addingTimeInterval(-1))
        cached.recordState(.connected, at: start)
        cached.reconcile(activity: running, now: start)
        #expect(cached.state == .connected)
        #expect(!cached.isLive)
        #expect(cached.downloadSpeed == 0 && cached.uploadSpeed == 0)
        #expect(cached.connections == 0 && cached.sessionTotal == 0)
        #expect(cached.todayTotal == 300 && cached.profileName == "Test Profile")

        var sampled = makeSnapshot(updatedAt: start)
        sampled.reconcile(activity: running, now: start)
        #expect(sampled.isLive && sampled.connections == 7 && sampled.sessionTotal == 700)
    }

    @Test func byteTotalsClampNegatives() {
        #expect(WidgetStateSnapshot.addBytes(-5, 3) == 3)
        #expect(WidgetStateSnapshot.addBytes(Int64.max, 1) == Int64.max)
        let snapshot = makeSnapshot()
        #expect(snapshot.todayTotal == 300)
    }

    @Test func onlyDisconnectedIsInactive() {
        #expect(!WidgetVPNState.disconnected.isActive)
        #expect(WidgetVPNState.connecting.isActive)
        #expect(WidgetVPNState.connected.isActive)
        #expect(WidgetVPNState.disconnecting.isActive)
    }

    /// The widget extension compiles its own copy of the day-key
    /// formatter; both copies must agree or the rollover gate would
    /// compare different key spaces.
    @Test func widgetDayKeyMatchesDailyUsage() {
        let date = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T04:00:00Z
        #expect(WidgetStateSnapshot.dayKey(for: date) == DailyUsage.dayKey(for: date))
    }

    @Test func isLiveEvaluatesAgainstEntryDate() {
        let updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = makeSnapshot(state: .connected, updatedAt: updatedAt)
        #expect(snapshot.isLive(at: updatedAt))
        #expect(snapshot.isLive(at: updatedAt.addingTimeInterval(WidgetStateSnapshot.staleTolerance)))
        #expect(!snapshot.isLive(at: updatedAt.addingTimeInterval(WidgetStateSnapshot.staleTolerance + 1)))
        #expect(!makeSnapshot(state: .disconnected, updatedAt: updatedAt).isLive(at: updatedAt))
    }

    @Test func timelineEmitsStaleAndMidnightEntriesForConnectedSnapshot() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 12, minute: 0, second: 0)))
        let updatedAt = now.addingTimeInterval(-10)
        let snapshot = WidgetStateSnapshot(
            state: .connected,
            profileName: "Test Profile",
            downloadSpeed: 1_048_576,
            uploadSpeed: 512,
            connections: 7,
            todayUp: 100,
            todayDown: 200,
            sessionUpTotal: 300,
            sessionDownTotal: 400,
            day: WidgetStateSnapshot.dayKey(for: now, calendar: calendar),
            stateChangedAt: updatedAt,
            updatedAt: updatedAt
        )

        let entries = snapshot.timelineEntries(
            at: now,
            activity: .running(since: updatedAt.addingTimeInterval(-60)),
            calendar: calendar
        )
        let expectedStaleAt = updatedAt.addingTimeInterval(WidgetStateSnapshot.staleTolerance + 1)
        let expectedMidnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 16, hour: 0, minute: 0, second: 0)))

        #expect(entries.map(\.date) == [now, expectedStaleAt, expectedMidnight])
        #expect(entries[0].snapshot.isLive(at: entries[0].date))
        #expect(entries[0].snapshot.todayTotal == 300)
        #expect(!entries[1].snapshot.isLive(at: entries[1].date))
        #expect(entries[1].snapshot.todayTotal == 300)
        #expect(!entries[2].snapshot.isLive(at: entries[2].date))
        #expect(entries[2].snapshot.todayUp == 0 && entries[2].snapshot.todayDown == 0)
    }

    @Test func timelineEmitsTransitionSettlementStaleAndMidnightInChronologicalOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 23, minute: 58, second: 0)))
        let startedAt = now.addingTimeInterval(-600)
        let updatedAt = now.addingTimeInterval(-20)
        let stateChangedAt = now.addingTimeInterval(-5)

        // Disconnecting while the pipe is still running settles back to connected
        // at transitionDeadline (23:58:55), zeroes daily totals at midnight (00:00:00),
        // then becomes stale at updatedAt + staleTolerance + 1 (00:02:41).
        let disconnecting = WidgetStateSnapshot(
            state: .disconnecting,
            profileName: "Test Profile",
            downloadSpeed: 1_024,
            uploadSpeed: 512,
            connections: 3,
            todayUp: 100,
            todayDown: 200,
            sessionUpTotal: 300,
            sessionDownTotal: 400,
            day: WidgetStateSnapshot.dayKey(for: now, calendar: calendar),
            stateChangedAt: stateChangedAt,
            updatedAt: updatedAt
        )
        let entries = disconnecting.timelineEntries(
            at: now,
            activity: .running(since: startedAt),
            calendar: calendar
        )
        let expectedDeadline = stateChangedAt.addingTimeInterval(60)
        let expectedMidnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 6, day: 16, hour: 0, minute: 0, second: 0)))
        let expectedStaleAt = updatedAt.addingTimeInterval(WidgetStateSnapshot.staleTolerance + 1)

        #expect(entries.map(\.date) == [now, expectedDeadline, expectedMidnight, expectedStaleAt])
        #expect(entries[0].snapshot.state == .disconnecting && !entries[0].snapshot.isLive(at: entries[0].date))
        #expect(entries[1].snapshot.state == .connected && entries[1].snapshot.isLive(at: entries[1].date))
        #expect(entries[1].snapshot.todayTotal == 300)
        #expect(entries[2].snapshot.state == .connected && entries[2].snapshot.isLive(at: entries[2].date))
        #expect(entries[2].snapshot.todayUp == 0 && entries[2].snapshot.todayDown == 0)
        #expect(entries[3].snapshot.state == .connected && !entries[3].snapshot.isLive(at: entries[3].date))
        #expect(entries[3].snapshot.todayUp == 0 && entries[3].snapshot.todayDown == 0)

        // Connecting while stopped settles to disconnected at transitionDeadline with no stale entry.
        var connecting = disconnecting
        connecting.state = .connecting
        let connectingEntries = connecting.timelineEntries(at: now, activity: .stopped, calendar: calendar)
        #expect(connectingEntries.map(\.date) == [now, expectedDeadline, expectedMidnight])
        #expect(connectingEntries[0].snapshot.state == .connecting)
        #expect(connectingEntries[1].snapshot.state == .disconnected)
        #expect(connectingEntries[2].snapshot.todayTotal == 0)
    }

    @Test func timelineEmitsSingleEntryForEmptySnapshot() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let entries = WidgetStateSnapshot.empty.timelineEntries(at: now, activity: .stopped)
        #expect(entries.count == 1)
        #expect(entries[0].date == now)
        #expect(!entries[0].snapshot.isLive(at: now))
    }
}