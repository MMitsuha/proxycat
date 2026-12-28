import Foundation
import Testing
@testable import Library

struct WebsiteLatencyTests {
    @Test func disconnectedChecksRequireARefreshAndStopAfterOneRound() {
        var automatic = WebsiteLatency.Schedule(canMeasure: true, connected: false, manual: false, interval: .thirtySeconds)
        #expect(!automatic.shouldMeasure)
        #expect(automatic.nextDelay(after: [:]) == nil)
        var manual = WebsiteLatency.Schedule(canMeasure: true, connected: false, manual: true, interval: .thirtySeconds)
        #expect(manual.shouldMeasure)
        #expect(manual.nextDelay(after: [.google: .milliseconds(85)]) == nil)
        #expect(manual.nextDelay(after: [.google: .unavailable]) == nil)
    }

    @Test(arguments: [true, false])
    func hiddenOrTransitioningDashboardCannotStartProbes(manual: Bool) {
        for connected in [true, false] {
            var paused = WebsiteLatency.Schedule(canMeasure: false, connected: connected, manual: manual, interval: .oneMinute)
            #expect(!paused.shouldMeasure)
            #expect(paused.nextDelay(after: [:]) == nil)
        }
    }

    @Test(arguments: WebsiteLatency.Interval.allCases)
    func completeOutagesBackOffAndPartialRecoveryResetsDelay(interval: WebsiteLatency.Interval) {
        var schedule = WebsiteLatency.Schedule(canMeasure: true, connected: true, manual: false, interval: interval)
        #expect(schedule.shouldMeasure)
        let down = Dictionary(uniqueKeysWithValues: WebsiteLatency.Site.allCases.map { ($0, WebsiteLatency.Sample.unavailable) })
        for factor in [2, 4, 8, 16, 32, 64] {
            #expect(schedule.nextDelay(after: down) == .seconds(min(interval.rawValue * factor, 600)))
        }
        var partial = down
        partial[.cloudflare] = .milliseconds(132)
        #expect(schedule.nextDelay(after: partial) == .seconds(interval.rawValue))
        #expect(schedule.nextDelay(after: down) == .seconds(interval.rawValue * 2))
    }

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
