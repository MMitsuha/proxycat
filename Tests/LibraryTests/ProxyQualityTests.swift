import Foundation
import Testing
@testable import Library

struct ProxyQualitySummaryTests {
    private func samples(_ delays: [Int?]) -> [ProxyQualitySample] {
        delays.enumerated().map {
            ProxyQualitySample(date: Date(timeIntervalSince1970: Double($0.offset)), delay: $0.element)
        }
    }

    @Test func failuresAffectAvailabilityAndBreakJitterPairs() {
        let summary = ProxyQualitySummary(samples: samples([10, 30, nil, 100, 90, nil]))
        #expect(summary.median == 60)
        #expect(summary.p95 == 100)
        #expect(summary.jitter == 15)
        #expect(summary.availability == 4.0 / 6.0)
        #expect(summary.lastFailure == Date(timeIntervalSince1970: 5))
    }

    @Test func percentileUsesNearestRankAndIgnoresFailures() {
        let summary = ProxyQualitySummary(samples: samples([nil] + Array(1...20).reversed()))
        #expect(summary.p95 == 19)
        #expect(summary.median == 10.5)
        #expect(summary.jitter == 1)
    }

    @Test func noMeasurementsAndNoSuccessesAreDistinct() {
        #expect(ProxyQualitySummary(samples: []).availability == nil)
        let failed = ProxyQualitySummary(samples: samples([nil, nil]))
        #expect(failed.availability == 0)
        #expect(failed.median == nil && failed.p95 == nil && failed.jitter == nil)
        let sparse = ProxyQualitySummary(samples: samples([20, nil, 60]))
        #expect(sparse.jitter == nil)
        #expect(sparse.availability == 2.0 / 3.0)
    }
}

@MainActor
struct ProxyQualityTests {
    private final class Transport: ControllerTransport {
        var status = 200
        var delay = 50
        var onProbe: (@MainActor () async -> Void)?
        var probeCount = 0
        var snapshotCount = 0
        var ambiguousMemberLookup = false
        var includeProviderB = true
        var observedProbeCancellation = false

        func sendControllerRequest(
            _ request: ControllerHTTPRequest, timeout: TimeInterval
        ) async throws -> ControllerHTTPResponse {
            switch request.path {
            case "/proxies":
                snapshotCount += 1
                return .init(status: 200, body: Data("""
                {"proxies":{
                  "Choice":{"name":"Choice","type":"Selector","all":["Node","Other","Nested"],"history":[]},
                  "Custom":{"name":"Custom","type":"Selector","all":["Node"],"history":[],
                    "testUrl":"https://test.example/secret-parameter"},
                  "Nested":{"name":"Nested","type":"Selector","all":["Node"],"now":"Node","history":[]},
                  "Other":{"name":"Other","type":"ss","history":[]}
                }}
                """.utf8))
            case "/providers/proxies":
                let providerB = includeProviderB
                    ? #","B":{"name":"B","vehicleType":"HTTP","proxies":[{"name":"Node","type":"ss","history":[]}]}"#
                    : ""
                return .init(status: 200, body: Data("""
                {"providers":{
                  "A":{"name":"A","vehicleType":"HTTP","proxies":[{"name":"Node","type":"ss",
                    "history":[{"time":"2026-01-01T00:00:00Z","delay":42}]}]}\(providerB)
                }}
                """.utf8))
            case "/proxycat/group-members":
                let body = ambiguousMemberLookup
                    ? #"{"Choice":{"Node":["A","B"]}}"#
                    : #"{"Choice":{"Node":["B"]},"Custom":{"Node":["B"]},"Nested":{"Node":["B"]}}"#
                return .init(status: 200, body: Data(body.utf8))
            default:
                guard request.path.contains("/delay?") || request.path.contains("/healthcheck?") else {
                    throw ControllerIPCError.notConnected
                }
                probeCount += 1
                await onProbe?()
                if Task.isCancelled { observedProbeCancellation = true }
                return .init(status: status, body: Data("{\"delay\":\(delay)}".utf8))
            }
        }
    }

    private let transport = Transport()
    private let profile = UUID()
    private let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path

    private func store(using history: ProxyQualityHistory) async -> ProxiesStore {
        let store = ProxiesStore(controller: MeowController(transport: transport), qualityHistory: history)
        await store.refresh(configurationRevision: 1, profileID: profile)
        return store
    }

    private func member(_ store: ProxiesStore, provider index: Int = 1) throws -> ProxyMember {
        try #require(store.members(in: store.providers[index], search: "", order: .configuration).first)
    }

    @Test func onlyCompletedTestsCountOnceAcrossRefreshesProvidersAndProfiles() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let group = try #require(store.groups.first { $0.name == "Choice" })
        await store.testNode("Node", in: group)
        transport.status = 504
        await store.testNode("Node", in: store.providers[1])
        await store.refresh()
        await store.refresh()
        #expect(transport.probeCount == 2)
        #expect(try store.qualitySamples(for: member(store)).map(\.delay) == [50, nil])
        #expect(try store.qualitySamples(for: member(store, provider: 0)).isEmpty)

        await store.refresh(configurationRevision: 2, profileID: UUID())
        #expect(try store.qualitySamples(for: member(store)).isEmpty)
        await history.pendingWrite?.value
        let reloaded = await self.store(using: ProxyQualityHistory(path: path))
        #expect(try reloaded.qualitySamples(for: member(reloaded)).map(\.delay) == [50, nil])
    }

    @Test func cancelledStaleOrInvalidRequestsNeverBecomeFailures() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let provider = store.providers[1]
        transport.status = 404
        await store.testNode("Node", in: provider)
        transport.status = 503
        transport.onProbe = { withUnsafeCurrentTask { $0?.cancel() } }
        await Task { await store.testNode("Node", in: provider) }.value
        transport.onProbe = { store.reset() }
        defer { transport.onProbe = nil }
        await store.testNode("Node", in: provider)
        await store.refresh(configurationRevision: 2, profileID: profile)
        #expect(try store.qualitySamples(for: member(store)).isEmpty)
        await history.pendingWrite?.value
    }

    @Test func lateProfileIdentificationAndStaleMembersAreIsolatedWithoutExtraRequests() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = ProxiesStore(controller: MeowController(transport: transport), qualityHistory: history)
        await store.refresh(configurationRevision: 1)
        #expect(try !member(store).supportsQualityHistory)
        store.setQualityProfile(profile)
        #expect(transport.snapshotCount == 1)
        let previous = try member(store)
        await store.testNode("Node", in: store.providers[1])
        #expect(store.qualitySamples(for: previous).count == 1)
        store.setQualityProfile(UUID())
        #expect(store.qualitySamples(for: previous).isEmpty)
        store.clearQualityHistory(for: previous)
        store.setQualityProfile(profile)
        #expect(store.qualitySamples(for: previous).count == 1)
        await history.pendingWrite?.value
    }

    @Test func separateTestSettingsStayPrivateAndClearAllDoesNotRestorePendingWrites() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let custom = try #require(store.groups.first { $0.name == "Custom" })
        await store.testNode("Node", in: custom)
        #expect(try store.qualitySamples(for: member(store)).isEmpty)
        await history.pendingWrite?.value
        let file = try String(contentsOfFile: path, encoding: .utf8)
        #expect(!file.contains("secret-parameter"))
        await store.testNode("Node", in: store.providers[1])
        store.clearAllQualityHistory()
        await history.pendingWrite?.value
        let reloaded = await self.store(using: ProxyQualityHistory(path: path))
        #expect(!reloaded.hasQualityHistory)
    }

    @Test func overlappingGroupAndSingleNodeShareOneReading() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let group = try #require(store.groups.first { $0.name == "Nested" })
        let provider = store.providers[1]
        var single: Task<Void, Never>?
        transport.onProbe = {
            guard single == nil else { return }
            single = Task { await store.testNode("Node", in: provider) }
            let deadline = ContinuousClock.now + .seconds(2)
            while !store.isTesting("Node", in: provider), ContinuousClock.now < deadline { await Task.yield() }
        }
        defer { transport.onProbe = nil }
        await store.testGroup(group)
        await single?.value
        #expect(transport.probeCount == 1)
        #expect(try store.qualitySamples(for: member(store)).map(\.delay) == [50])
        await history.pendingWrite?.value
    }

    @Test func ambiguousGroupMemberDoesNotShowAnArbitraryProvidersHistory() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        transport.ambiguousMemberLookup = true
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        await store.testNode("Node", in: store.providers[0])
        let group = try #require(store.groups.first { $0.name == "Choice" })
        let ambiguous = try #require(store.members(
            in: group, search: "Node", groupSearch: "", order: .configuration, hideUnavailable: false
        ).first)
        #expect(!ambiguous.supportsQualityHistory)
        #expect(ambiguous.qualitySummary == nil)
        #expect(try store.qualitySamples(for: member(store, provider: 0)).count == 1)
        await history.pendingWrite?.value
    }

    @Test func batchSkipsNestedGroupResultsAndSortsWithoutCurrentLatency() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let group = try #require(store.groups.first { $0.name == "Choice" })
        await store.testGroup(group)
        transport.status = 503
        await store.testNode("Node", in: group)
        await store.refresh()
        #expect(try store.qualitySamples(for: member(store)).map(\.delay) == [50, nil])
        for sort in [ProxySortOrder.availabilityDescending, .qualityDescending] {
            let sorted = store.members(in: group, search: "", groupSearch: "", order: sort, hideUnavailable: false)
            #expect(sorted.map(\.name) == ["Nested", "Other", "Node"])
        }
        transport.status = 200
        transport.delay = 55
        await store.testNode("Other", in: group)
        let sorted = store.members(in: group, search: "", groupSearch: "", order: .jitterAscending, hideUnavailable: false)
        #expect(sorted.map(\.name) == ["Nested", "Other", "Node"])
        #expect(sorted[1].qualitySummary?.jitter == 5)
        await history.pendingWrite?.value
    }

    @Test func boundsAndClearSurviveReloadWithoutReplayingTheCoreSnapshot() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path, sampleLimit: 2, nodeLimit: 2)
        let store = await store(using: history)
        for delay in [10, 20, 30] {
            transport.delay = delay
            await store.testNode("Node", in: store.providers[0])
        }
        #expect(try store.qualitySamples(for: member(store, provider: 0)).map(\.delay) == [20, 30])
        await store.testNode("Node", in: store.providers[1])
        let group = try #require(store.groups.first { $0.name == "Choice" })
        await store.testNode("Other", in: group)
        #expect(try store.qualitySamples(for: member(store, provider: 0)).isEmpty)
        store.clearQualityHistory(for: try member(store))
        await history.pendingWrite?.value
        let reloaded = await self.store(using: ProxyQualityHistory(path: path))
        #expect(try reloaded.qualitySamples(for: member(reloaded)).isEmpty)
        let other = try #require(reloaded.members(
            in: group, search: "Other", groupSearch: "", order: .configuration, hideUnavailable: false
        ).first)
        #expect(reloaded.qualitySamples(for: other).map(\.delay) == [30])
    }

    @Test func refreshWithoutConfigurationRevisionLoadsPersistedQualityHistory() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let initialHistory = ProxyQualityHistory(path: path)
        let initialStore = await store(using: initialHistory)
        await initialStore.testNode("Node", in: initialStore.providers[1])
        await initialHistory.pendingWrite?.value

        let reopenedHistory = ProxyQualityHistory(path: path)
        let reopenedStore = ProxiesStore(controller: MeowController(transport: transport), qualityHistory: reopenedHistory)
        reopenedStore.setQualityProfile(profile)
        await reopenedStore.refresh()
        #expect(try reopenedStore.qualitySamples(for: member(reopenedStore)).map(\.delay) == [50])
    }

    @Test func preLoadFlushAndClearMergeOntoDiskHistoryAndClearAllInvalidatesInFlightLoad() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let seed: [String: [ProxyQualitySample]] = [
            "A": [ProxyQualitySample(date: t0, delay: 10)],
            "B": [ProxyQualitySample(date: t0, delay: 20)],
            "C": [ProxyQualitySample(date: t0, delay: 30)],
        ]
        try JSONFileStore.save(seed, to: path)

        let history = ProxyQualityHistory(path: path)
        history.buffer(ProxyQualitySample(date: t0.addingTimeInterval(1), delay: 15), for: "A")
        history.flush()
        history.clear("B")
        history.buffer(ProxyQualitySample(date: t0.addingTimeInterval(2), delay: 25), for: "B")
        history.flush()
        history.clear("C")
        await history.pendingWrite?.value

        let reloaded = ProxyQualityHistory(path: path)
        await reloaded.load()
        #expect(reloaded["A"]?.samples.map(\.delay) == [10, 15])
        #expect(reloaded["B"]?.samples.map(\.delay) == [25])
        #expect(reloaded["C"] == nil)

        // clearAll() must invalidate any concurrent in-flight load() so cleared data is never resurrected.
        let clearing = ProxyQualityHistory(path: path)
        let loadTask = Task { await clearing.load() }
        clearing.clearAll()
        await loadTask.value
        await clearing.pendingWrite?.value
        #expect(clearing.isEmpty)

        let afterClear = ProxyQualityHistory(path: path)
        await afterClear.load()
        #expect(afterClear.isEmpty)
    }

    @Test func refreshRetainsProbeResultsForExistingNodesAndPrunesRemovedOnes() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let custom = try #require(store.groups.first { $0.name == "Custom" })
        await store.testNode("Node", in: custom)
        let before = try #require(store.members(
            in: custom, search: "Node", groupSearch: "", order: .configuration, hideUnavailable: false
        ).first)
        #expect(before.delay == 50)

        // Refresh while node still exists retains custom-option probeResults.
        await store.refresh()
        let retained = try #require(store.members(
            in: custom, search: "Node", groupSearch: "", order: .configuration, hideUnavailable: false
        ).first)
        #expect(retained.delay == 50)

        // Refresh after provider B disappears prunes its stale probeResults.
        transport.includeProviderB = false
        await store.refresh()
        transport.includeProviderB = true
        await store.refresh()
        let afterPrune = try #require(store.members(
            in: custom, search: "Node", groupSearch: "", order: .configuration, hideUnavailable: false
        ).first)
        #expect(afterPrune.delay == nil)
        await history.pendingWrite?.value
    }

    @Test func cancellingProbeProducerDoesNotBreakSharedWaiterOrDropQualitySample() async throws {
        defer { try? FileManager.default.removeItem(atPath: path) }
        let history = ProxyQualityHistory(path: path)
        let store = await store(using: history)
        let group = try #require(store.groups.first { $0.name == "Nested" })
        let provider = store.providers[1]

        let probeStarted = AsyncOneShot()
        let allowProbe = AsyncOneShot()
        transport.onProbe = {
            probeStarted.signal()
            await allowProbe.wait()
        }
        defer { transport.onProbe = nil }

        let producer = Task { await store.testGroup(group) }
        await probeStarted.wait()

        // Join as a shared waiter on the same ProbeRequest (Node in provider B with default options).
        let waiter = Task { await store.testNode("Node", in: provider) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !store.isTesting("Node", in: provider), ContinuousClock.now < deadline {
            await Task.yield()
        }

        // Cancel the producer while the shared waiter is still live.
        producer.cancel()
        await Task.yield()
        allowProbe.signal()

        await producer.value
        await waiter.value

        #expect(transport.probeCount == 1)
        #expect(!transport.observedProbeCancellation)
        #expect(try member(store).delay == 50)
        #expect(try store.qualitySamples(for: member(store)).map(\.delay) == [50])
        await history.pendingWrite?.value
    }
}
