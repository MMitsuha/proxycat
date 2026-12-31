import Foundation
import Testing
@testable import Library

@Suite struct MeowControllerTests {
    @Test func percentEncodeSegmentEscapesSlash() {
        #expect(MeowController.percentEncodeSegment("JP/Tokyo") == "JP%2FTokyo")
        #expect(MeowController.percentEncodeSegment("a/b/c") == "a%2Fb%2Fc")
    }

    @Test func percentEncodeSegmentLeavesUnreservedAlone() {
        #expect(MeowController.percentEncodeSegment("Direct") == "Direct")
        #expect(MeowController.percentEncodeSegment("US-West.1") == "US-West.1")
    }

    @Test func percentEncodeSegmentEscapesQueryAndFragment() {
        #expect(MeowController.percentEncodeSegment("a?b") == "a%3Fb")
        #expect(MeowController.percentEncodeSegment("a#b") == "a%23b")
        #expect(MeowController.percentEncodeSegment("a b") == "a%20b")
    }

    /// A slash inside a proxy group name is encoded as `%2F` and survives
    /// path assembly as one segment, so chi's `{name}` route matches it
    /// and `url.PathUnescape` round-trips it back to `JP/Tokyo` server-side.
    @Test func makePathPreservesEscapedSlashInPath() {
        let segment = MeowController.percentEncodeSegment("JP/Tokyo")
        let path = MeowController.makePath("proxies/\(segment)")
        #expect(path == "/proxies/JP%2FTokyo")
    }

    @Test func makePathAppendsQueryItems() {
        let segment = MeowController.percentEncodeSegment("JP/Tokyo")
        let path = MeowController.makePath(
            "group/\(segment)/delay",
            queryItems: [
                URLQueryItem(name: "url", value: "https://www.gstatic.com/generate_204"),
                URLQueryItem(name: "timeout", value: "5000"),
            ]
        )
        #expect(path.hasPrefix("/group/JP%2FTokyo/delay?"))
        #expect(path.contains("timeout=5000"))
        #expect(path.contains("url=https"))
    }

    @Test func makePathOmitsQueryWhenEmpty() {
        let path = MeowController.makePath("proxies")
        #expect(path == "/proxies")
    }

    @Test func makePathEncodesConnectionId() {
        let id = "abc/def"  // synthetic — real connection IDs are UUIDs
        let path = MeowController.makePath(
            "connections/\(MeowController.percentEncodeSegment(id))"
        )
        #expect(path == "/connections/abc%2Fdef")
    }

    @Test func percentEncodeSegmentEscapesDotSegmentsAndDoubleDots() {
        #expect(MeowController.percentEncodeSegment(".") == "%2E")
        #expect(MeowController.percentEncodeSegment("..") == "%2E%2E")
        #expect(MeowController.percentEncodeSegment("HK..01") == "HK%2E%2E01")
        #expect(MeowController.percentEncodeSegment("a..b/c") == "a%2E%2Eb%2Fc")
        #expect(MeowController.percentEncodeSegment("US-West.1") == "US-West.1")
    }

    @Test func makePathEscapesLiteralPlusInQueryItems() {
        let path = MeowController.makePath(
            "proxies/Node/delay",
            queryItems: [
                URLQueryItem(name: "url", value: "https://example.com/check?a=1+2&b=c+d"),
                URLQueryItem(name: "timeout", value: "5000"),
            ]
        )
        #expect(!path.contains("+"))
        #expect(path.contains("1%2B2"))
        #expect(path.contains("c%2Bd"))
    }

    @Test func dateParserHandlesRFC3339VariantsAndConcurrentCalls() async throws {
        let zPlain = try #require(MeowController.parseRFC3339Date("2026-05-11T14:00:00Z"))
        let zFrac = try #require(MeowController.parseRFC3339Date("2026-05-11T14:00:00.125Z"))
        let offsetPlain = try #require(MeowController.parseRFC3339Date("2026-05-11T22:00:00+08:00"))
        let offsetFrac = try #require(MeowController.parseRFC3339Date("2026-05-11T22:00:00.125000+08:00"))

        #expect(zPlain == offsetPlain)
        #expect(abs(zFrac.timeIntervalSince(zPlain) - 0.125) < 0.001)
        #expect(abs(offsetFrac.timeIntervalSince(zFrac)) < 0.001)
        #expect(MeowController.parseRFC3339Date("not-a-date") == nil)

        // Stress concurrent parsing across tasks to ensure no data race.
        let inputs = [
            "2026-05-11T14:00:00Z",
            "2026-05-11T14:00:00.123456Z",
            "2026-05-11T22:00:00+08:00",
            "2026-05-11T09:00:00.5-05:00",
        ]
        await withTaskGroup(of: Bool.self) { group in
            for i in 0..<64 {
                let sample = inputs[i % inputs.count]
                group.addTask {
                    MeowController.parseRFC3339Date(sample) != nil
                }
            }
            for await ok in group {
                #expect(ok)
            }
        }
    }
}

@MainActor
@Suite struct ProxiesStoreTests {
    private static func proxies(autoGroupPinned: Bool, probeFailed: Bool) -> Data {
        Data("""
            {"proxies":{
              "GLOBAL":{"name":"GLOBAL","type":"Selector","all":["Choice","Auto/Group"],"history":[]},
              "Choice":{"name":"Choice","type":"Selector","all":["A","A","B","Auto/Group"],"now":"Auto/Group",
                        "testUrl":"https://check.example/204","history":[]},
              "Auto/Group":{"name":"Auto/Group","type":"URLTest","all":["Shared/Node"],"now":"Shared/Node",
                            "fixed":"\(autoGroupPinned ? "Shared/Node" : "")","history":[]},
              "Hidden":{"name":"Hidden","type":"Selector","all":["A"],"now":"A","hidden":true,"history":[]},
              "A":{"name":"A","type":"Direct","history":[]},
              "B":{"name":"B","type":"Shadowsocks","history":[],"extra":{
                "https://check.example/204":{"history":\(probeHistory(delay: 31, failed: probeFailed))},
                "https://other.example/204":{"history":\(probeHistory(delay: 72, failed: false))}
              }}
            }}
            """.utf8)
    }

    private static func probeHistory(delay: Int, failed: Bool) -> String {
        let success = #"{"time":"2026-05-11T14:00:00Z","delay":\#(delay)}"#
        let failure = #",{"time":"2026-05-11T14:01:00Z","delay":0}"#
        return "[\(success)\(failed ? failure : "")]"
    }

    @MainActor
    private final class Transport: ControllerTransport {
        var requests: [String] = []
        var autoGroupPinned = true
        var failNodeProbe = false
        var failProxyRefresh = false
        var beforeProviderUpdateReturns: (() async -> Void)?
        private var proxyProbeFailed = false
        private var providerProbeFailed = false

        func sendControllerRequest(
            _ request: ControllerHTTPRequest, timeout: TimeInterval
        ) async throws -> ControllerHTTPResponse {
            requests.append("\(request.method) \(request.path)")
            switch (request.method, request.path) {
            case ("PUT", "/proxies/Auto%2FGroup"):
                autoGroupPinned = true
                return .init(status: 204, body: Data())
            case ("PUT", "/providers/proxies/Provider%2FOne"):
                await beforeProviderUpdateReturns?()
                return .init(status: 204, body: Data())
            case ("POST", "/proxycat/group-members"):
                return .init(status: 200, body: Data(#"{"Auto/Group":{"Shared/Node":["Provider/One"]}}"#.utf8))
            case ("GET", "/proxies"):
                if failProxyRefresh { return .init(status: 503, body: Data()) }
                return .init(status: 200, body: ProxiesStoreTests.proxies(
                    autoGroupPinned: autoGroupPinned, probeFailed: proxyProbeFailed
                ))
            case ("GET", "/providers/proxies"):
                return .init(status: 200, body: Data("""
                    {"providers":{
                      "default":{"name":"default","vehicleType":"Compatible","proxies":null},
                      "Provider/One":{"name":"Provider/One","vehicleType":"HTTP","proxies":[
                        {"name":"Shared/Node","type":"Shadowsocks","history":[],"extra":{
                          "https://check.example/204":{"history":[{"time":"2026-05-11T14:00:00Z","delay":37}]}
                        }}
                      ]},
                      "Provider/Two":{"name":"Provider/Two","vehicleType":"HTTP","proxies":[
                        {"name":"Shared/Node","type":"Shadowsocks","history":\(ProxiesStoreTests.probeHistory(
                            delay: 81, failed: providerProbeFailed
                        )),"extra":{
                          "https://other.example/204":{"history":\(ProxiesStoreTests.probeHistory(delay: 62, failed: false))}
                        }}
                      ]}
                    }}
                    """.utf8))
            case ("GET", "/connections?interval=1000"):
                return .init(status: 200, body: Data("""
                    {"downloadTotal":0,"uploadTotal":0,"connections":[
                      {"id":"matching","metadata":{"network":"tcp","type":"","sourceIP":"","destinationIP":"","sourcePort":"","destinationPort":"","host":"","process":"","processPath":""},"upload":0,"download":0,
                       "start":"2026-05-11T14:00:00Z","chains":["B","Choice"],"rule":"","rulePayload":""},
                      {"id":"other","metadata":{"network":"tcp","type":"","sourceIP":"","destinationIP":"","sourcePort":"","destinationPort":"","host":"","process":"","processPath":""},"upload":0,"download":0,
                       "start":"2026-05-11T14:00:00Z","chains":["B"],"rule":"","rulePayload":""}
                    ]}
                    """.utf8))
            default:
                if request.path.hasPrefix("/proxies/Auto%2FGroup/delay?") {
                    return .init(status: 200, body: Data(#"{"delay":53}"#.utf8))
                }
                if failNodeProbe, request.path.hasPrefix("/proxies/B/delay?") {
                    proxyProbeFailed = true
                    return .init(status: 504, body: Data())
                }
                if failNodeProbe, request.path.hasPrefix("/providers/proxies/Provider%2FTwo/Shared%2FNode/healthcheck?") {
                    providerProbeFailed = true
                    return .init(status: 504, body: Data())
                }
                if request.path.contains("/healthcheck?") {
                    return .init(status: 200, body: Data(#"{"delay":42}"#.utf8))
                }
                return .init(status: 204, body: Data())
            }
        }
    }

    @Test func appliedConfigurationInvalidatesOldProvidersEvenIfTheNextReadFails() async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh(configurationRevision: 1)
        let previous = try #require(store.providers.first)
        transport.beforeProviderUpdateReturns = {
            // The VPN switched while an update to the old provider was in flight.
            transport.failProxyRefresh = true
            await store.refresh(configurationRevision: 2)
            transport.failProxyRefresh = false
            #expect(store.providerUpdating.isEmpty)
        }
        defer { transport.beforeProviderUpdateReturns = nil }
        await store.updateProvider(previous)

        #expect(store.providers.isEmpty)
        #expect(store.groups.isEmpty)
        #expect(!store.hasLoaded)
        #expect(store.loadError != nil)
        // A late completion must not start another refresh or clear the failure.
        #expect(transport.requests.filter { $0 == "GET /proxies" }.count == 2)
        await store.refresh()
        #expect(store.hasLoaded)
        #expect(store.loadError == nil)
    }

    @Test(arguments: [true, false])
    func selectionClosesOnlyConnectionsThroughThatGroup(autoClose: Bool) async throws {
        let transport = Transport()
        let name = "ProxiesStoreTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        if !autoClose { defaults.set(false, forKey: ProxiesStore.autoCloseKey) }
        let store = ProxiesStore(transport: transport, defaults: defaults)
        await store.refresh()
        let group = try #require(store.groups.first { $0.name == "Choice" })

        await store.select(group: group, name: "B")

        #expect(transport.requests.contains("PUT /proxies/Choice"))
        let deletes = transport.requests.filter { $0.hasPrefix("DELETE ") }
        #expect(deletes == (autoClose ? ["DELETE /connections/matching"] : []))
    }

    @Test func reselectingTheCurrentSelectorMemberSendsNoRequests() async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        let group = try #require(store.groups.first { $0.name == "Choice" })
        let selected = try #require(group.now)
        transport.requests.removeAll()

        await store.select(group: group, name: selected)

        #expect(transport.requests.isEmpty)
    }

    @Test func selectingTheCurrentAutomaticMemberCanPinIt() async throws {
        let transport = Transport()
        transport.autoGroupPinned = false
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        let group = try #require(store.groups.first { $0.name == "Auto/Group" })
        let selected = try #require(group.now)
        #expect(!group.isPinned)

        await store.select(group: group, name: selected)

        #expect(transport.requests.contains("PUT /proxies/Auto%2FGroup"))
        #expect(store.groups.first { $0.name == group.name }?.isPinned == true)
    }

    @Test(arguments: [true, false])
    func failedNodeProbeRefreshesTheGroupAndHidesTheUnavailableNode(refreshSucceeds: Bool) async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        let group = try #require(store.groups.first { $0.name == "Choice" })
        func members(hideUnavailable: Bool = false) -> [ProxyMember] {
            store.members(in: group, search: "B", groupSearch: "", order: .configuration,
                          hideUnavailable: hideUnavailable)
        }
        #expect(members().first?.delay == 31)
        transport.requests.removeAll()
        transport.failNodeProbe = true
        transport.failProxyRefresh = !refreshSucceeds

        await store.testNode("B", in: group)

        #expect(transport.requests.contains("GET /proxies"))
        let member = try #require(members().first)
        #expect(member.delay == nil)
        #expect(members(hideUnavailable: true).isEmpty)

        transport.failProxyRefresh = false
        await store.refresh()

        let refreshed = try #require(members().first)
        #expect(refreshed.delay == nil)
        #expect(members(hideUnavailable: true).isEmpty)
    }

    @Test func failedProviderNodeProbeDoesNotUseLatencyFromAnotherURL() async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        let provider = try #require(store.providers.first { $0.name == "Provider/Two" })
        #expect(store.members(in: provider, search: "", order: .configuration).first?.delay == 81)
        transport.requests.removeAll()
        transport.failNodeProbe = true

        await store.testNode("Shared/Node", in: provider)

        #expect(transport.requests.contains("GET /providers/proxies"))
        let refreshed = try #require(store.providers.first { $0.name == provider.name })
        let member = try #require(store.members(in: refreshed, search: "", order: .configuration).first)
        #expect(member.delay == nil)

        await store.refresh()

        let reloaded = try #require(store.providers.first { $0.name == provider.name })
        let reloadedMember = try #require(store.members(in: reloaded, search: "", order: .configuration).first)
        #expect(reloadedMember.delay == nil)
    }

    @Test func nestedGroupsDeduplicateMembersAndUseTheGroupsProbeURL() async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        #expect(store.groups.map(\.name) == ["Choice", "Auto/Group", "GLOBAL"])
        #expect(store.providers.map(\.name) == ["Provider/One", "Provider/Two"])
        let group = try #require(store.groups.first)
        let automatic = try #require(store.groups.first { $0.name == "Auto/Group" })
        let fallback = store.members(
            in: automatic, search: "", groupSearch: "", order: .configuration, hideUnavailable: false
        )
        #expect(fallback.first?.delay == 37)
        #expect(store.selectedLeaf(of: group) == "Shared/Node")
        let members = store.members(in: group, search: "", groupSearch: "", order: .configuration, hideUnavailable: false)
        #expect(members.map(\.name) == ["A", "B", "Auto/Group"])
        #expect(members.last?.delay == 37)
        let matched = store.members(
            in: group, search: " GROUP ", groupSearch: "auto", order: .latencyAscending, hideUnavailable: true
        )
        #expect(matched.map(\.name) == ["Auto/Group"])

        await store.testNode("Auto/Group", in: group)

        #expect(transport.requests.contains {
            $0.hasPrefix("GET /providers/proxies/Provider%2FOne/Shared%2FNode/healthcheck?")
                && $0.contains("url=https://check.example/204")
        })

        await store.testGroup(group)

        let measured = store.members(
            in: group, search: "auto", groupSearch: "", order: .configuration, hideUnavailable: false
        )
        #expect(measured.first?.delay == 53)
    }

    @Test func providerScopeAndUnpinKeepTheirOwnEncodedPaths() async throws {
        let transport = Transport()
        let store = ProxiesStore(transport: transport)
        await store.refresh()
        let provider = try #require(store.providers.first { $0.name == "Provider/Two" })
        let group = try #require(store.groups.first { $0.name == "Auto/Group" })
        #expect(group.isPinned)
        #expect(store.members(in: provider, search: "", order: .configuration).first?.delay == 81)

        await store.testNode("Shared/Node", in: provider)
        await store.unpin(group)

        #expect(transport.requests.contains {
            $0.hasPrefix("GET /providers/proxies/Provider%2FTwo/Shared%2FNode/healthcheck?")
        })
        #expect(transport.requests.contains("DELETE /proxies/Auto%2FGroup"))
    }
}

@MainActor
@Suite struct MeowControllerConnectionsTests {
    @MainActor
    private final class RecordingTransport: ControllerTransport {
        private(set) var requests: [ControllerHTTPRequest] = []
        var beforeResponse: (() -> Void)?
        var snapshotResponse: ControllerHTTPResponse?
        private let response: ControllerHTTPResponse

        init(response: ControllerHTTPResponse) {
            self.response = response
        }

        func sendControllerRequest(
            _ request: ControllerHTTPRequest,
            timeout _: TimeInterval
        ) async throws -> ControllerHTTPResponse {
            requests.append(request)
            beforeResponse?()
            if request.method == "GET", let snapshotResponse { return snapshotResponse }
            return response
        }
    }

    private static func snapshotJSON(upload: Int64 = 10, download: Int64 = 20) -> Data {
        """
        {
          "downloadTotal": 4096,
          "uploadTotal": 1024,
          "connections": [
            {
              "id": "abc-123",
              "metadata": {
                "network": "tcp",
                "type": "HTTP",
                "sourceIP": "192.0.2.10",
                "destinationIP": "198.51.100.7",
                "sourcePort": "54321",
                "destinationPort": "443",
                "host": "example.com",
                "process": "Safari",
                "processPath": "/Applications/Safari"
              },
              "upload": \(upload),
              "download": \(download),
              "start": "2026-05-11T14:00:00.123Z",
              "chains": ["Proxy", "DIRECT"],
              "rule": "DomainSuffix",
              "rulePayload": "example.com"
            }
          ],
          "memory": 0
        }
        """.data(using: .utf8)!
    }

    @Test func nativeConnectionAllowsNumericPortsAndMissingAddresses() async throws {
        let json = """
        {"downloadTotal":0,"uploadTotal":0,"memory":123,"connections":[{
          "id":"abc","metadata":{"network":"tcp","type":"Tun","sourceIP":null,"destinationIP":null,
            "sourcePort":54321,"destinationPort":443,"host":"example.org","process":"","processPath":"",
            "dnsMode":"fake-ip","sniffHost":""},
          "upload":0,"download":0,"start":"2026-12-01T14:00:00Z","chains":["DIRECT","组/一"],
          "rule":"DOMAIN-SUFFIX","rulePayload":"example.org"}]}
        """
        let transport = RecordingTransport(response: .init(status: 200, body: Data(json.utf8)))
        let snapshot = try await MeowController(transport: transport).connections()
        let connection = try #require(snapshot.connections?.first)
        #expect(connection.primaryChain == "DIRECT")
        #expect(connection.metadata.sourcePort == "54321")
        #expect(connection.metadata.targetAddress == "example.org:443")
        #expect(connection.metadata.destinationAddress.isEmpty)
    }

    @Test func connectionsDecodesSnapshotAndDate() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 200, body: Self.snapshotJSON())
        )
        let controller = MeowController(transport: transport)

        let snapshot = try await controller.connections()

        #expect(transport.requests.count == 1)
        #expect(transport.requests.first?.method == "GET")
        #expect(transport.requests.first?.path == "/connections?interval=1000")
        #expect(snapshot.uploadTotal == 1024)
        #expect(snapshot.downloadTotal == 4096)

        let connection = try #require(snapshot.connections?.first)
        #expect(connection.metadata.host == "example.com")
        #expect(connection.chains == ["Proxy", "DIRECT"])
        #expect(connection.rule == "DomainSuffix")
        #expect(connection.uploadSpeed == 0)
        #expect(connection.downloadSpeed == 0)
        #expect(connection.start.timeIntervalSince1970 > 0)
    }

    @Test func closeConnectionEncodesIDAsOnePathSegment() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 204, body: Data())
        )
        let controller = MeowController(transport: transport)

        try await controller.closeConnection(id: "abc/def")

        #expect(transport.requests.first?.method == "DELETE")
        #expect(transport.requests.first?.path == "/connections/abc%2Fdef")
    }

    private func snapshot(upload: Int64, download: Int64) async throws -> ConnectionsSnapshot {
        let payload = Self.snapshotJSON(upload: upload, download: download)
        let transport = RecordingTransport(response: .init(status: 200, body: payload))
        return try await MeowController(transport: transport).connections()
    }

    @Test func negativeCountersDoNotBecomeRateBaselines() async throws {
        let transport = RecordingTransport(response: .init(status: 200, body: Data()))
        let store = ConnectionsStore(transport: transport)
        let start = ContinuousClock.now
        let invalid = try await snapshot(upload: -10, download: 15)
        let next = try await snapshot(upload: 500, download: 50)
        store.apply(invalid, at: start)
        #expect(store.connections.isEmpty)
        store.apply(next, at: start + .seconds(1))
        #expect(store.connections.first?.uploadSpeed == 0)
    }

    @Test func chainRateSaturatesWhenConnectionsShareAnOutbound() async throws {
        let transport = RecordingTransport(response: .init(status: 200, body: Data()))
        let store = ConnectionsStore(transport: transport)
        let sample = try await snapshot(upload: 0, download: 0)
        let template = try #require(sample.connections?.first)
        func frame(download: Int64) -> ConnectionsSnapshot {
            let connections = ["a", "b"].map { id in
                Connection(id: id, metadata: template.metadata, upload: 0, download: download,
                           start: template.start, chains: ["Proxy"], rule: template.rule,
                           rulePayload: template.rulePayload)
            }
            return ConnectionsSnapshot(downloadTotal: .max, uploadTotal: 0, connections: connections, memory: nil)
        }
        let start = ContinuousClock.now
        store.apply(frame(download: 0), at: start)
        store.apply(frame(download: Int64.max / 2 + 1), at: start + .seconds(1))
        #expect(store.speedByChain["Proxy"] == .max)
    }

    @Test(arguments: [true, false]) func oldCloseErrorDoesNotSurviveStop(closeAll: Bool) async {
        let transport = RecordingTransport(response: .init(status: 503, body: Data()))
        let store = ConnectionsStore(transport: transport)
        transport.beforeResponse = { [weak store] in store?.stop() }
        if closeAll {
            await store.closeAll()
        } else {
            await store.close(id: "abc-123")
        }
        #expect(store.loadError == nil)
        #expect(store.actionError == nil)
        #expect(!store.isClosing)
    }

    @Test func closeFailureLeavesSnapshotErrorClear() async throws {
        let transport = RecordingTransport(response: .init(status: 503, body: Data()))
        transport.snapshotResponse = .init(status: 200, body: Self.snapshotJSON())
        let store = ConnectionsStore(transport: transport)
        defer { store.stop() }

        await store.close(id: "abc-123")

        #expect(store.loadError == nil)
        let closeError = try #require(store.actionError)
        store.start()
        let deadline = ContinuousClock.now + .seconds(2)
        while !store.hasSnapshot, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.hasSnapshot)
        #expect(store.isStreaming)
        #expect(store.actionError == closeError)
    }

    @Test func sortingUsesCombinedTrafficAndSpeedWithStableTies() async throws {
        let transport = RecordingTransport(response: .init(status: 200, body: Data()))
        let store = ConnectionsStore(transport: transport)
        let sample = try await snapshot(upload: 0, download: 0)
        let template = try #require(sample.connections?.first)
        func frame(increment: Int64) -> ConnectionsSnapshot {
            let connections = ["large", "hot-b", "hot-a"].map { id in
                let upload: Int64 = id == "large" ? 1_000 : increment
                return Connection(
                    id: id, metadata: template.metadata, upload: upload, download: increment,
                    start: template.start, chains: [], rule: "", rulePayload: ""
                )
            }
            return ConnectionsSnapshot(downloadTotal: 0, uploadTotal: 0, connections: connections, memory: nil)
        }
        let start = ContinuousClock.now
        store.apply(frame(increment: 0), at: start)
        store.apply(frame(increment: 300), at: start + .seconds(1))

        #expect(store.filteredConnections.map(\.id) == ["hot-a", "hot-b", "large"])
        store.sortOrder = .traffic
        #expect(store.filteredConnections.map(\.id) == ["large", "hot-a", "hot-b"])
        store.sortOrder = .speed
        #expect(store.filteredConnections.map(\.id) == ["hot-a", "hot-b", "large"])
    }

    @Test func searchMatchesFullIPv6EndpointAndClearsImmediately() async throws {
        let json = String(decoding: Self.snapshotJSON(), as: UTF8.self)
            .replacingOccurrences(of: "198.51.100.7", with: "2001:db8::7")
        let transport = RecordingTransport(response: .init(status: 200, body: Data(json.utf8)))
        let sample = try await MeowController(transport: transport).connections()
        let store = ConnectionsStore(transport: transport)
        let connection = try #require(sample.connections?.first)
        #expect(connection.metadata.destinationAddress == "[2001:db8::7]:443")
        store.apply(sample)

        store.searchQuery = "no-such-host.example"
        let nonmatchDeadline = ContinuousClock.now + .seconds(2)
        while !store.filteredConnections.isEmpty, ContinuousClock.now < nonmatchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.filteredConnections.isEmpty)

        store.searchQuery = "  [2001:DB8::7]:443 "
        let matchDeadline = ContinuousClock.now + .seconds(2)
        while store.filteredConnections.isEmpty, ContinuousClock.now < matchDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.filteredConnections.map(\.id) == [connection.id])

        store.searchQuery = "no-such-host.example"
        store.searchQuery = ""
        #expect(store.filteredConnections.map(\.id) == [connection.id])
    }

    @Test func connectionRatesUseTimeBetweenSuccessfulSnapshots() async throws {
        let transport = RecordingTransport(response: .init(status: 200, body: Self.snapshotJSON()))
        let store = ConnectionsStore(transport: transport)
        let start = ContinuousClock.now
        let first = try await snapshot(upload: 100, download: 200)
        let next = try await snapshot(upload: 150, download: 400)
        store.apply(first, at: start)
        #expect(store.connections.first?.downloadSpeed == 0)
        store.apply(next, at: start + .milliseconds(2500))
        #expect(store.connections.first?.uploadSpeed == 20)
        #expect(store.connections.first?.downloadSpeed == 80)
        #expect(store.speedByChain["Proxy"] == 80)
        store.stop()
        store.apply(next, at: start + .seconds(5))
        #expect(store.connections.first?.uploadSpeed == 0)
    }

    @Test func closeAllConnectionsUsesCollectionPath() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 204, body: Data())
        )
        let controller = MeowController(transport: transport)

        try await controller.closeAllConnections()

        #expect(transport.requests.first?.method == "DELETE")
        #expect(transport.requests.first?.path == "/connections")
    }

    @Test func connectionsSurfacesHTTPFailure() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 503, body: Data("unavailable".utf8))
        )
        let controller = MeowController(transport: transport)

        do {
            _ = try await controller.connections()
            Issue.record("Expected requestFailed")
        } catch {
            guard case let .requestFailed(status, body) = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
            #expect(status == 503)
            #expect(body == "unavailable")
        }
    }

    @Test func connectionsSurfacesDecodeFailure() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 200, body: Data("not-json".utf8))
        )
        let controller = MeowController(transport: transport)

        do {
            _ = try await controller.connections()
            Issue.record("Expected decoding error")
        } catch {
            guard case .decoding = error else {
                Issue.record("Unexpected error: \(error)")
                return
            }
        }
    }
}
