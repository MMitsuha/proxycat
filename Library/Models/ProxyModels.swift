import Foundation

public struct ProxyDelayPoint: Codable, Hashable, Sendable {
    public let time: String
    public let delay: Int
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
    public let fixed: String?
    public let testUrl: String?
    /// HTTP status range string (e.g. "200" or "200-299"). Optional — only
    /// URLTest/Fallback/LoadBalance emit it; Selector and leaf nodes don't.
    public let expectedStatus: String?
    public let hidden: Bool?
    public let udp: Bool?

    public var isGroup: Bool { all?.isEmpty == false }
    public var isSelector: Bool { type == "Selector" }
    public var isPinned: Bool { isSelectable && !isSelector && fixed?.isEmpty == false }

    /// Whether `PUT /proxies/{name}` accepts a manual selection (Selector,
    /// URLTest, Fallback). LoadBalance and leaf proxies are not selectable.
    public var isSelectable: Bool {
        type == "Selector" || type == "URLTest" || type == "Fallback"
    }
}

public struct ProxyProvider: Decodable, Sendable {
    public let name: String
    public let vehicleType: String
    public let proxies: [Proxy]?
    public let testUrl: String?
    public let expectedStatus: String?
    public let updatedAt: Date?

    public var nodes: [Proxy] { proxies ?? [] }
}
