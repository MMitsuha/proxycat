import Foundation

/// Potential traffic overlaps, not logged rule matches. Index the declared
/// hosts so thousands of independent rules don't require a pairwise scan.
struct ModuleScopeIndex {
    private struct Claim {
        let owner: Int
        let httpOnly: Bool
        let allPorts: Bool
        let ports: Set<UInt16>
        let exclude: Set<String>
        let exceptions: [UInt16: Set<String>]

        func coverage(matching keys: Set<String>) -> Coverage? {
            guard exclude.isDisjoint(with: keys) else { return nil }
            let blocked = exceptions.compactMap { $1.isDisjoint(with: keys) ? nil : $0 }
            return Coverage(owner: owner, httpOnly: httpOnly, allPorts: allPorts,
                            ports: allPorts ? Set(blocked) : ports)
        }
    }

    private struct Coverage {
        let owner: Int
        let httpOnly: Bool
        let allPorts: Bool
        // Included ports for a fixed filter, excluded ports for an all-port filter.
        let ports: Set<UInt16>

        func intersects(_ other: Self) -> Bool {
            guard owner != other.owner, httpOnly == other.httpOnly else { return false }
            if allPorts && other.allPorts { return true }
            if allPorts { return !other.ports.isSubset(of: ports) }
            if other.allPorts { return !ports.isSubset(of: other.ports) }
            return !ports.isDisjoint(with: other.ports)
        }
    }

    private var claims: [String: [Claim]] = [:]
    private var bypass = Set<String>()

    mutating func add(_ details: ModuleImpact.Details, at index: Int) {
        bypass.formUnion(details.bypass.map { $0.lowercased() })
        for scope in details.scopes {
            // An extra port on an all-port module combines both filters and
            // both exclusion lists. It isn't an independent second match.
            let siblings = details.scopes.filter { $0.httpOnly == scope.httpOnly }
            let inherited = siblings.first(where: \.allPorts)?.exclude ?? []
            var exceptions: [UInt16: Set<String>] = [:]
            if scope.allPorts {
                for extra in siblings where !extra.allPorts {
                    for port in extra.ports {
                        exceptions[port, default: []].formUnion(extra.exclude.map { $0.lowercased() })
                    }
                }
            }
            let claim = Claim(owner: index, httpOnly: scope.httpOnly, allPorts: scope.allPorts,
                              ports: Set(scope.ports), exclude: Set((scope.exclude + inherited).map { $0.lowercased() }),
                              exceptions: exceptions)
            for domain in Set(scope.domains.map({ $0.lowercased() })) {
                claims[domain, default: []].append(claim)
            }
        }
    }

    func overlaps() throws -> [Int: Set<String>] {
        var result: [Int: Set<String>] = [:]
        for host in claims.keys {
            try Task.checkCancellation()
            let keys = Self.matchingKeys(for: host)
            guard keys.isDisjoint(with: bypass) else { continue }
            let candidates = keys.flatMap { claims[$0] ?? [] }.compactMap { $0.coverage(matching: keys) }
            guard candidates.count > 1 else { continue }
            for entry in candidates where candidates.contains(where: entry.intersects) {
                result[entry.owner, default: []].insert(host)
            }
        }
        return result
    }

    /// Match identical declarations, a one-label wildcard and suffix filters.
    /// Opaque rule sets and complex globs are only compared for equality.
    private static func matchingKeys(for host: String) -> Set<String> {
        guard !host.contains(":"), host.utf8.count <= 253 else { return [host] }
        var keys: Set<String> = [host, "+." + host]
        var suffix = host[...]
        while let dot = suffix.firstIndex(of: ".") {
            let rest = suffix[dot...]
            if suffix.startIndex == host.startIndex { keys.insert("*" + rest) }
            keys.insert("+" + rest)
            keys.insert(String(rest))
            suffix = rest.dropFirst()
        }
        return keys
    }
}
