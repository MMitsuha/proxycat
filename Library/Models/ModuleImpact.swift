import Foundation

/// A read-only snapshot of the compiler's offline preview. A missing projection
/// means the scope is unknown, even if the catalog still contains saved grants.
public struct ModuleImpact: Identifiable, Sendable {
    public struct Scope: Decodable, Hashable, Sendable {
        public let domains, exclude: [String]
        public let ports: [UInt16]
        public let allPorts, httpOnly: Bool

        public func endpoint(_ domain: String) -> String {
            let host = domain.filter { $0 == ":" }.count > 1 ? "[\(domain)]" : domain
            let port = allPorts ? "*" : ports.sorted().map(String.init).joined(separator: ", ")
            return "\(httpOnly ? "http" : "https")://\(host):\(port)"
        }
    }

    public struct Details: Decodable, Sendable {
        public let scopes: [Scope]
        public let bypass, hostOverrides: [String]
        public let ruleCount, scriptRuleCount, jobCount, routeCount: Int
    }

    public var id: UUID { module.id }
    public let module: MitmModule
    public let details: Details?
    public let networkHosts: [String]
    public let downloadHosts: [String]
    public let resourceBytes: Int64
    public private(set) var order: Int?
    public private(set) var overlaps: [String] = []

    public init(module: MitmModule, details: Details? = nil) {
        self.module = module
        self.details = details
        networkHosts = Set(module.networkHosts.map { $0.lowercased() }).sorted()
        let addresses = [module.url] + module.scriptURLs + module.fileURLs
        downloadHosts = Set(addresses.compactMap {
            URL(string: $0)?.host?.lowercased()
        }).sorted()
        resourceBytes = Int64(module.source.utf8.count
            + module.scripts.values.reduce(0) { $0 + $1.utf8.count }
            + module.files.values.reduce(0) { $0 + $1.count })
    }

    /// Keep compiler work off the main actor and in catalog order. A legacy
    /// module that no longer compiles must remain visible and pausable.
    public static func analyze(_ modules: [MitmModule]) async throws -> [Self] {
        var results: [Self] = []
        for module in modules {
            try Task.checkCancellation()
            let preview = try? ModuleStore.inspect(module)
            results.append(preview ?? Self(module: module, details: nil))
        }
        return try ordered(results)
    }

    static func ordered(_ results: [Self]) throws -> [Self] {
        var results = results
        var order = 0
        var index = ModuleScopeIndex()
        for i in results.indices where results[i].module.enabled {
            order += 1
            results[i].order = order
            if let details = results[i].details { index.add(details, at: i) }
        }
        for (i, hosts) in try index.overlaps() {
            results[i].overlaps = hosts.sorted()
        }
        return results
    }
}

/// Compare the grants recorded by the app with the scope the compiler actually
/// produced. Retain only safe display values for rejected automatic updates.
public struct ModuleAuthorizationChanges: Sendable {
    public enum Item: Hashable, Sendable {
        case policy, control, quic, updates, scriptRules, jobs
        case network(String), download(String), traffic(String), excluded(String), bypass(String), override(String)
    }

    public let added, removed: [Item]
    public let scopeChanged, resourcesChanged: Bool
    public var isEmpty: Bool { added.isEmpty && removed.isEmpty && !scopeChanged && !resourcesChanged }

    init(from original: MitmModule, to candidate: MitmModule, resourcesOnly: Bool) {
        let before = resourcesOnly ? nil : try? ModuleStore.inspect(original).details
        let after = resourcesOnly ? nil : try? ModuleStore.inspect(candidate).details
        self.init(
            from: ModuleImpact(module: original, details: before),
            to: ModuleImpact(module: candidate, details: after),
            resourcesOnly: resourcesOnly
        )
    }

    public init(from original: ModuleImpact, to candidate: ModuleImpact, resourcesOnly: Bool = false) {
        let old = original.module, new = candidate.module
        scopeChanged = !resourcesOnly && old.scopeKey != new.scopeKey
        resourcesChanged = resourcesOnly || old.url != new.url || Set(old.scriptURLs) != Set(new.scriptURLs)
            || Set(old.fileURLs) != Set(new.fileURLs)
        let includeScope = !resourcesOnly && original.details != nil && candidate.details != nil
        let before = Self.items(original, includeScope: includeScope)
        let after = Self.items(candidate, includeScope: includeScope)
        let beforeSet = Set(before), afterSet = Set(after)
        added = after.filter { !beforeSet.contains($0) }
        removed = before.filter { !afterSet.contains($0) }
    }

    private static func items(_ impact: ModuleImpact, includeScope: Bool) -> [Item] {
        let module = impact.module
        var result: [Item] = []
        if module.allowPolicy { result.append(.policy) }
        if module.allowPolicy && module.allowControl { result.append(.control) }
        if module.autoQUIC { result.append(.quic) }
        if !module.allowPolicy && !module.url.isEmpty && module.automaticallyUpdates { result.append(.updates) }
        result += impact.networkHosts.map(Item.network)
        result += impact.downloadHosts.map(Item.download)
        guard includeScope, let details = impact.details else { return result }
        if details.scriptRuleCount > 0 { result.append(.scriptRules) }
        if details.jobCount > 0 { result.append(.jobs) }
        result += details.hostOverrides.map(Item.override)
        result += details.bypass.map(Item.bypass)
        for scope in details.scopes {
            result += scope.domains.map { .traffic(scope.endpoint($0)) }
            result += scope.exclude.map { .excluded(scope.endpoint($0)) }
        }
        var seen = Set<Item>()
        return result.filter { seen.insert($0).inserted }
    }
}
