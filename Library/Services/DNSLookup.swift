import Darwin
import Foundation
import Network

public enum DNSRecordType: String, CaseIterable, Sendable {
    case a = "A", aaaa = "AAAA", cname = "CNAME", txt = "TXT", mx = "MX", ns = "NS", srv = "SRV", https = "HTTPS"

    public var isAddress: Bool { self == .a || self == .aaaa }
    public static func name(for code: Int) -> String {
        switch code {
        case 1: "A"
        case 2: "NS"
        case 5: "CNAME"
        case 6: "SOA"
        case 15: "MX"
        case 16: "TXT"
        case 28: "AAAA"
        case 33: "SRV"
        case 65: "HTTPS"
        default: "TYPE\(code)"
        }
    }
}

public struct DNSResponse: Decodable, Sendable {
    public struct Record: Decodable, Sendable {
        public let name: String
        public let type: Int
        public let ttl: UInt32
        public let data: String

        enum CodingKeys: String, CodingKey {
            case name, type, data, ttl = "TTL"
        }
    }

    public let status: Int
    public let truncated: Bool
    public let answers: [Record]?
    public let authority: [Record]?

    enum CodingKeys: String, CodingKey {
        case status = "Status", truncated = "TC", answers = "Answer", authority = "Authority"
    }

    public var statusText: String {
        switch status {
        case 0: "NOERROR"
        case 1: "FORMERR"
        case 2: "SERVFAIL"
        case 3: "NXDOMAIN"
        case 4: "NOTIMP"
        case 5: "REFUSED"
        default: "RCODE \(status)"
        }
    }

    public var hasAddress: Bool {
        status == 0 && answers?.contains(where: { $0.type == 1 || $0.type == 28 }) == true
    }
}

public struct DNSMapping: Decodable, Sendable {
    public let enabled: Bool
    public let fake: Bool
    public let host: String
}

public enum DNSLookup {
    /// Accept DNS labels (including service names for SRV/TXT), never a URL,
    /// credentials, escaped query items or an arbitrary controller path.
    public static func name(_ input: String) -> String? {
        var value = input.trimmed.lowercased()
        if value.hasSuffix(".") { value.removeLast() }
        guard !value.isEmpty, value.utf8.count <= 253,
              value.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
              }) else { return nil }
        return value
    }

    public static func isAddress(_ input: String) -> Bool {
        !input.contains("%") && (IPv4Address(input) != nil || IPv6Address(input) != nil)
    }

    // Keep blocking system resolution off both the main actor and the
    // cooperative executor. A concurrent queue prevents one stalled
    // `getaddrinfo()` call from head-of-line blocking subsequent queries,
    // while the semaphore bounds the total blocked threads under stalls.
    private static let queue = DispatchQueue(
        label: "io.proxycat.system-dns",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let concurrencyLimit = DispatchSemaphore(value: 8)

    public static func system(_ host: String, type: DNSRecordType? = nil) async throws -> [String] {
        try await system(host, type: type, timeout: 6, resolve: addresses)
    }

    static func system(
        _ host: String,
        type: DNSRecordType? = nil,
        timeout: TimeInterval = 6,
        resolve: @escaping @Sendable (String, Int32) -> [String] = addresses
    ) async throws -> [String] {
        guard let host = name(host), type?.isAddress != false else { throw URLError(.badURL) }
        try Task.checkCancellation()
        let (results, continuation) = AsyncStream<[String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let deadline = DispatchTime.now() + timeout
        let family: Int32 = type == .a ? AF_INET : type == .aaaa ? AF_INET6 : AF_UNSPEC
        queue.async {
            defer { continuation.finish() }
            guard concurrencyLimit.wait(timeout: deadline) == .success else { return }
            defer { concurrencyLimit.signal() }
            guard .now() < deadline else { return }
            continuation.yield(resolve(host, family))
        }
        let timeoutWork = DispatchWorkItem { continuation.finish() }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline, execute: timeoutWork)
        defer { timeoutWork.cancel() }
        for await addresses in results {
            try Task.checkCancellation()
            guard !addresses.isEmpty else { throw URLError(.cannotFindHost) }
            return addresses
        }
        try Task.checkCancellation()
        throw URLError(.timedOut)
    }

    private static func addresses(host: String, family: Int32) -> [String] {
        var hints = addrinfo()
        hints.ai_family = family
        hints.ai_socktype = SOCK_STREAM
        var first: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &first) == 0, let first else { return [] }
        defer { freeaddrinfo(first) }
        var addresses = [String]()
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        for node in sequence(first: first, next: { $0.pointee.ai_next }) {
            let info = node.pointee
            guard getnameinfo(info.ai_addr, info.ai_addrlen, &buffer, socklen_t(buffer.count),
                              nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if !addresses.contains(address) { addresses.append(address) }
        }
        return addresses
    }
}

extension MeowController {
    @MainActor
    public func queryDNS(name: String, type: DNSRecordType) async throws -> DNSResponse {
        guard let host = DNSLookup.name(name) else { throw URLError(.badURL) }
        let path = Self.makePath("dns/query", queryItems: [
            URLQueryItem(name: "name", value: host), URLQueryItem(name: "type", value: type.rawValue)
        ])
        let data = try await perform(method: "GET", path: path, timeout: 8)
        return try JSONDecoder().decode(DNSResponse.self, from: data)
    }

    @MainActor
    public func dnsMapping(address: String) async throws -> DNSMapping {
        guard DNSLookup.isAddress(address) else { throw URLError(.badURL) }
        let data = try await perform(method: "POST", path: "/proxycat/dns-mapping", body: Data(address.utf8), timeout: 3)
        return try JSONDecoder().decode(DNSMapping.self, from: data)
    }

    @MainActor
    public func flushDNSCache() async throws {
        _ = try await perform(method: "POST", path: "/cache/dns/flush", timeout: 5)
    }

    @MainActor
    public func flushFakeIP() async throws {
        _ = try await perform(method: "POST", path: "/cache/fakeip/flush", timeout: 5)
    }
}
