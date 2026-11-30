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

    public static func measureAll() async throws -> [Site: Sample] {
        // A new session keeps each round on the current network route.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        let session = URLSession(configuration: configuration)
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
            let elapsed = start.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            return .milliseconds(max(1, Int(milliseconds)))
        } catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }
}
