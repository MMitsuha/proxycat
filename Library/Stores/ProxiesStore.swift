import Foundation
import Observation

public enum ProxySortOrder: String, CaseIterable, Sendable {
    case configuration, latencyAscending, latencyDescending, qualityAscending, qualityDescending, nameAscending, nameDescending
}

public struct ProxyMember: Identifiable {
    public let name: String
    public let node: Proxy?
    public let selectedLeaf: String?
    public let delay: Int?
    public let quality: Int
    public var id: String { name }

    fileprivate var isGroupLike: Bool {
        node?.isGroup == true || ["direct", "reject", "loadbalance"].contains(node?.type.lowercased() ?? "")
    }
}

@MainActor @Observable
public final class ProxiesStore {
    public private(set) var groups: [Proxy] = []
    public private(set) var providers: [ProxyProvider] = []
    public private(set) var hasLoaded = false
    public private(set) var loadError: String?
    public private(set) var isRefreshing = false
    public private(set) var groupTesting: Set<String> = []
    public private(set) var providerTesting: Set<String> = []
    public private(set) var providerUpdating: Set<String> = []
    public private(set) var isBatchTesting = false
    public private(set) var isBatchUpdating = false

    private var nodes: [String: Proxy] = [:]
    private var providerByNode: [String: String] = [:]
    private var providerByName: [String: ProxyProvider] = [:]
    private var probeResults: [String: [String: Int]] = [:]
    private var failedNodeProbes: [NodeAddress: Set<String>] = [:]
    private var expanded: Set<String>
    private var groupSearches: [String: String]
    private var routingChanges: Set<String> = []
    private var testingNodes: Set<NodeAddress> = []

    @ObservationIgnored private let controller: MihomoController
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private static let expandedKey = "io.proxycat.proxies.expanded"
    @ObservationIgnored private static let searchesKey = "io.proxycat.proxies.groupSearches"
    public static let autoCloseKey = "io.proxycat.proxies.autoCloseConnections"

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var refreshID = 0
    @ObservationIgnored private var configurationRevision: Int?

    public convenience init(transport: any ControllerTransport, defaults: UserDefaults = .standard) {
        self.init(controller: MihomoController(transport: transport), defaults: defaults)
    }

    public init(controller: MihomoController, defaults: UserDefaults = .standard) {
        self.controller = controller
        self.defaults = defaults
        expanded = Set(defaults.stringArray(forKey: Self.expandedKey) ?? [])
        groupSearches = defaults.dictionary(forKey: Self.searchesKey) as? [String: String] ?? [:]
    }

    public func refresh(configurationRevision: Int? = nil) async {
        if let configurationRevision, configurationRevision != self.configurationRevision {
            // A failed read of the new configuration must never leave the old nodes actionable.
            reset()
            self.configurationRevision = configurationRevision
        }
        let generation = self.generation
        refreshID &+= 1
        let requestID = refreshID
        isRefreshing = true
        defer {
            if generation == self.generation, requestID == refreshID { isRefreshing = false }
        }
        do {
            async let proxyRequest = controller.proxies()
            async let providerRequest = controller.proxyProviders()
            let (proxies, allProviders) = try await (proxyRequest, providerRequest)
            guard generation == self.generation, requestID == refreshID, !Task.isCancelled else { return }

            let orderedNames = (proxies["GLOBAL"]?.all ?? []) + ["GLOBAL"]
            var order: [String: Int] = [:]
            for (index, name) in orderedNames.enumerated() where order[name] == nil {
                order[name] = index
            }
            groups = proxies.values.filter { $0.isGroup && $0.hidden != true }.sorted {
                let lhs = order[$0.name] ?? -1
                let rhs = order[$1.name] ?? -1
                return lhs == rhs ? $0.name < $1.name : lhs < rhs
            }

            providers = allProviders.values
                .filter { $0.name != "default" && $0.vehicleType != "Compatible" }
                .sorted { $0.name < $1.name }
            providerByName = allProviders
            var merged = proxies
            var owners: [String: String] = [:]
            for provider in providers {
                for node in provider.nodes where merged[node.name] == nil {
                    merged[node.name] = node
                    owners[node.name] = provider.name
                }
            }
            nodes = merged
            providerByNode = owners
            probeResults = [:]
            failedNodeProbes = [:]
            hasLoaded = true
            loadError = nil
        } catch {
            guard generation == self.generation, requestID == refreshID, !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    public func select(group: Proxy, name: String) async {
        let group = nodes[group.name] ?? group
        guard group.isSelectable, group.all?.contains(name) == true else { return }
        if group.isSelector, group.now == name { return }
        await changeRouting(in: group.name) {
            try await controller.select(group: group.name, name: name)
        }
    }

    public func unpin(_ group: Proxy) async {
        guard group.isPinned else { return }
        await changeRouting(in: group.name) {
            try await controller.unpin(group: group.name)
        }
    }

    public func isChangingRouting(in group: String) -> Bool {
        routingChanges.contains(group)
    }

    private func changeRouting(in group: String, perform: () async throws -> Void) async {
        guard !groupTesting.contains(group), routingChanges.insert(group).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { routingChanges.remove(group) }
        }
        do {
            try await perform()
            guard generation == self.generation else { return }
            await refresh()
            guard generation == self.generation, defaults.object(forKey: Self.autoCloseKey) as? Bool ?? true,
                  let snapshot = try? await controller.connections() else { return }
            let ids = (snapshot.connections ?? []).filter { $0.chains.contains(group) }.map(\.id)
            for start in stride(from: 0, to: ids.count, by: 12) {
                guard generation == self.generation else { return }
                await withTaskGroup(of: Void.self) { tasks in
                    for id in ids[start..<min(start + 12, ids.count)] {
                        tasks.addTask { await self.closeConnection(id, generation: generation) }
                    }
                }
            }
        } catch {
            guard generation == self.generation else { return }
            loadError = error.localizedDescription
        }
    }

    private func closeConnection(_ id: String, generation: Int) async {
        guard generation == self.generation else { return }
        try? await controller.closeConnection(id: id)
    }

    public func testGroup(_ group: Proxy) async {
        guard !routingChanges.contains(group.name), groupTesting.insert(group.name).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { groupTesting.remove(group.name) }
        }
        let options = groupProbe(group)
        do {
            let delays = try await controller.groupDelay(
                name: group.name, url: options.url, timeoutMs: options.timeout, expectedStatus: options.expected
            )
            guard generation == self.generation else { return }
            await refresh()
            guard generation == self.generation else { return }
            for (name, delay) in delays where delay > 0 {
                let node = resolvedNodeName(name)
                probeResults[node, default: [:]][options.url] = delay
            }
        } catch {
            guard generation == self.generation else { return }
            // Mihomo clears a pin when it starts a group test, even if the probe times out.
            await refresh()
            guard generation == self.generation else { return }
            loadError = error.localizedDescription
        }
    }

    public func testNode(_ name: String, in group: Proxy) async {
        let resolved = resolvedNodeName(name)
        await testNode(.init(name: resolved, provider: providerByNode[resolved]), options: groupProbe(group))
    }

    public func testNode(_ name: String, in provider: ProxyProvider) async {
        await testNode(.init(name: name, provider: provider.name), options: providerProbe(provider))
    }

    private func testNode(_ address: NodeAddress, options: Probe) async {
        guard testingNodes.insert(address).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { testingNodes.remove(address) }
        }
        let delay = await probe(address, options: options)
        guard generation == self.generation, !Task.isCancelled else { return }
        await refresh()
        guard generation == self.generation, !Task.isCancelled else { return }
        // A failed probe can leave the previous history visible until a refresh succeeds.
        if (delay ?? 0) <= 0 {
            failedNodeProbes[address, default: []].insert(options.url)
        } else {
            failedNodeProbes[address]?.remove(options.url)
        }
    }

    public func isTesting(_ name: String, in group: Proxy) -> Bool {
        let resolved = resolvedNodeName(name)
        return groupTesting.contains(group.name)
            || testingNodes.contains(.init(name: resolved, provider: providerByNode[resolved]))
    }

    public func isTesting(_ name: String, in provider: ProxyProvider) -> Bool {
        providerTesting.contains(provider.name) || testingNodes.contains(.init(name: name, provider: provider.name))
    }

    public func testProvider(_ provider: ProxyProvider) async {
        guard providerTesting.insert(provider.name).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { providerTesting.remove(provider.name) }
        }
        let options = providerProbe(provider)
        let names = uniqueNames(provider.nodes.map(\.name))
        for start in stride(from: 0, to: names.count, by: 10) {
            guard generation == self.generation else { return }
            await withTaskGroup(of: Void.self) { tasks in
                for name in names[start..<min(start + 10, names.count)] {
                    tasks.addTask {
                        await self.probeProviderNode(name, provider: provider.name, options: options, generation: generation)
                    }
                }
            }
        }
        if generation == self.generation { await refresh() }
    }

    private func probeProviderNode(_ name: String, provider: String, options: Probe, generation: Int) async {
        guard generation == self.generation else { return }
        _ = await probe(.init(name: name, provider: provider), options: options)
    }

    public func updateProvider(_ provider: ProxyProvider) async {
        guard providerUpdating.insert(provider.name).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { providerUpdating.remove(provider.name) }
        }
        do {
            try await controller.updateProxyProvider(name: provider.name)
            guard generation == self.generation else { return }
            await refresh()
        } catch {
            guard generation == self.generation else { return }
            loadError = error.localizedDescription
        }
    }

    public func testAll(providers showProviders: Bool) async {
        guard !isBatchTesting else { return }
        let generation = self.generation
        isBatchTesting = true
        defer {
            if generation == self.generation { isBatchTesting = false }
        }
        if showProviders {
            for provider in providers {
                guard generation == self.generation else { return }
                await testProvider(provider)
            }
        } else {
            for group in groups {
                guard generation == self.generation else { return }
                await testGroup(group)
            }
        }
    }

    public func updateAllProviders() async {
        guard !isBatchUpdating else { return }
        let generation = self.generation
        isBatchUpdating = true
        defer {
            if generation == self.generation { isBatchUpdating = false }
        }
        let existing = providers
        var failure: String?
        for provider in existing where !providerUpdating.contains(provider.name) {
            guard generation == self.generation else { return }
            providerUpdating.insert(provider.name)
            do {
                try await controller.updateProxyProvider(name: provider.name)
            } catch {
                failure = error.localizedDescription
            }
            guard generation == self.generation else { return }
            providerUpdating.remove(provider.name)
        }
        await refresh()
        if generation == self.generation, let failure { loadError = failure }
    }

    public func reset() {
        generation &+= 1
        groups = []
        providers = []
        nodes = [:]
        providerByNode = [:]
        providerByName = [:]
        probeResults = [:]
        failedNodeProbes = [:]
        hasLoaded = false
        loadError = nil
        isRefreshing = false
        groupTesting = []
        providerTesting = []
        providerUpdating = []
        routingChanges = []
        testingNodes = []
        isBatchTesting = false
        isBatchUpdating = false
    }

    public func clearLoadError() { loadError = nil }

    public func groupSearch(_ name: String) -> String { groupSearches[name] ?? "" }

    public func setGroupSearch(_ search: String, in name: String) {
        groupSearches[name] = search.nonEmpty
        defaults.set(groupSearches, forKey: Self.searchesKey)
    }

    // MARK: - Group disclosure

    public func isExpanded(_ name: String, provider: Bool = false) -> Bool {
        expanded.contains(disclosureKey(name, provider: provider))
    }

    public func toggleExpanded(_ name: String, provider: Bool = false) {
        let key = disclosureKey(name, provider: provider)
        if !expanded.insert(key).inserted { expanded.remove(key) }
        defaults.set(expanded.sorted(), forKey: Self.expandedKey)
    }

    public func toggleAllGroups() {
        let keys = Set(groups.map { disclosureKey($0.name, provider: false) })
        if expanded.isDisjoint(with: keys) {
            expanded.formUnion(keys)
        } else {
            expanded.subtract(keys)
        }
        defaults.set(expanded.sorted(), forKey: Self.expandedKey)
    }

    private func disclosureKey(_ name: String, provider: Bool) -> String {
        (provider ? "provider:" : "group:") + name
    }

    // MARK: - Members

    public func selectedLeaf(of group: Proxy) -> String? {
        guard let now = group.now, !now.isEmpty else { return nil }
        return resolvedNodeName(now)
    }

    public func memberCount(in group: Proxy) -> Int {
        Set(group.all ?? []).count
    }

    public func testURL(for group: Proxy) -> String { groupProbe(group).url }
    public func testURL(for provider: ProxyProvider) -> String { providerProbe(provider).url }

    public func members(
        in group: Proxy, search: String, groupSearch: String, order: ProxySortOrder, hideUnavailable: Bool
    ) -> [ProxyMember] {
        let url = testURL(for: group)
        let queries = searchTerms(search, groupSearch)
        var seen: Set<String> = []
        let members = (group.all ?? []).compactMap { name -> ProxyMember? in
            guard seen.insert(name).inserted, matches(name, queries) else { return nil }
            let resolvedName = resolvedNodeName(name)
            let node = nodes[name]
            let resolved = nodes[resolvedName]
            let address = NodeAddress(name: resolvedName, provider: providerByNode[resolvedName])
            let failed = failedNodeProbes[address]?.contains(url) == true
            let history = preferredHistory(resolved, fallback: name == resolvedName ? nil : node, url: url)
            let delay = probeResults[resolvedName]?[url] ?? history.last?.delay
            let member = ProxyMember(
                name: name, node: node, selectedLeaf: name == resolvedName ? nil : resolvedName,
                delay: failed ? nil : delay.flatMap { $0 > 0 ? $0 : nil }, quality: quality(of: history)
            )
            return hideUnavailable && !member.isGroupLike && member.delay == nil ? nil : member
        }
        return sorted(members, by: order)
    }

    public func members(in provider: ProxyProvider, search: String, order: ProxySortOrder) -> [ProxyMember] {
        let url = testURL(for: provider)
        let queries = searchTerms(search)
        var seen: Set<String> = []
        let members = provider.nodes.compactMap { node -> ProxyMember? in
            guard seen.insert(node.name).inserted, matches(node.name, queries) else { return nil }
            let address = NodeAddress(name: node.name, provider: provider.name)
            let failed = failedNodeProbes[address]?.contains(url) == true
            let history = preferredHistory(node, url: url)
            return ProxyMember(
                name: node.name, node: node, selectedLeaf: nil,
                delay: failed ? nil : history.last.flatMap { $0.delay > 0 ? $0.delay : nil },
                quality: quality(of: history)
            )
        }
        return sorted(members, by: order)
    }

    private func uniqueNames(_ names: [String]) -> [String] {
        var seen: Set<String> = []
        return names.filter { seen.insert($0).inserted }
    }

    private func searchTerms(_ searches: String...) -> [String] {
        searches.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nonEmpty }
    }

    private func matches(_ name: String, _ queries: [String]) -> Bool {
        guard !queries.isEmpty else { return true }
        let candidate = name.lowercased()
        return queries.allSatisfy { candidate.contains($0) }
    }

    private func resolvedNodeName(_ name: String) -> String {
        var current = name
        var seen: Set<String> = []
        while let next = nodes[current]?.now, !next.isEmpty, next != current, nodes[next] != nil,
              seen.insert(current).inserted {
            current = next
        }
        return current
    }

    private func exactHistory(_ node: Proxy, url: String) -> [ProxyDelayPoint]? {
        if let extra = node.extra?[url] { return extra.history }
        return url == (node.testUrl?.nonEmpty ?? MihomoController.defaultTestURL) ? node.history : nil
    }

    private func otherHistory(_ node: Proxy, url: String) -> [ProxyDelayPoint]? {
        let extra = node.extra ?? [:]
        for key in extra.keys.sorted() where key != url {
            if let history = extra[key]?.history, (history.last?.delay ?? 0) > 0 { return history }
        }
        let defaultURL = node.testUrl?.nonEmpty ?? MihomoController.defaultTestURL
        guard url != defaultURL, extra[defaultURL] == nil, (node.history.last?.delay ?? 0) > 0 else { return nil }
        return node.history
    }

    private func preferredHistory(_ node: Proxy?, fallback: Proxy? = nil, url: String) -> [ProxyDelayPoint] {
        let candidates = [node, fallback].compactMap { $0 }
        for candidate in candidates {
            if let history = exactHistory(candidate, url: url), !history.isEmpty { return history }
        }
        for candidate in candidates {
            if let history = otherHistory(candidate, url: url) { return history }
        }
        return []
    }

    private func quality(of history: [ProxyDelayPoint]) -> Int {
        let successes = history.compactMap { $0.delay > 0 ? Double($0.delay) : nil }
        guard !successes.isEmpty else { return 0 }
        let count = Double(successes.count)
        let mean = successes.reduce(0, +) / count
        let latencyScore = min(100, max(0, 100 * (1 - log10(mean / 50) / 2))).rounded()
        let variance = successes.reduce(0) { $0 + pow($1 - mean, 2) } / count
        let variation = sqrt(variance) / mean
        let stabilityScore = successes.count == 1 ? 50 : min(100, max(0, 100 * (1 - (variation - 0.1) / 0.4))).rounded()
        let successRate = (100 * count / Double(history.count)).rounded()
        return Int((0.5 * latencyScore + 0.3 * stabilityScore + 0.2 * successRate).rounded())
    }

    private func sorted(_ members: [ProxyMember], by order: ProxySortOrder) -> [ProxyMember] {
        guard order != .configuration else { return members }
        return members.sorted { lhs, rhs in
            if lhs.isGroupLike != rhs.isGroupLike { return lhs.isGroupLike }
            switch order {
            case .configuration: return false
            case .nameAscending: return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            case .nameDescending: return lhs.name.localizedCompare(rhs.name) == .orderedDescending
            case .latencyAscending, .latencyDescending, .qualityAscending, .qualityDescending:
                if (lhs.delay == nil) != (rhs.delay == nil) { return lhs.delay != nil }
                guard let left = lhs.delay, let right = rhs.delay else { return false }
                switch order {
                case .latencyAscending: return left < right
                case .latencyDescending: return left > right
                case .qualityAscending: return lhs.quality < rhs.quality
                default: return lhs.quality > rhs.quality
                }
            }
        }
    }

    // MARK: - Probes

    private struct NodeAddress: Hashable, Sendable {
        let name: String
        let provider: String?
    }

    private struct Probe: Sendable {
        let url: String
        let timeout: Int
        let expected: String?
    }

    private func groupProbe(_ group: Proxy) -> Probe {
        let provider = providerByName[group.name]
        return Probe(
            url: group.testUrl?.nonEmpty ?? provider?.testUrl?.nonEmpty ?? MihomoController.defaultTestURL,
            timeout: group.timeout ?? provider?.timeout ?? MihomoController.defaultTimeoutMs,
            expected: group.expectedStatus?.nonEmpty
        )
    }

    private func providerProbe(_ provider: ProxyProvider) -> Probe {
        Probe(
            url: provider.testUrl?.nonEmpty ?? MihomoController.defaultTestURL,
            timeout: provider.timeout ?? MihomoController.defaultTimeoutMs,
            expected: provider.expectedStatus?.nonEmpty
        )
    }

    private func probe(_ address: NodeAddress, options: Probe) async -> Int? {
        try? await controller.proxyDelay(
            name: address.name, provider: address.provider, url: options.url,
            timeoutMs: options.timeout, expectedStatus: options.expected
        )
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
