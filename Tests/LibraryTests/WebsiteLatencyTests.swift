import Foundation
import Testing
@testable import Library

struct WebsiteLatencyTests {
    @Test func failedProbesDoNotMaskOtherSitesOrCountAnUnexpectedResponseAsSuccess() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProbeProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let samples = try await WebsiteLatency.measureAll(using: session)

        guard case let .milliseconds(bilibili)? = samples[.bilibili],
              case let .milliseconds(cloudflare)? = samples[.cloudflare] else {
            Issue.record("The successful probes did not return latency values")
            return
        }
        #expect(bilibili > 0)
        #expect(cloudflare > 0)
        #expect(samples[.douyin] == .unavailable)
        #expect(samples[.google] == .unavailable)
    }
}

private final class ProbeProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let status: Int
        switch url.host {
        case "www.bilibili.com", "www.gstatic.com":
            status = 200
        case "cp.cloudflare.com":
            status = 204
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
