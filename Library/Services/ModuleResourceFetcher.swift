import Foundation

/// Downloads use an isolated session. Foreground refreshes may redirect
/// only within the original HTTPS origin.
final class ModuleResourceFetcher: NSObject, URLSessionTaskDelegate {
    private let pinnedURL: URL?

    init(pinnedURL: URL?) {
        self.pinnedURL = pinnedURL
    }

    static func checkedURL(_ address: String) throws -> URL {
        guard var parts = URLComponents(string: address), parts.scheme?.lowercased() == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              (1...65535).contains(parts.port ?? 443) else {
            throw ModuleStoreError.invalidURL
        }
        parts.scheme = "https"
        parts.host = host.lowercased()
        parts.fragment = nil
        if parts.port == 443 { parts.port = nil }
        if parts.path.isEmpty { parts.path = "/" }
        guard let url = parts.url else { throw ModuleStoreError.invalidURL }
        return url.standardized
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        guard let target = request.url, (try? Self.checkedURL(target.absoluteString)) != nil else { return nil }
        if let pinnedURL, target.host?.lowercased() != pinnedURL.host?.lowercased() ||
            (target.port ?? 443) != (pinnedURL.port ?? 443) {
            return nil
        }
        return request
    }

    static func fetch(_ url: URL, limit: Int, automatic: Bool) async throws -> Data {
        let url = try checkedURL(url.absoluteString)
        let session = URLSession(configuration: .ephemeralNoStorage(requestTimeout: 30, resourceTimeout: 60))
        defer { session.invalidateAndCancel() }
        let policy = ModuleResourceFetcher(pinnedURL: automatic ? url : nil)
        let (bytes, response) = try await session.bytes(from: url, delegate: policy)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else { throw ProfileError.httpStatus(response.statusCode) }
        guard response.expectedContentLength <= limit else { throw ModuleStoreError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < limit else { throw ModuleStoreError.tooLarge }
            data.append(byte)
        }
        guard !data.isEmpty else { throw ProfileError.emptyResponse }
        return data
    }
}
