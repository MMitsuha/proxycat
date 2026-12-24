import Foundation
import Network

/// A report intentionally cannot contain a host, address, node name,
/// response body, error description, or any other free-form input.
public struct NetworkReport: Sendable {
    public enum Check: Sendable, Hashable {
        case path, vpn, controller, systemDNS, coreDNS, https, proxyGroup, direct
    }

    public enum Outcome: Sendable, Equatable {
        case passed, failed, skipped, timedOut, noAddress, refused, tls, http(Int)

        public var isFailure: Bool {
            switch self {
            case .passed, .skipped: false
            case .http(let code): !(200..<400).contains(code)
            default: true
            }
        }
    }

    public struct Result: Identifiable, Sendable {
        public let id: Check
        public let outcome: Outcome
        public let milliseconds: Int?

        init(_ check: Check, _ outcome: Outcome, _ milliseconds: Int? = nil) {
            id = check
            self.outcome = outcome
            self.milliseconds = milliseconds
        }
    }

    public struct Path: Sendable {
        public let kind: NetworkEvent.Path
        public let ipv4: Bool
        public let ipv6: Bool
    }

    public struct Timings: Sendable {
        public let dns, connection, tls, firstByte: Int?

        static func duration(_ start: Date?, _ end: Date?) -> Int? {
            guard let start, let end, end >= start else { return nil }
            return Int((end.timeIntervalSince(start) * 1_000).rounded())
        }

        init(_ metrics: URLSessionTaskTransactionMetrics) {
            dns = Self.duration(metrics.domainLookupStartDate, metrics.domainLookupEndDate)
            connection = Self.duration(metrics.connectStartDate, metrics.secureConnectionStartDate ?? metrics.connectEndDate)
            tls = Self.duration(metrics.secureConnectionStartDate, metrics.secureConnectionEndDate)
            firstByte = Self.duration(metrics.requestStartDate, metrics.responseStartDate)
        }
    }

    public let path: Path?
    public let results: [Result]
    public let timings: Timings?
    public var firstIssue: Check? { results.first(where: { $0.outcome.isFailure })?.id }
}

public enum NetworkDiagnostics {
    /// HTTPS requests are always explicit, cookie-free and limited to the
    /// origin. Refuse userinfo, paths and query strings instead of sharing them
    /// with the test endpoints or retaining them in the core's delay history.
    public static func target(_ value: String) -> URL? {
        guard let name = DNSLookup.name(value), name.contains("."), !name.contains("_"),
              !DNSLookup.isAddress(name), name.utf8.contains(where: { (97...122).contains($0) }) else { return nil }
        return URL(string: "https://\(name)/")
    }

    public static func elapsed(since start: ContinuousClock.Instant) -> Int {
        let parts = start.duration(to: .now).components
        return max(1, Int(parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000))
    }

    private static func path() async -> NetworkReport.Path? {
        let monitor = NWPathMonitor()
        let (stream, output) = AsyncStream<NetworkReport.Path>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { path in
            if let kind = NetworkEvent.Path(path) {
                output.yield(.init(kind: kind, ipv4: path.supportsIPv4, ipv6: path.supportsIPv6))
            }
            output.finish()
        }
        monitor.start(queue: .global(qos: .userInitiated))
        defer { monitor.cancel() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { output.finish() }
        for await snapshot in stream { return snapshot }
        return nil
    }

    static func failure(_ error: Error) -> NetworkReport.Outcome {
        switch error {
        case MihomoControllerError.requestFailed(status: 504, body: _): return .timedOut
        case let url as URLError:
            switch url.code {
            case .timedOut: return .timedOut
            case .cannotFindHost, .dnsLookupFailed: return .noAddress
            case .cannotConnectToHost: return .refused
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasUnknownRoot,
                 .serverCertificateNotYetValid, .serverCertificateHasBadDate: return .tls
            default: break
            }
        default: break
        }
        return .failed
    }

    static func website(_ url: URL, configuration: URLSessionConfiguration = .ephemeral) async
        -> (NetworkReport.Result, NetworkReport.Timings?) {
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 8
        configuration.timeoutIntervalForRequest = 6
        let delegate = ProbeDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "HEAD"
        let start = ContinuousClock.now
        let outcome: NetworkReport.Outcome
        do {
            let (_, response) = try await session.data(for: request)
            if let response = response as? HTTPURLResponse {
                outcome = .http(response.statusCode)
            } else {
                outcome = .failed
            }
        } catch {
            outcome = failure(error)
        }
        return (.init(.https, outcome, elapsed(since: start)), delegate.timings)
    }

    @MainActor
    public static func run(host: String, vpnConnected: Bool, controller: MihomoController?,
                           group: String?, direct: Bool,
                           progress: (NetworkReport.Check) -> Void = { _ in }) async throws -> NetworkReport {
        guard let url = target(host), let name = url.host else { throw URLError(.badURL) }
        progress(.path)
        let snapshot = await path()
        try Task.checkCancellation()
        var results: [NetworkReport.Result] = [
            .init(.path, snapshot.map { $0.kind.isAvailable ? .passed : .failed } ?? .skipped),
            .init(.vpn, vpnConnected ? .passed : .skipped),
            .init(.controller, controller != nil ? .passed : vpnConnected ? .failed : .skipped)
        ]
        progress(.systemDNS)
        let start = ContinuousClock.now
        do {
            _ = try await DNSLookup.system(name)
            results.append(.init(.systemDNS, .passed, elapsed(since: start)))
        } catch {
            results.append(.init(.systemDNS, failure(error), elapsed(since: start)))
        }
        try Task.checkCancellation()
        if let controller {
            progress(.coreDNS)
            let start = ContinuousClock.now
            do {
                var answer = try await controller.queryDNS(name: name, type: .a)
                if answer.status == 0, !answer.hasAddress {
                    try Task.checkCancellation()
                    answer = try await controller.queryDNS(name: name, type: .aaaa)
                }
                results.append(.init(.coreDNS, answer.hasAddress ? .passed : .noAddress, elapsed(since: start)))
            } catch {
                results.append(.init(.coreDNS, failure(error), elapsed(since: start)))
            }
        }
        try Task.checkCancellation()
        progress(.https)
        let (web, timings) = await website(url)
        results.append(web)
        if let controller {
            for (check, proxy) in [(NetworkReport.Check.proxyGroup, group), (.direct, direct ? "DIRECT" : nil)] {
                try Task.checkCancellation()
                guard let proxy, !proxy.isEmpty else { continue }
                progress(check)
                do {
                    let delay = try await controller.proxyDelay(name: proxy, url: url.absoluteString, timeoutMs: 5_000)
                    results.append(.init(check, delay > 0 ? .passed : .failed, delay))
                } catch {
                    results.append(.init(check, failure(error)))
                }
            }
        }
        try Task.checkCancellation()
        return .init(path: snapshot, results: results, timings: timings)
    }
}

private final class ProbeDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var snapshot: NetworkReport.Timings?
    var timings: NetworkReport.Timings? { lock.withLock { snapshot } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.withLock { snapshot = metrics.transactionMetrics.last.map(NetworkReport.Timings.init) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
