import Foundation
import Testing
@testable import Library

@MainActor
struct NetworkDiagnosticsTests {
    final class Transport: ControllerTransport {
        var requests: [ControllerHTTPRequest] = []
        var body = ""
        var status = 200

        func sendControllerRequest(_ request: ControllerHTTPRequest, timeout: TimeInterval) async throws -> ControllerHTTPResponse {
            requests.append(request)
            return .init(status: status, body: Data(body.utf8))
        }
    }

    @Test func acceptsServiceNamesButNeverTreatsURLsAsHosts() {
        #expect(DNSLookup.name("  _IMAPS._TCP.Example.org.\n") == "_imaps._tcp.example.org")
        #expect(NetworkDiagnostics.target(" EXAMPLE.org. ")?.absoluteString == "https://example.org/")
        for name in ["user@site.example", "https://site.example", "site.example:443", "a.b?k=v", "a..b",
                     "a&name=example.org", "-site.example", "x.\u{0}z", String(repeating: "X", count: 64) + ".example"] {
            #expect(DNSLookup.name(name) == nil)
            #expect(NetworkDiagnostics.target(name) == nil)
        }
        #expect(DNSLookup.isAddress("2001:db8::1"))
        #expect(!DNSLookup.isAddress("fe80::1%en0"))
        #expect(NetworkDiagnostics.target("192.0.2.1") == nil)
    }

    @Test func queryKeepsCNAMEAndTerminalAnswersWithTTLs() async throws {
        let transport = Transport()
        transport.body = """
        {"Status":0,"TC":false,"Answer":[
        {"name":"a.test.","type":5,"TTL":3600,"data":"b.test."},
        {"name":"b.test.","type":28,"TTL":90,"data":"2001:db8::1"}]}
        """
        let controller = MeowController(transport: transport)
        let report = try await controller.queryDNS(name: "A.Test", type: .aaaa)
        #expect(transport.requests.map(\.path) == ["/dns/query?name=a.test&type=AAAA"])
        #expect(report.hasAddress)
        #expect(report.answers?.map(\.ttl) == [3600, 90])
        #expect(report.answers?.map { DNSRecordType.name(for: $0.type) } == ["CNAME", "AAAA"])
        transport.body = #"{"Status":3,"TC":false,"Authority":[{"name":"test.","type":6,"TTL":0,"data":"ns.test."}]}"#
        let failure = try await controller.queryDNS(name: "none.test", type: .txt)
        #expect(!failure.hasAddress)
        #expect(failure.statusText == "NXDOMAIN")
        #expect(failure.authority?.first?.ttl == 0)
    }

    @Test func invalidQueryNeverLeavesHostAndFlushUsesSeparateCommands() async throws {
        let transport = Transport()
        let controller = MeowController(transport: transport)
        do {
            _ = try await controller.queryDNS(name: "example.org?type=TXT", type: .a)
            Issue.record("invalid name passed")
        } catch {}
        #expect(transport.requests.isEmpty)
        transport.body = #"{"host":"site.test","enabled":true,"fake":true}"#
        let mapping = try await controller.dnsMapping(address: "198.18.0.1")
        #expect(mapping.fake && mapping.enabled)
        #expect(mapping.host == "site.test")
        #expect(transport.requests.first?.body == Data("198.18.0.1".utf8))
        transport.status = 204
        try await controller.flushDNSCache()
        try await controller.flushFakeIP()
        #expect(transport.requests.map(\.path) == ["/proxycat/dns-mapping", "/cache/dns/flush", "/cache/fakeip/flush"])
        #expect(transport.requests.allSatisfy { $0.method == "POST" })
        transport.status = 503
        do {
            try await controller.flushDNSCache()
            Issue.record("A controller failure was ignored")
        } catch {}
    }

    @Test func websiteCheckUsesAnonymousHEADAndDistinguishesHTTPFromNetworkErrors() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DiagnosticProtocol.self]
        let url = try #require(NetworkDiagnostics.target("check.example"))
        let report = await NetworkDiagnostics.website(url, configuration: configuration)
        #expect(report.0.outcome == .http(403))
        #expect(report.0.outcome.isFailure)
        #expect(!NetworkReport.Outcome.http(204).isFailure)
        #expect(!NetworkReport.Outcome.skipped.isFailure)
        #expect(NetworkDiagnostics.failure(URLError(.timedOut)) == .timedOut)
        #expect(NetworkDiagnostics.failure(URLError(.serverCertificateUntrusted)) == .tls)
        #expect(NetworkDiagnostics.failure(URLError(.cannotFindHost)) == .noAddress)
        #expect(NetworkReport.Timings.duration(.distantFuture, .distantPast) == nil)
    }

    @Test func onlySuccessfulReloadsChangeAppliedProfile() async throws {
        let transport = Transport()
        let controller = MeowController(transport: transport)
        let id = UUID()
        transport.body = id.uuidString
        let coordinator = SettingsChangeCoordinator(
            center: .init(), availability: { .ready },
            readAppliedProfile: { try? await controller.appliedProfileID() }, refreshLogLevel: {},
            reload: { if transport.status == 503 { throw ReloadMemoryError() } }
        )
        _ = await coordinator.applySelection()
        #expect(coordinator.appliedProfileID == id)
        #expect(transport.requests.first?.path == "/proxycat/applied-profile")
        transport.status = 503
        transport.body = UUID().uuidString
        _ = await coordinator.applySelection()
        #expect(coordinator.appliedProfileID == id)
        #expect(coordinator.configurationRevision == 1)
    }

    @Test func systemDNSRunsConcurrentlyWithoutHeadOfLineBlocking() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let releaseStalled = DispatchSemaphore(value: 0)
        defer { releaseStalled.signal() }

        let stalledTask = Task {
            try await DNSLookup.system("stalled.example", type: .a, timeout: 0.25) { _, _ in
                entered.continuation.yield(())
                entered.continuation.finish()
                _ = releaseStalled.wait(timeout: .now() + .seconds(5))
                return ["198.51.100.1"]
            }
        }

        // Wait until query 1 is actively executing inside the resolver queue.
        var iterator = entered.stream.makeAsyncIterator()
        _ = await iterator.next()

        // Query 2 must complete immediately without waiting for query 1 to unblock.
        let started = ContinuousClock.now
        let fast = try await DNSLookup.system("fast.example", type: .a, timeout: 2) { _, _ in
            ["192.0.2.42"]
        }
        #expect(fast == ["192.0.2.42"])
        #expect(ContinuousClock.now - started < .milliseconds(500))

        do {
            _ = try await stalledTask.value
            Issue.record("Expected stalled DNS query to time out")
        } catch let error as URLError {
            #expect(error.code == .timedOut)
        }
    }

    @Test func settingsChangeCoordinatorSuppressesErrorWhenTunnelStopsMidReload() async {
        var state = SettingsChangeCoordinator.Availability.ready
        var errors: [String] = []
        let coordinator = SettingsChangeCoordinator(
            center: .init(),
            availability: { state },
            refreshLogLevel: {},
            reload: {
                state = .stopped
                throw URLError(.networkConnectionLost)
            }
        )
        coordinator.onError = { errors.append($0) }

        let result = await coordinator.applySelection()
        #expect(result == .selected)
        #expect(errors.isEmpty)

        // When still ready, reload failures must still surface to `onError`.
        state = .ready
        let failing = SettingsChangeCoordinator(
            center: .init(),
            availability: { state },
            refreshLogLevel: {},
            reload: { throw URLError(.networkConnectionLost) }
        )
        failing.onError = { errors.append($0) }
        let failedResult = await failing.applySelection()
        #expect(failedResult == .failed)
        #expect(errors.count == 1)
    }
}

private final class DiagnosticProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.absoluteString == "https://check.example/", request.httpMethod == "HEAD",
              request.value(forHTTPHeaderField: "Cookie") == nil,
              let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
