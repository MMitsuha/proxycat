import Foundation
import Testing
@testable import Library

@MainActor
@Suite(.serialized) struct ProxyLatencyTests {
    @MainActor private final class Transport: ControllerTransport {
        var groups: [String: [String: Any]] = [:]
        var providers: [String: [String]] = [:]
        var groupSources: [String: [String: [String]]]?
        var requests: [String] = []
        var probes: [String] = []
        var active = 0
        var peak = 0
        var hold = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var fail: (String) -> Bool = { _ in false }

        func sendControllerRequest(
            _ request: ControllerHTTPRequest, timeout: TimeInterval
        ) async throws -> ControllerHTTPResponse {
            let path = request.path
            requests.append("\(request.method) \(path)")
            if path == "/proxies" {
                var proxies: [String: Any] = [:]
                for (name, group) in groups {
                    proxies[name] = group.merging(["name": name, "type": "Selector", "history": []]) { old, _ in old }
                }
                return try json(["proxies": proxies])
            }
            if path == "/providers/proxies" {
                var output: [String: Any] = [:]
                for (name, nodes) in providers {
                    let list: [[String: Any]] = nodes.map { ["name": $0, "type": "Direct", "history": []] }
                    output[name] = ["name": name, "vehicleType": "HTTP", "proxies": list]
                }
                return try json(["providers": output])
            }
            if path == "/proxycat/group-members", let groupSources { return try json(groupSources) }
            if request.method == "DELETE" { return .init(status: 204, body: Data()) }
            if path.hasPrefix("/group/") { return try json([:]) }
            guard path.contains("/delay?") || path.contains("/healthcheck?") else {
                return .init(status: 404, body: Data())
            }
            probes.append(path)
            active += 1
            peak = max(peak, active)
            defer { active -= 1 }
            if hold { await withCheckedContinuation { waiting.append($0) } }
            if fail(path) { return .init(status: 504, body: Data()) }
            return try json(["delay": 23])
        }

        private func json(_ data: [String: Any]) throws -> ControllerHTTPResponse {
            .init(status: 200, body: try JSONSerialization.data(withJSONObject: data))
        }

        func waitForProbes(_ count: Int) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(2)
            while probes.count < count, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return probes.count >= count
        }

        func release() {
            hold = false
            for continuation in waiting { continuation.resume() }
            waiting.removeAll()
        }

        func loadedStore() async -> ProxiesStore {
            let store = ProxiesStore(transport: self)
            await store.refresh()
            requests.removeAll()
            return store
        }
    }

    @Test func allGroupsShareOnlyIdenticalProbesAndRefreshOnce() async {
        let transport = Transport()
        transport.groups = [
            "First": ["all": ["A", "A", "B"]],
            "Second": ["all": ["A", "C"], "expectedStatus": "*"],
            "OtherURL": ["all": ["A"], "testUrl": "https://other.example/"],
            "OtherTimeout": ["all": ["A"], "timeout": 2300],
            "Auto/Group": ["all": ["A"], "type": "URLTest", "fixed": "A", "expectedStatus": "204"],
            "Hidden": ["all": ["D"], "hidden": true]
        ]
        transport.fail = { $0.contains("timeout=2300") }
        let store = await transport.loadedStore()
        await store.testAll(providers: false)

        #expect(transport.probes.count == 6)
        #expect(transport.probes.filter { $0.hasPrefix("/proxies/A/delay?") }.count == 4)
        #expect(transport.probes.contains { $0.contains("expected=204") })
        #expect(transport.probes.contains { $0.contains("url=https://other.example/") })
        #expect(transport.requests.first == "DELETE /proxies/Auto%2FGroup")
        #expect(transport.requests.filter { $0 == "GET /proxies" }.count == 1)
        #expect(transport.requests.filter { $0 == "GET /providers/proxies" }.count == 1)
        for group in store.groups {
            let member = store.members(in: group, search: "A", groupSearch: "", order: .configuration, hideUnavailable: false).first
            #expect(member?.delay == (group.name == "OtherTimeout" ? nil : 23))
        }
        #expect(!store.isBatchTesting && store.groupTesting.isEmpty)
    }

    @Test(arguments: [true, false])
    func oneSlowNodeDoesNotBlockTheNextProbe(providers: Bool) async throws {
        let transport = Transport()
        let names = (0..<24).map { "node-\($0)" }
        if providers {
            transport.providers = ["One": names + [names[0]], "Two": [names[0]]]
        } else {
            transport.groups = ["One": ["all": names], "Two": ["all": ["other"]]]
        }
        let store = await transport.loadedStore()
        transport.hold = true
        let task = Task { await store.testAll(providers: providers) }
        defer { transport.release() }
        try #require(await transport.waitForProbes(10))
        #expect(transport.probes.count == 10)
        #expect(transport.probes.contains { $0.contains(providers ? "/Two/" : "/other/") })
        transport.waiting.removeFirst().resume()
        #expect(await transport.waitForProbes(11))
        #expect(transport.active == 10)
        #expect(store.batchProgress == 1.0 / 25)
        #expect(!transport.requests.contains("GET /proxies"))
        transport.release()
        await task.value
        #expect(transport.peak == 10)
        #expect(Set(transport.probes).count == 25)
        #expect(transport.probes.count == 25)
        #expect(transport.requests.filter { $0 == "GET /proxies" }.count == 1)
        #expect(store.batchProgress == 1)
        #expect(!store.isBatchTesting && store.providerTesting.isEmpty && store.groupTesting.isEmpty)
    }

    @Test func overlappingGroupAndProviderShareTheInFlightProbe() async throws {
        let transport = Transport()
        transport.groups = ["Group": ["all": ["Shared"]]]
        transport.providers = ["Provider": ["Shared", "Other"]]
        let store = await transport.loadedStore()
        let group = try #require(store.groups.first)
        let provider = try #require(store.providers.first)
        transport.hold = true
        let first = Task { await store.testGroup(group) }
        defer { transport.release() }
        try #require(await transport.waitForProbes(1))
        let second = Task { await store.testProvider(provider) }
        try #require(await transport.waitForProbes(2))
        transport.release()
        await first.value
        await second.value
        #expect(transport.probes.filter { $0.contains("/Shared/") }.count == 1)
        #expect(transport.probes.count == 2)
    }

    @Test func cancelledBatchDoesNotStartMoreProbesOrRefresh() async throws {
        let transport = Transport()
        transport.providers = ["Provider": (0..<30).map { "p\($0)" }]
        let store = await transport.loadedStore()
        transport.hold = true
        let batch = Task { await store.testAll(providers: true) }
        defer { transport.release() }
        try #require(await transport.waitForProbes(10))
        batch.cancel()
        transport.release()
        await batch.value
        #expect(transport.probes.count == 10)
        #expect(!transport.requests.contains("GET /proxies"))
        #expect(!store.isBatchTesting && store.providerTesting.isEmpty)
        await store.testAll(providers: true)
        #expect(transport.probes.count == 40)
    }

    @Test func sameNameInTwoProvidersUsesTheActualGroupMembership() async throws {
        let transport = Transport()
        transport.groups = ["First": ["all": ["Shared/Node"]], "Second": ["all": ["Shared/Node"]]]
        transport.providers = ["P1": ["Shared/Node"], "P2": ["Shared/Node"]]
        transport.groupSources = ["First": ["Shared/Node": ["P1"]], "Second": ["Shared/Node": ["P2"]]]
        transport.fail = { $0.contains("/P1/") }
        let store = await transport.loadedStore()
        await store.testAll(providers: false)
        #expect(transport.probes.count == 2)
        for group in store.groups {
            let member = try #require(store.members(
                in: group, search: "", groupSearch: "", order: .configuration, hideUnavailable: false
            ).first)
            #expect(member.delay == (group.name == "First" ? nil : 23))
        }
        let second = try #require(store.groups.first { $0.name == "Second" })
        await store.testNode("Shared/Node", in: second)
        #expect(transport.probes.last?.hasPrefix("/providers/proxies/P2/Shared%2FNode/healthcheck?") == true)
    }

    @Test func olderTunnelWithoutMemberLookupStillLoadsTheProviders() async {
        let transport = Transport()
        transport.groups = ["Group": ["all": ["Shared"]]]
        transport.providers = ["P1": ["Shared"], "P2": ["Shared"]]
        let store = await transport.loadedStore()
        #expect(store.hasLoaded)
        #expect(store.providers.count == 2)
        await store.testAll(providers: true)
        #expect(transport.probes.count == 2)
    }

    @Test func independentButtonsShareOneLimitAndResetDiscardsPendingWork() async throws {
        let transport = Transport()
        transport.groups = ["Group": ["all": (0..<26).map { "g\($0)" }]]
        transport.providers = ["Provider": (0..<26).map { "p\($0)" }]
        let store = await transport.loadedStore()
        let group = try #require(store.groups.first)
        let provider = try #require(store.providers.first)
        transport.hold = true
        let groups = Task { await store.testGroup(group) }
        let providers = Task { await store.testProvider(provider) }
        let single = Task { await store.testNode("single", in: group) }
        defer { transport.release() }
        try #require(await transport.waitForProbes(10))
        store.reset()
        transport.release()
        await groups.value
        await providers.value
        await single.value
        #expect(transport.probes.count == 10)
        #expect(transport.peak <= 10)
        #expect(!transport.requests.contains("GET /proxies"))
        #expect(store.groupTesting.isEmpty && store.providerTesting.isEmpty && !store.hasLoaded)
    }
}
