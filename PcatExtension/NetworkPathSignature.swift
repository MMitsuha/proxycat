import Foundation
import Network

/// Coarse normalized path identity. Intentionally ignores object identity
/// and available-interface ordering so repeated callbacks for the same
/// still-satisfied path do not look like route changes.
struct NetworkPathSignature: Equatable {
    private static let interfaceTypes: [NWInterface.InterfaceType] = [
        .wifi, .cellular, .wiredEthernet, .loopback, .other,
    ]
    private static let primaryTransports: [NWInterface.InterfaceType] = [
        .wifi, .cellular, .wiredEthernet,
    ]

    let status: NWPath.Status
    let expensive: Bool
    let constrained: Bool
    let supportsDNS: Bool
    let usedTypes: [NWInterface.InterfaceType]
    let interfaces: [String]
    #if os(macOS)
    let uplink: String
    #endif

    init(_ path: NWPath) {
        let usedTypes = Self.interfaceTypes.filter { path.usesInterfaceType($0) }
        status = path.status
        expensive = path.isExpensive
        constrained = path.isConstrained
        supportsDNS = path.supportsDNS
        self.usedTypes = usedTypes
        #if os(macOS)
        // A virtual or loopback route cannot carry the tunnel's own dials.
        let active = path.availableInterfaces.first { interface in
            Self.primaryTransports.contains(interface.type) && usedTypes.contains(interface.type)
        }
        uplink = path.status == .satisfied ? (active?.name ?? "") : ""
        #endif
        // Exclude virtual utun interfaces so our own tunnel appearing or
        // settling right after startTunnel does not look like a route switch.
        interfaces = Array(Set(
            path.availableInterfaces
                .filter { !($0.type == .other && $0.name.hasPrefix("utun")) }
                .map(Self.describe)
        )).sorted()
    }

    var networkType: String {
        guard status == .satisfied else { return "unavailable" }
        for type in Self.primaryTransports where usedTypes.contains(type) {
            return Self.describe(type)
        }
        return "other"
    }

    func hasSamePrimaryTransport(as other: NetworkPathSignature) -> Bool {
        let sameTransports = Self.primaryTransports.allSatisfy {
            usedTypes.contains($0) == other.usedTypes.contains($0)
        }
        #if os(macOS)
        return sameTransports && uplink == other.uplink
        #else
        return sameTransports
        #endif
    }

    func logDescription(rawInterfaces: [NWInterface]) -> String {
        let uses = usedTypes.map(Self.describe).joined(separator: ",")
        let allInterfaces = rawInterfaces.map(Self.describe).joined(separator: ",")
        return "status=\(Self.describe(status)) expensive=\(expensive) constrained=\(constrained) dns=\(supportsDNS) uses=[\(uses)] interfaces=[\(allInterfaces)]"
    }

    private static func describe(_ interface: NWInterface) -> String {
        "\(interface.name):\(describe(interface.type))"
    }

    private static func describe(_ status: NWPath.Status) -> String {
        switch status {
        case .satisfied: return "satisfied"
        case .unsatisfied: return "unsatisfied"
        case .requiresConnection: return "requiresConnection"
        @unknown default: return "unknown"
        }
    }

    private static func describe(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "wired"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }
}
