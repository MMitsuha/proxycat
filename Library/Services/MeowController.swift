import Foundation

// MARK: - Wire envelopes

private struct ProxiesResponse: Decodable, Sendable {
    let proxies: [String: Proxy]
}

private struct ProxyProvidersResponse: Decodable, Sendable {
    let providers: [String: ProxyProvider]
}

private struct DelayResponse: Decodable, Sendable {
    let delay: Int
}

private struct ProxySelectionRequest: Encodable {
    let name: String
}

// MARK: - Errors

public enum MeowControllerError: LocalizedError {
    case requestFailed(status: Int, body: String)
    case transport(Error)
    case encoding(Error)
    case decoding(Error)

    public var errorDescription: String? {
        switch self {
        case .requestFailed(let status, let body):
            return "Controller returned HTTP \(status): \(body.prefix(160))"
        case .transport(let err):
            return err.localizedDescription
        case .encoding(let err):
            return "Could not encode controller request: \(err.localizedDescription)"
        case .decoding(let err):
            return "Could not decode controller response: \(err.localizedDescription)"
        }
    }
}

// MARK: - Client

/// Native UI requests use the private App Group socket independently of
/// the optional Web listener. Decoders are configured once before use.
public struct MeowController: @unchecked Sendable {
    public static let defaultTestURL = "https://www.gstatic.com/generate_204"
    public static let defaultTimeoutMs = 5000

    public let transport: any ControllerTransport
    private let decoder: JSONDecoder
    private let connectionsDecoder: JSONDecoder

    @MainActor
    public init(transport: any ControllerTransport) {
        self.transport = transport
        self.decoder = JSONDecoder()
        self.connectionsDecoder = Self.makeConnectionsDecoder()
    }

    @MainActor
    func appliedProfileID() async throws -> UUID? {
        let data = try await perform(method: "GET", path: "/proxycat/applied-profile", timeout: 3)
        return UUID(uuidString: String(decoding: data, as: UTF8.self))
    }

    /// `GET /proxies` → `{ "proxies": { name: Proxy } }`.
    @MainActor
    public func proxies() async throws(MeowControllerError) -> [String: Proxy] {
        try await get(ProxiesResponse.self, path: Self.makePath("proxies")).proxies
    }

    @MainActor
    public func proxyProviders() async throws(MeowControllerError) -> [String: ProxyProvider] {
        try await get(ProxyProvidersResponse.self, path: "/providers/proxies", using: connectionsDecoder).providers
    }

    /// The core lists group members by name. Ask the private command service
    /// for their providers only where a name maps to multiple proxies.
    @MainActor
    func groupMemberSources(_ names: Set<String>) async throws(MeowControllerError) -> [String: [String: [String]]] {
        guard !names.isEmpty else { return [:] }
        let body = try encode(names)
        let data = try await perform(method: "POST", path: "/proxycat/group-members", body: body, timeout: 5)
        guard !data.isEmpty else { return [:] }
        return try await decode([String: [String: [String]]].self, from: data)
    }

    /// `PUT /proxies/{group}` body `{"name": <node>}`. 204 on success.
    @MainActor
    public func select(group: String, name: String) async throws(MeowControllerError) {
        let body = try encode(ProxySelectionRequest(name: name))
        let path = Self.makePath("proxies/\(Self.percentEncodeSegment(group))")
        _ = try await perform(method: "PUT", path: path, body: body, timeout: 5)
    }

    @MainActor
    public func unpin(group: String) async throws(MeowControllerError) {
        let path = Self.makePath("proxies/\(Self.percentEncodeSegment(group))")
        _ = try await perform(method: "DELETE", path: path, timeout: 5)
    }

    @MainActor
    public func proxyDelay(
        name: String,
        provider: String? = nil,
        url: String,
        timeoutMs: Int,
        expectedStatus: String? = nil
    ) async throws(MeowControllerError) -> Int {
        let node = Self.percentEncodeSegment(name)
        let route = provider.map { "providers/proxies/\(Self.percentEncodeSegment($0))/\(node)/healthcheck" }
            ?? "proxies/\(node)/delay"
        let path = Self.makePath(
            route, queryItems: Self.delayQuery(url: url, timeout: timeoutMs, expected: expectedStatus)
        )
        return try await get(
            DelayResponse.self,
            path: path,
            timeout: max(20, TimeInterval(timeoutMs) / 1000 + 10)
        ).delay
    }

    @MainActor
    public func updateProxyProvider(name: String) async throws(MeowControllerError) {
        let path = Self.makePath("providers/proxies/\(Self.percentEncodeSegment(name))")
        _ = try await perform(method: "PUT", path: path, timeout: 30)
    }

    /// `GET /connections` → the live connection snapshot.
    @MainActor
    public func connections(timeout: TimeInterval = 5) async throws(MeowControllerError) -> ConnectionsSnapshot {
        try await get(
            ConnectionsSnapshot.self,
            path: Self.makePath("connections"),
            timeout: timeout,
            using: connectionsDecoder
        )
    }

    /// `DELETE /connections/{id}`. 204 on success.
    @MainActor
    public func closeConnection(id: String) async throws(MeowControllerError) {
        let path = Self.makePath("connections/\(Self.percentEncodeSegment(id))")
        _ = try await perform(method: "DELETE", path: path, timeout: 5)
    }

    /// `DELETE /connections`. 204 on success.
    @MainActor
    public func closeAllConnections() async throws(MeowControllerError) {
        _ = try await perform(method: "DELETE", path: Self.makePath("connections"), timeout: 5)
    }

    // MARK: - Path helpers

    private static func delayQuery(url: String, timeout: Int, expected: String?) -> [URLQueryItem] {
        var items = [
            URLQueryItem(name: "url", value: url),
            URLQueryItem(name: "timeout", value: String(timeout)),
        ]
        if let expected, !expected.isEmpty {
            items.append(URLQueryItem(name: "expected", value: expected))
        }
        return items
    }

    /// Builds a `/path[?query]` string for the HTTP request-target.
    /// Caller is responsible for percent-encoding any path segment that
    /// may contain reserved characters (use `percentEncodeSegment`).
    /// Query items are encoded by URLComponents.
    public static func makePath(_ path: String, queryItems: [URLQueryItem] = []) -> String {
        var s = "/" + path
        if !queryItems.isEmpty {
            var comps = URLComponents()
            comps.queryItems = queryItems
            if let q = comps.percentEncodedQuery, !q.isEmpty {
                // `URLComponents` leaves `+` unescaped in queries, while
                // form-urlencoded parsers (axum's `serde_urlencoded`) decode
                // `+` as a space.
                s += "?" + q.replacingOccurrences(of: "+", with: "%2B")
            }
        }
        return s
    }

    /// `urlPathAllowed` minus `/`, so a name containing `/`
    /// (e.g. proxy group `JP/Tokyo`) is encoded as one segment instead of two.
    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.urlPathAllowed
        set.remove("/")
        return set
    }()

    /// Same as `pathSegmentAllowed` without `.`, used when a segment is `.`
    /// or contains `..` (e.g. `HK..01`) so path normalization and traversal
    /// guards never misclassify it.
    private static let pathSegmentNoDotAllowed: CharacterSet = {
        var set = pathSegmentAllowed
        set.remove(".")
        return set
    }()

    /// Keep slashes in node and provider names inside one router segment, and
    /// escape dots in `.`, `..`, or names containing `..`.
    public static func percentEncodeSegment(_ s: String) -> String {
        let allowed = (s == "." || s.contains("..")) ? pathSegmentNoDotAllowed : pathSegmentAllowed
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    // MARK: - Private

    /// Connection start times and provider update times use RFC 3339
    /// with optional fractional seconds. `Date.ISO8601FormatStyle` is a
    /// `Sendable` value type safe to share across detached decoding tasks.
    private struct DateParsers: Sendable {
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

        func parse(_ value: String) -> Date? {
            (try? withFraction.parse(value)) ?? (try? plain.parse(value))
        }
    }

    private static let dateParsers = DateParsers()

    static func parseRFC3339Date(_ value: String) -> Date? {
        dateParsers.parse(value)
    }

    private static func makeConnectionsDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = dateParsers.parse(value) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unexpected date format: \(value)"
            )
        }
        return decoder
    }

    private func decode<T: Decodable & Sendable>(
        _ type: T.Type,
        from data: Data,
        using decoder: JSONDecoder? = nil
    ) async throws(MeowControllerError) -> T {
        do {
            return try await Task.detached { try (decoder ?? self.decoder).decode(type, from: data) }.value
        } catch {
            throw .decoding(error)
        }
    }

    private func encode<T: Encodable>(_ value: T) throws(MeowControllerError) -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw .encoding(error)
        }
    }

    @MainActor
    private func get<T: Decodable & Sendable>(
        _ type: T.Type,
        path: String,
        timeout: TimeInterval = 5,
        using decoder: JSONDecoder? = nil
    ) async throws(MeowControllerError) -> T {
        let data = try await perform(method: "GET", path: path, timeout: timeout)
        return try await decode(type, from: data, using: decoder)
    }

    @MainActor
    func perform(
        method: String,
        path: String,
        body: Data? = nil,
        timeout: TimeInterval
    ) async throws(MeowControllerError) -> Data {
        let request = ControllerHTTPRequest(method: method, path: path, body: body)
        let response: ControllerHTTPResponse
        do {
            response = try await transport.sendControllerRequest(request, timeout: timeout)
        } catch {
            throw MeowControllerError.transport(error)
        }
        guard response.isSuccess else {
            let bodyText = String(data: response.body, encoding: .utf8) ?? ""
            throw MeowControllerError.requestFailed(status: response.status, body: bodyText)
        }
        return response.body
    }
}
