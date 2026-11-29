import Foundation
import Testing
@testable import Library

@Suite struct MihomoControllerTests {
    @Test func percentEncodeSegmentEscapesSlash() {
        #expect(MihomoController.percentEncodeSegment("JP/Tokyo") == "JP%2FTokyo")
        #expect(MihomoController.percentEncodeSegment("a/b/c") == "a%2Fb%2Fc")
    }

    @Test func percentEncodeSegmentLeavesUnreservedAlone() {
        #expect(MihomoController.percentEncodeSegment("Direct") == "Direct")
        #expect(MihomoController.percentEncodeSegment("US-West.1") == "US-West.1")
    }

    @Test func percentEncodeSegmentEscapesQueryAndFragment() {
        #expect(MihomoController.percentEncodeSegment("a?b") == "a%3Fb")
        #expect(MihomoController.percentEncodeSegment("a#b") == "a%23b")
        #expect(MihomoController.percentEncodeSegment("a b") == "a%20b")
    }

    /// A slash inside a proxy group name is encoded as `%2F` and survives
    /// path assembly as one segment, so chi's `{name}` route matches it
    /// and `url.PathUnescape` round-trips it back to `JP/Tokyo` server-side.
    @Test func makePathPreservesEscapedSlashInPath() {
        let segment = MihomoController.percentEncodeSegment("JP/Tokyo")
        let path = MihomoController.makePath("proxies/\(segment)")
        #expect(path == "/proxies/JP%2FTokyo")
    }

    @Test func makePathAppendsQueryItems() {
        let segment = MihomoController.percentEncodeSegment("JP/Tokyo")
        let path = MihomoController.makePath(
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
        let path = MihomoController.makePath("proxies")
        #expect(path == "/proxies")
    }

    @Test func makePathEncodesConnectionId() {
        let id = "abc/def"  // synthetic — real mihomo IDs are UUIDs
        let path = MihomoController.makePath(
            "connections/\(MihomoController.percentEncodeSegment(id))"
        )
        #expect(path == "/connections/abc%2Fdef")
    }
}

@MainActor
@Suite struct MihomoControllerConnectionsTests {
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

    @Test func connectionsDecodesSnapshotAndDate() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 200, body: Self.snapshotJSON())
        )
        let controller = MihomoController(transport: transport)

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
        let controller = MihomoController(transport: transport)

        try await controller.closeConnection(id: "abc/def")

        #expect(transport.requests.first?.method == "DELETE")
        #expect(transport.requests.first?.path == "/connections/abc%2Fdef")
    }

    private func snapshot(upload: Int64, download: Int64) async throws -> ConnectionsSnapshot {
        let payload = Self.snapshotJSON(upload: upload, download: download)
        let transport = RecordingTransport(response: .init(status: 200, body: payload))
        return try await MihomoController(transport: transport).connections()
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
        let sample = try await MihomoController(transport: transport).connections()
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
        let controller = MihomoController(transport: transport)

        try await controller.closeAllConnections()

        #expect(transport.requests.first?.method == "DELETE")
        #expect(transport.requests.first?.path == "/connections")
    }

    @Test func connectionsSurfacesHTTPFailure() async throws {
        let transport = RecordingTransport(
            response: ControllerHTTPResponse(status: 503, body: Data("unavailable".utf8))
        )
        let controller = MihomoController(transport: transport)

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
        let controller = MihomoController(transport: transport)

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
