import Foundation

public enum WebsiteLatency {
    public enum Site: String, CaseIterable, Sendable {
        case bilibili, douyin, google, cloudflare

        fileprivate var url: URL {
            switch self {
            case .bilibili: URL(string: "https://www.bilibili.com/robots.txt")!
            case .douyin: URL(string: "https://www.douyin.com/robots.txt")!
            case .google: URL(string: "https://www.gstatic.com/generate_204")!
            case .cloudflare: URL(string: "https://cp.cloudflare.com/")!
            }
        }

        fileprivate var expectedStatus: Int {
            switch self {
            case .bilibili, .douyin: 200
            case .google, .cloudflare: 204
            }
        }
    }

    public enum Sample: Equatable, Sendable {
        case milliseconds(Int)
        case unavailable
    }

    public enum Interval: Int, CaseIterable, Sendable {
        case thirtySeconds = 30
        case oneMinute = 60
        case fiveMinutes = 300
    }

    /// One dashboard task owns one schedule. A manual check while disconnected
    /// must not start a polling loop or survive a visibility/route change.
    public struct Schedule: Sendable {
        public let shouldMeasure: Bool
        private let interval: Interval?
        private var delaySeconds: Int

        public init(canMeasure: Bool, connected: Bool, manual: Bool, interval: Interval) {
            shouldMeasure = canMeasure && (connected || manual)
            self.interval = canMeasure && connected ? interval : nil
            delaySeconds = interval.rawValue
        }

        public mutating func nextDelay(after samples: [Site: Sample]) -> Duration? {
            guard let interval else { return nil }
            // One blocked site shouldn't slow down healthy sites. Back off only
            // on complete outages and reset as soon as a probe succeeds.
            if samples.values.contains(where: { $0 != .unavailable }) {
                delaySeconds = interval.rawValue
            } else {
                delaySeconds = min(delaySeconds * 2, 600)
            }
            return .seconds(delaySeconds)
        }
    }

    public static func measureAll() async throws -> [Site: Sample] {
        // A new session keeps each round on the current network route.
        let session = URLSession(configuration: .ephemeralNoStorage(requestTimeout: 5))
        defer { session.invalidateAndCancel() }
        return try await measureAll(using: session)
    }

    static func measureAll(using session: URLSession) async throws -> [Site: Sample] {
        try await withThrowingTaskGroup(of: (Site, Sample).self) { group in
            for site in Site.allCases {
                group.addTask {
                    (site, try await measure(site, using: session))
                }
            }

            var samples: [Site: Sample] = [:]
            for try await (site, sample) in group {
                samples[site] = sample
            }
            try Task.checkCancellation()
            return samples
        }
    }

    private static func measure(_ site: Site, using session: URLSession) async throws -> Sample {
        try Task.checkCancellation()
        let url = site.url
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let start = ContinuousClock.now

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.url?.host == url.host,
                  http.statusCode == site.expectedStatus else {
                return .unavailable
            }
            return .milliseconds(NetworkDiagnostics.elapsed(since: start))
        } catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }
}
