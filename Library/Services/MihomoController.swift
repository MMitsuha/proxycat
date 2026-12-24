import Foundation

// MARK: - Models (mirror mihomo's REST shapes; see hub/route/proxies.go)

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

public struct ProxiesResponse: Codable {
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

private struct ProxyProvidersResponse: Decodable {
    let providers: [String: ProxyProvider]
}

public struct DelayResponse: Codable {
    public let delay: Int
}

// MARK: - Errors

public enum MihomoControllerError: LocalizedError {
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

/// Talks to mihomo's external-controller through the command IPC channel.
/// The Network Extension still binds mihomo's REST controller to a private
/// App-Group Unix socket, but the host app no longer dials or parses that
/// socket directly. Instead, `CommandClient` forwards these requests over
/// gRPC and the Go side uses the standard `net/http` client against the
/// controller socket. Loopback HTTP (port 9090) still exists for the in-app
/// metacubexd web view, but the host's native UI never touches it.
///
/// `@unchecked Sendable` because JSONDecoder isn't formally Sendable but
/// our instance is configured once at init and used read-only thereafter.
public struct MihomoController: @unchecked Sendable {
    /// Match `C.DefaultTestURL` in mihomo (constant/adapters.go). Selector
    /// groups whose test URL equals the default omit `testUrl` from their
    /// JSON (adapter/outboundgroup/selector.go), so a nil `Proxy.testUrl`
    /// means "use mihomo's default" — falling back to `http` here would
    /// quietly probe a different scheme than the configured/default.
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
    public func proxies() async throws(MihomoControllerError) -> [String: Proxy] {
        let data = try await perform(method: "GET", path: Self.makePath("proxies"), timeout: 5)
        do {
            return try decoder.decode(ProxiesResponse.self, from: data).proxies
        } catch {
            throw MihomoControllerError.decoding(error)
        }
    }

    @MainActor
    public func proxyProviders() async throws(MihomoControllerError) -> [String: ProxyProvider] {
        let data = try await perform(method: "GET", path: "/providers/proxies", timeout: 5)
        do {
            return try connectionsDecoder.decode(ProxyProvidersResponse.self, from: data).providers
        } catch {
            throw MihomoControllerError.decoding(error)
        }
    }

    /// The core lists group members by name. Ask the private command service
    /// for their providers only where a name maps to multiple proxies.
    @MainActor
    func groupMemberSources(_ names: Set<String>) async throws(MihomoControllerError) -> [String: [String: [String]]] {
        guard !names.isEmpty else { return [:] }
        let body: Data
        do {
            body = try JSONEncoder().encode(names)
        } catch {
            throw .encoding(error)
        }
        let data: Data
        do {
            data = try await perform(method: "POST", path: "/proxycat/group-members", body: body, timeout: 5)
        } catch .requestFailed(status: 404, body: _) {
            // The tunnel may still be running the version from before an app update.
            return [:]
        }
        guard !data.isEmpty else { return [:] }
        do {
            return try decoder.decode([String: [String: [String]]].self, from: data)
        } catch {
            throw .decoding(error)
        }
    }

    /// `PUT /proxies/{group}` body `{"name": <node>}`. 204 on success.
    @MainActor
    public func select(group: String, name: String) async throws(MihomoControllerError) {
        let body: Data
        do {
            body = try JSONEncoder().encode(ProxySelectionRequest(name: name))
        } catch {
            throw MihomoControllerError.encoding(error)
        }
        let path = Self.makePath("proxies/\(Self.percentEncodeSegment(group))")
        _ = try await perform(
            method: "PUT",
            path: path,
            headers: [("Content-Type", "application/json")],
            body: body,
            timeout: 5
        )
    }

    @MainActor
    public func unpin(group: String) async throws(MihomoControllerError) {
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
    ) async throws(MihomoControllerError) -> Int {
        let node = Self.percentEncodeSegment(name)
        let route = provider.map { "providers/proxies/\(Self.percentEncodeSegment($0))/\(node)/healthcheck" }
            ?? "proxies/\(node)/delay"
        let path = Self.makePath(
            route, queryItems: Self.delayQuery(url: url, timeout: timeoutMs, expected: expectedStatus)
        )
        let data = try await perform(
            method: "GET", path: path, timeout: max(20, TimeInterval(timeoutMs) / 1000 + 10)
        )
        do {
            return try decoder.decode(DelayResponse.self, from: data).delay
        } catch {
            throw MihomoControllerError.decoding(error)
        }
    }

    @MainActor
    public func updateProxyProvider(name: String) async throws(MihomoControllerError) {
        let path = Self.makePath("providers/proxies/\(Self.percentEncodeSegment(name))")
        _ = try await perform(method: "PUT", path: path, timeout: 30)
    }

    /// `GET /group/{name}/delay?url=&timeout=&expected=` → `{ name: delay }`
    /// map. We re-fetch `/proxies` after this to pick up updated histories.
    /// `url`/`timeoutMs` fall back to `defaultTestURL`/`defaultTimeoutMs`
    /// when nil so callers can pass through the group's own settings
    /// straight from the `/proxies` response (testUrl/timeout are optional
    /// in mihomo's marshaller — Selector omits them when at the default).
    @MainActor
    public func groupDelay(
        name: String,
        url: String? = nil,
        timeoutMs: Int? = nil,
        expectedStatus: String? = nil
    ) async throws(MihomoControllerError) -> [String: Int] {
        let resolvedURL: String
        if let url, !url.isEmpty {
            resolvedURL = url
        } else {
            resolvedURL = Self.defaultTestURL
        }
        let resolvedTimeout = timeoutMs ?? Self.defaultTimeoutMs
        let path = Self.makePath(
            "group/\(Self.percentEncodeSegment(name))/delay",
            queryItems: Self.delayQuery(url: resolvedURL, timeout: resolvedTimeout, expected: expectedStatus)
        )
        let timeout = max(30, TimeInterval(resolvedTimeout) / 500 + 10)
        let data = try await perform(method: "GET", path: path, timeout: timeout)
        do {
            return try decoder.decode([String: Int].self, from: data)
        } catch {
            throw MihomoControllerError.decoding(error)
        }
    }

    /// `GET /connections?interval=1000` → the live connection snapshot.
    /// The server also ignores the interval for non-upgraded requests, so
    /// this is a plain poll; the `interval` query keeps the wire shape
    /// identical to the WebSocket cadence the UI used previously.
    @MainActor
    public func connections(timeout: TimeInterval = 5) async throws(MihomoControllerError) -> ConnectionsSnapshot {
        let path = Self.makePath(
            "connections",
            queryItems: [URLQueryItem(name: "interval", value: String(Self.connectionsPollIntervalMs))]
        )
        let data = try await perform(method: "GET", path: path, timeout: timeout)
        do {
            return try connectionsDecoder.decode(ConnectionsSnapshot.self, from: data)
        } catch {
            throw MihomoControllerError.decoding(error)
        }
    }

    /// `DELETE /connections/{id}`. 204 on success.
    @MainActor
    public func closeConnection(id: String) async throws(MihomoControllerError) {
        let path = Self.makePath("connections/\(Self.percentEncodeSegment(id))")
        _ = try await perform(method: "DELETE", path: path, timeout: 5)
    }

    /// `DELETE /connections`. 204 on success.
    @MainActor
    public func closeAllConnections() async throws(MihomoControllerError) {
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
                s += "?" + q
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

    /// Percent-encode a single URL path segment. mihomo's `parseProxyName`
    /// middleware (hub/route/common.go) round-trips the encoding via
    /// `url.PathUnescape`, and chi's `{name}` token doesn't span `/`, so
    /// any `/` inside the name must be `%2F` to land in the right route.
    public static func percentEncodeSegment(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? s
    }

    // MARK: - Private

    /// mihomo emits RFC3339Nano (Go's default `time.Time` JSON encoding).
    /// The fractional-seconds formatter handles today's payloads; the
    /// plain formatter is the rare whole-second fallback.
    private struct DateParsers: @unchecked Sendable {
        let withFraction: ISO8601DateFormatter
        let plain: ISO8601DateFormatter

        init() {
            let withFraction = ISO8601DateFormatter()
            withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            self.withFraction = withFraction

            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            self.plain = plain
        }

        func parse(_ value: String) -> Date? {
            withFraction.date(from: value) ?? plain.date(from: value)
        }
    }

    private static func makeConnectionsDecoder() -> JSONDecoder {
        let parsers = DateParsers()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let value = try container.decode(String.self)
            if let date = parsers.parse(value) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "unexpected date format: \(value)"
            )
        }
        return decoder
    }

    @MainActor
    func perform(
        method: String,
        path: String,
        headers: [(String, String)] = [],
        body: Data? = nil,
        timeout: TimeInterval
    ) async throws(MihomoControllerError) -> Data {
        let contentType = headers.first {
            $0.0.caseInsensitiveCompare("Content-Type") == .orderedSame
        }?.1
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
            throw MihomoControllerError.transport(error)
        }
        guard response.isSuccess else {
            let bodyText = String(data: response.body, encoding: .utf8) ?? ""
            throw MihomoControllerError.requestFailed(status: response.status, body: bodyText)
        }
        return response.body
    }
}

private struct ProxySelectionRequest: Encodable {
    let name: String
}
