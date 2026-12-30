import Foundation

public struct ConnectionMetadata: Codable, Hashable, Sendable {
    public let network: String
    public let type: String
    public let sourceIP: String
    public let destinationIP: String
    public let sourcePort: String
    public let destinationPort: String
    public let host: String
    public let process: String
    public let processPath: String
    public let dnsMode: String?
    public let sniffHost: String?

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func port(_ key: CodingKeys) throws -> String {
            if let number = try? values.decode(UInt16.self, forKey: key) { return String(number) }
            return try values.decode(String.self, forKey: key)
        }
        network = try values.decode(String.self, forKey: .network)
        type = try values.decode(String.self, forKey: .type)
        sourceIP = try values.decodeIfPresent(String.self, forKey: .sourceIP) ?? ""
        destinationIP = try values.decodeIfPresent(String.self, forKey: .destinationIP) ?? ""
        sourcePort = try port(.sourcePort)
        destinationPort = try port(.destinationPort)
        host = try values.decode(String.self, forKey: .host)
        process = try values.decode(String.self, forKey: .process)
        processPath = try values.decode(String.self, forKey: .processPath)
        dnsMode = try values.decodeIfPresent(String.self, forKey: .dnsMode)
        sniffHost = try values.decodeIfPresent(String.self, forKey: .sniffHost)
    }

    public var displayHost: String {
        host.nonEmpty ?? sniffHost?.nonEmpty ?? destinationIP
    }

    public var displayPort: String {
        destinationPort
    }

    public var targetAddress: String { Self.endpoint(displayHost, port: destinationPort) }
    public var destinationAddress: String { Self.endpoint(destinationIP, port: destinationPort) }
    public var sourceAddress: String { Self.endpoint(sourceIP, port: sourcePort) }

    private static func endpoint(_ host: String, port: String) -> String {
        guard !host.isEmpty, !port.isEmpty, port != "0" else { return host }
        let address = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return "\(address):\(port)"
    }
}

public struct Connection: Codable, Hashable, Sendable, Identifiable {
    public let id: String
    public let metadata: ConnectionMetadata
    public let upload: Int64
    public let download: Int64
    public let start: Date
    public let chains: [String]
    public let rule: String
    public let rulePayload: String

    /// Bytes/sec since the previous snapshot, calculated by ConnectionsStore.
    public var uploadSpeed: Int64 = 0
    public var downloadSpeed: Int64 = 0

    /// The core reports the selected leaf first, then its parent groups.
    public var primaryChain: String { chains.first ?? "" }
    public var totalBytes: Int64 { TrafficSnapshot.addBytes(upload, download) }
    public var totalSpeed: Int64 { TrafficSnapshot.addBytes(uploadSpeed, downloadSpeed) }

    enum CodingKeys: String, CodingKey {
        case id, metadata, upload, download, start, chains, rule, rulePayload
    }
}

public struct ConnectionsSnapshot: Codable, Sendable {
    public let downloadTotal: Int64
    public let uploadTotal: Int64
    public let connections: [Connection]?
    public let memory: UInt64?
}
