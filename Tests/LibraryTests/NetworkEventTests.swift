import Foundation
import NetworkExtension
import Testing
@testable import Library

struct NetworkEventTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func timeTypeAndIssueFiltersComposeAtTheBoundary() {
        let events = [
            NetworkEvent(.tunnelStartFailed, at: now.addingTimeInterval(1)),
            NetworkEvent(.vpn(.disconnected), at: now),
            NetworkEvent(.proxyChangeFailed, at: now.addingTimeInterval(-5)),
            NetworkEvent(.tunnelStartFailed, at: now.addingTimeInterval(-3600)),
            NetworkEvent(.settingsUpdateFailed, at: now.addingTimeInterval(-3601)),
            NetworkEvent(.autoConnectUpdateFailed, at: now.addingTimeInterval(-86401))
        ]
        var filter = NetworkEventFilter()
        #expect(filter.apply(to: events, now: now) == Array(events[1...4]))
        filter.period = .hour
        filter.category = .vpn
        #expect(filter.apply(to: events, now: now) == [events[1], events[3]])
        filter.issuesOnly = true
        #expect(filter.apply(to: events, now: now) == [events[3]])
        filter.period = .week
        #expect(filter.apply(to: events, now: now) == Array(events[3...5]))
        filter.category = .proxy
        #expect(filter.apply(to: events, now: now) == [events[2]])
    }

    @Test func vpnStatusAloneDoesNotProveFailure() {
        #expect(NetworkEvent.VPNState(.invalid) == .unconfigured)
        #expect(NetworkEvent.VPNState(.reasserting) == .reasserting)
        #expect(!NetworkEvent.Kind.vpn(.reasserting).isIssue)
        #expect(!NetworkEvent.Kind.vpn(.disconnected).isIssue)
        #expect(NetworkEvent.Kind.tunnelStartFailed.isIssue)
    }

    @Test func summaryOnlyIncludesCompleteRecoveryPairsWithinTheDay() {
        let loss = NetworkEvent(.path(from: .wifi, to: .unavailable, recoveredLoss: nil),
                                at: now.addingTimeInterval(-86401))
        let recovered = NetworkEvent(.path(from: .unavailable, to: .wifi, recoveredLoss: loss.id), at: now)
        let other = NetworkEvent(.path(from: .wifi, to: .unavailable, recoveredLoss: nil),
                                 at: now.addingTimeInterval(-30))
        let summary = NetworkEventSummary(events: [recovered, other, loss], now: now)
        #expect(summary.pathLossCount == 1)
        #expect(summary.averageRecovery == nil)
    }
}

@Suite final class NetworkEventStoreTests {
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    deinit { try? FileManager.default.removeItem(at: directory) }

    @Test func baselinesRepeatedCallbacksAndNetworkSwitchesAreNotInterruptions() async throws {
        let store = NetworkEventStore(directory: directory)
        var recorder = NetworkPathRecorder(store: store)
        recorder.observe(.unavailable, at: now.addingTimeInterval(-45))
        recorder.observe(.wifi, at: now.addingTimeInterval(-40))
        recorder.observe(.wifi, at: now.addingTimeInterval(-35))
        recorder.observe(.cellular, at: now.addingTimeInterval(-30))
        recorder.observe(.requiresConnection, at: now.addingTimeInterval(-25))
        recorder.observe(.wired, at: now.addingTimeInterval(-20))
        let events = try await store.events()
        try #require(events.count == 4)
        #expect(events[2].kind == .path(from: .wifi, to: .cellular, recoveredLoss: nil))
        let summary = NetworkEventSummary(events: events, now: now)
        #expect(summary.issueCount == 0)
        #expect(summary.pathLossCount == 0)
        #expect(summary.averageRecovery == nil)
    }

    @Test func recoveryIsMeasuredOnlyForTheSameRecorder() async throws {
        let store = NetworkEventStore(directory: directory)
        var recorder = NetworkPathRecorder(store: store)
        recorder.observe(.wifi, at: now.addingTimeInterval(-50))
        recorder.observe(.unavailable, at: now.addingTimeInterval(-40))
        recorder.observe(.unavailable, at: now.addingTimeInterval(-39))
        recorder.observe(.cellular, at: now.addingTimeInterval(-37))
        recorder.observe(.unavailable, at: now.addingTimeInterval(-30))
        recorder.observe(.requiresConnection, at: now.addingTimeInterval(-28))
        recorder.observe(.wired, at: now.addingTimeInterval(-23))
        recorder.observe(.unavailable, at: now.addingTimeInterval(-20))
        var next = NetworkPathRecorder(store: store)
        next.observe(.unavailable, at: now.addingTimeInterval(-15))
        next.observe(.wifi, at: now)
        let events = try await store.events()
        let summary = NetworkEventSummary(events: events, now: now)
        #expect(summary.pathLossCount == 3)
        #expect(summary.issueCount == 3)
        #expect(summary.averageRecovery == 5)
    }

    @Test func historyIsBoundedNewestFirstAndClearSurvivesRelaunch() async throws {
        let store = NetworkEventStore(directory: directory, capacity: 2)
        store.record(.vpn(.connected), at: now)
        store.record(.vpn(.disconnected), at: now.addingTimeInterval(-10))
        store.record(.vpn(.connecting), at: now.addingTimeInterval(-5))
        let events = try await store.events()
        #expect(events.map(\.kind) == [.vpn(.connected), .vpn(.connecting)])
        let reopened = NetworkEventStore(directory: directory)
        #expect(try await reopened.events() == events)
        reopened.record(.proxyChangeFailed)
        try await reopened.clear()
        #expect(try await store.events().isEmpty)
        store.record(.proxyTestFailed)
        #expect(try await store.events().map(\.kind) == [.proxyTestFailed])
    }

    @Test func separateWritersDoNotOverwriteEachOther() async throws {
        let app = NetworkEventStore(directory: directory)
        let tunnel = NetworkEventStore(directory: directory)
        var ids: Set<UUID> = []
        for _ in 0..<5 {
            ids.insert(app.record(.settingsUpdateFailed))
            ids.insert(tunnel.record(.tunnelStartFailed))
        }
        // Each reader waits for its own queue before the final snapshot.
        _ = try await app.events()
        let events = try await tunnel.events()
        #expect(Set(events.map(\.id)) == ids)
    }

    @Test func corruptHistoryRequiresExplicitClearBeforeReplacement() async throws {
        let store = NetworkEventStore(directory: directory)
        try await store.clear()
        try Data("broken".utf8).write(to: store.url)
        await #expect(throws: DecodingError.self) { try await store.events() }
        try await store.clear()
        #expect(try await store.events().isEmpty)
    }

    @Test func recordingEventSelfHealsCorruptHistoryFile() async throws {
        let store = NetworkEventStore(directory: directory)
        try await store.clear()
        try Data("broken".utf8).write(to: store.url)
        await #expect(throws: DecodingError.self) { try await store.events() }

        store.record(.vpn(.connected), at: now)
        let recovered = try await store.events()
        #expect(recovered.map(\.kind) == [.vpn(.connected)])

        store.record(.proxyTestFailed, at: now.addingTimeInterval(5))
        let updated = try await store.events()
        #expect(updated.map(\.kind) == [.proxyTestFailed, .vpn(.connected)])
    }

    @Test func proxyChangesExcludeFirstLoadsMissingValuesAndNames() async throws {
        func group(_ name: String, now: String, type: String = "Selector") throws -> Proxy {
            let data = try JSONSerialization.data(withJSONObject: [
                "name": name, "type": type, "now": now, "history": [], "all": ["private-a", "private-b"]
            ] as [String: Any])
            return try JSONDecoder().decode(Proxy.self, from: data)
        }
        let store = NetworkEventStore(directory: directory)
        let initial = try [
            group("private-group", now: "private-a"),
            group("private-other", now: ""),
            group("private-balance", now: "private-a", type: "LoadBalance")
        ]
        let updated = try [
            group("private-group", now: "private-b"),
            group("private-other", now: "private-a"),
            group("private-balance", now: "private-b", type: "LoadBalance"),
            group("private-new", now: "private-b")
        ]
        store.observeProxyChanges(from: [], to: initial)
        store.observeProxyChanges(from: initial, to: initial)
        store.observeProxyChanges(from: initial, to: updated)
        let events = try await store.events()
        #expect(events.map(\.kind) == [.proxySelectionChanged(groups: 1)])
        let file = try String(contentsOf: store.url, encoding: .utf8)
        #expect(!file.contains("private-"))
    }
}
