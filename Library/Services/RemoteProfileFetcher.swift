import Foundation
import os

/// Fetches subscription YAML from a remote URL.
///
/// Sets a `clash.meta` User-Agent because most subscription providers
/// use it to select the YAML version of a subscription.
public enum RemoteProfileFetcher {
    /// Matches `libmeow`'s 32 MiB profile output limit so unbounded responses
    /// cannot exhaust memory.
    static let maxResponseBytes = 32 * 1024 * 1024

    private struct ProtocolClassBox: @unchecked Sendable {
        let protocolClass: AnyClass
    }

    private static let registeredProtocols = OSAllocatedUnfairLock(initialState: [ProtocolClassBox]())

    static func registerProtocolClass(_ protocolClass: AnyClass) {
        registeredProtocols.withLock { list in
            if !list.contains(where: { $0.protocolClass === protocolClass }) {
                list.insert(ProtocolClassBox(protocolClass: protocolClass), at: 0)
            }
        }
    }

    static func unregisterProtocolClass(_ protocolClass: AnyClass) {
        registeredProtocols.withLock { list in
            list.removeAll { $0.protocolClass === protocolClass }
        }
    }

    public static func fetch(_ url: URL) async throws -> String {
        try await download(url).yaml
    }

    static func download(
        _ url: URL,
        maxBytes: Int = maxResponseBytes,
        configuration: URLSessionConfiguration? = nil
    ) async throws -> (yaml: String, usage: SubscriptionUsage) {
        let scheme = try validatedScheme(for: url)

        var request = URLRequest(url: url)
        request.setValue("clash.meta", forHTTPHeaderField: "User-Agent")
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30

        let sessionConfiguration = configuration ?? makeConfiguration()
        let session = URLSession(configuration: sessionConfiguration)
        defer { session.finishTasksAndInvalidate() }

        let delegate = RedirectPolicyDelegate(startedWithHTTPS: scheme == "https")
        let bytes: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (bytes, response) = try await session.bytes(for: request, delegate: delegate)
        } catch {
            if delegate.didRejectRedirect {
                throw ProfileError.invalidURL
            }
            throw error
        }
        guard !delegate.didRejectRedirect else {
            bytes.task.cancel()
            throw ProfileError.invalidURL
        }
        guard let http = response as? HTTPURLResponse else {
            bytes.task.cancel()
            throw URLError(.badServerResponse)
        }
        guard (200..<300).contains(http.statusCode) else {
            bytes.task.cancel()
            throw ProfileError.httpStatus(http.statusCode)
        }
        if http.expectedContentLength > Int64(maxBytes) {
            bytes.task.cancel()
            throw URLError(.dataLengthExceedsMaximum)
        }

        var data = Data()
        if http.expectedContentLength > 0 {
            data.reserveCapacity(min(Int(http.expectedContentLength), 1024 * 1024))
        }
        for try await byte in bytes {
            try Task.checkCancellation()
            if data.count >= maxBytes {
                bytes.task.cancel()
                throw URLError(.dataLengthExceedsMaximum)
            }
            data.append(byte)
        }

        guard !data.isEmpty else { throw ProfileError.emptyResponse }
        let header = http.value(forHTTPHeaderField: "Subscription-Userinfo")
        let yaml = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return (yaml, SubscriptionUsage(header: header))
    }

    static func validatedScheme(for url: URL) throws -> String {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty
        else {
            throw ProfileError.invalidURL
        }
        return scheme
    }

    private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeralNoStorage(
            requestTimeout: 30,
            resourceTimeout: 60
        )
        let extra = registeredProtocols.withLock { $0.map(\.protocolClass) }
        if !extra.isEmpty {
            configuration.protocolClasses = extra + (configuration.protocolClasses ?? [])
        }
        return configuration
    }
}

private final class RedirectPolicyDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private struct State {
        var usedHTTPS: Bool
        var rejectedRedirect = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(startedWithHTTPS: Bool) {
        self.state = OSAllocatedUnfairLock(initialState: State(usedHTTPS: startedWithHTTPS))
    }

    var didRejectRedirect: Bool {
        state.withLock(\.rejectedRedirect)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let target = request.url,
              let targetScheme = try? RemoteProfileFetcher.validatedScheme(for: target)
        else {
            state.withLock { $0.rejectedRedirect = true }
            task.cancel()
            return nil
        }

        let responseWasHTTPS = response.url?.scheme?.lowercased() == "https"
        let allowed = state.withLock { s -> Bool in
            if responseWasHTTPS {
                s.usedHTTPS = true
            }
            if s.usedHTTPS && targetScheme != "https" {
                s.rejectedRedirect = true
                return false
            }
            if targetScheme == "https" {
                s.usedHTTPS = true
            }
            return true
        }
        guard allowed else {
            task.cancel()
            return nil
        }

        var redirected = request
        redirected.setValue("clash.meta", forHTTPHeaderField: "User-Agent")
        redirected.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return redirected
    }
}
