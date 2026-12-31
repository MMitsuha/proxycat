import Foundation

// MARK: - Native REST models

public struct ProxyDelayPoint: Codable, Hashable, Sendable {
    public let time: String
    public let delay: Int
}

public struct ProxyHealth: Codable, Hashable, Sendable {
    public let history: [ProxyDelayPoint]?
}

public struct Proxy: Codable, Hashable, Sendable {
    public let name: String
    /// "Selector", "URLTest", "Direct", "Reject", "Fallback", "LoadBalance", ...
    public let type: String
    /// Currently selected child name (groups only).
    public let now: String?
    /// Child names (groups only).
    public let all: [String]?
    public let history: [ProxyDelayPoint]
    public let extra: [String: ProxyHealth]?
    public let fixed: String?
    public let testUrl: String?
    /// HTTP status range string (e.g. "200" or "200-299"). Optional — only
    /// URLTest/Fallback/LoadBalance emit it; Selector and leaf nodes don't.
    public let expectedStatus: String?
    public let timeout: Int?
    public let hidden: Bool?
    public let udp: Bool?
    public let xudp: Bool?
    public let tfo: Bool?

    public var isGroup: Bool { all?.isEmpty == false }
    public var isSelector: Bool { type == "Selector" }
    public var isPinned: Bool { isSelectable && !isSelector && fixed?.isEmpty == false }

    /// Whether `PUT /proxies/{name}` will accept a manual selection. Mirrors
    /// the backend's `outboundgroup.SelectAble` set (Selector, URLTest,
    /// Fallback). LoadBalance and leaf proxies are not selectable.
    public var isSelectable: Bool {
        type == "Selector" || type == "URLTest" || type == "Fallback"
    }
}

public struct ProxiesResponse: Codable, Sendable {
    public let proxies: [String: Proxy]
}

public struct ProxyProvider: Decodable, Sendable {
    public let name: String
    public let vehicleType: String
    public let proxies: [Proxy]?
    public let testUrl: String?
    public let expectedStatus: String?
    public let timeout: Int?
    public let updatedAt: Date?

    public var nodes: [Proxy] { proxies ?? [] }
}

private struct ProxyProvidersResponse: Decodable, Sendable {
    let providers: [String: ProxyProvider]
}

public struct DelayResponse: Codable, Sendable {
    public let delay: Int
}

// MARK: - Errors

public enum MeowControllerError: LocalizedError {
    case requestFailed(status: Int, body: String)
    case transport(Error)
    case encoding(Error)
    case decoding(Error)
    case invalidResponse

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
        case .invalidResponse:
            return "Controller returned a non-HTTP response"
        }
    }
}

// MARK: - Client

/// Native UI requests use the private App Group socket independently of
/// the optional Web listener. Decoders are configured once before use.
public struct MeowController: @unchecked Sendable {
    public static let defaultTestURL = "https://www.gstatic.com/generate_204"
    public static let defaultTimeoutMs = 5000
    public static let connectionsPollIntervalMs = 1_000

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
        let data: Data
        do {
            data = try await perform(method: "POST", path: "/proxycat/group-members", body: body, timeout: 5)
        } catch .requestFailed(status: 404, body: _) {
            // Without source evidence, leave ambiguous members unattributed.
            return [:]
        }
        guard !data.isEmpty else { return [:] }
        return try await decode([String: [String: [String]]].self, from: data)
    }

    /// `PUT /proxies/{group}` body `{"name": <node>}`. 204 on success.
    @MainActor
    public func select(group: String, name: String) async throws(MeowControllerError) {
        let body = try encode(ProxySelectionRequest(name: name))
        let path = Self.makePath("proxies/\(Self.percentEncodeSegment(group))")
        _ = try await perform(
            method: "PUT",
            path: path,
            contentType: "application/json",
            body: body,
            timeout: 5
        )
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

    /// `GET /group/{name}/delay?url=&timeout=&expected=` → `{ name: delay }`
    /// map. We re-fetch `/proxies` after this to pick up updated histories.
    /// `url`/`timeoutMs` fall back to `defaultTestURL`/`defaultTimeoutMs`
    /// when nil so callers can pass through the group's own settings
    /// straight from the `/proxies` response (testUrl/timeout are optional
    /// in the group response).
    @MainActor
    public func groupDelay(
        name: String,
        url: String? = nil,
        timeoutMs: Int? = nil,
        expectedStatus: String? = nil
    ) async throws(MeowControllerError) -> [String: Int] {
        let resolvedURL = url?.nonEmpty ?? Self.defaultTestURL
        let resolvedTimeout = timeoutMs ?? Self.defaultTimeoutMs
        let path = Self.makePath(
            "group/\(Self.percentEncodeSegment(name))/delay",
            queryItems: Self.delayQuery(url: resolvedURL, timeout: resolvedTimeout, expected: expectedStatus)
        )
        let timeout = max(30, TimeInterval(resolvedTimeout) / 500 + 10)
        return try await get([String: Int].self, path: path, timeout: timeout)
    }

    /// `GET /connections?interval=1000` → the live connection snapshot.
    /// The server also ignores the interval for non-upgraded requests, so
    /// this is a plain poll; the `interval` query keeps the wire shape
    /// identical to the WebSocket cadence the UI used previously.
    @MainActor
    public func connections(timeout: TimeInterval = 5) async throws(MeowControllerError) -> ConnectionsSnapshot {
        let path = Self.makePath(
            "connections",
            queryItems: [URLQueryItem(name: "interval", value: String(Self.connectionsPollIntervalMs))]
        )
        return try await get(ConnectionsSnapshot.self, path: path, timeout: timeout, using: connectionsDecoder)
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
        contentType: String? = nil,
        body: Data? = nil,
        timeout: TimeInterval
    ) async throws(MeowControllerError) -> Data {
        let request = ControllerHTTPRequest(
            method: method,
            path: path,
            contentType: contentType,
            body: body
        )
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

private struct ProxySelectionRequest: Encodable {
    let name: String
}
