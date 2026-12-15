import Foundation

/// Resources use an isolated session. The same HTTPS policy applies to redirects
/// and to script links discovered inside an imported module.
final class ModuleResourceFetcher: NSObject, URLSessionTaskDelegate {
    private let pinnedURL: URL?

    private init(pinnedURL: URL?) {
        self.pinnedURL = pinnedURL
    }

    static func checkedURL(_ address: String) throws -> URL {
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else {
            throw ModuleStoreError.invalidURL
        }
        return url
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
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let policy = ModuleResourceFetcher(pinnedURL: automatic ? url : nil)
        let (bytes, response) = try await session.bytes(from: url, delegate: policy)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200..<300).contains(response.statusCode) else { throw ProfileError.httpStatus(response.statusCode) }
        guard response.expectedContentLength <= limit else { throw ModuleStoreError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw ModuleStoreError.tooLarge }
            data.append(byte)
        }
        guard !data.isEmpty else { throw ProfileError.emptyResponse }
        return data
    }
}
