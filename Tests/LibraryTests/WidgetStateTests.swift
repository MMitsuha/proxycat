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
}