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
    public private(set) var batchProgress = 0.0
    public private(set) var isBatchUpdating = false

    private var nodes: [NodeAddress: Proxy] = [:]
    private var providerByNode: [String: String] = [:]
    private var groupSources: [String: [String: [String]]] = [:]
    private var providerByName: [String: ProxyProvider] = [:]
    private var probeResults: [ProbeRequest: Int] = [:]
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
    @ObservationIgnored private var runningProbes: [ProbeRequest: SharedProbe] = [:]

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
            let groups = proxies.values.filter { $0.isGroup && $0.hidden != true }.sorted {
                let lhs = order[$0.name] ?? -1
                let rhs = order[$1.name] ?? -1
                return lhs == rhs ? $0.name < $1.name : lhs < rhs
            }

            let providers = allProviders.values
                .filter { $0.name != "default" && $0.vehicleType != "Compatible" }
                .sorted { $0.name < $1.name }
            var merged: [NodeAddress: Proxy] = [:]
            for (name, proxy) in proxies {
                merged[.init(name: name, provider: nil)] = proxy
            }
            var owners: [String: String] = [:]
            var ambiguous: Set<String> = []
            for provider in providers {
                for node in provider.nodes {
                    let address = NodeAddress(name: node.name, provider: provider.name)
                    guard merged[address] == nil else { continue }
                    merged[address] = node
                    if proxies[node.name] != nil || owners[node.name] != nil {
                        ambiguous.insert(node.name)
                    } else {
                        owners[node.name] = provider.name
                    }
                }
            }
            let sources = groups.isEmpty ? [:] : try await controller.groupMemberSources(ambiguous)
            guard generation == self.generation, requestID == refreshID, !Task.isCancelled else { return }
            self.groups = groups
            self.providers = providers
            providerByName = allProviders
            nodes = merged
            providerByNode = owners
            groupSources = sources
            probeResults = [:]
            hasLoaded = true
            loadError = nil
        } catch {
            guard generation == self.generation, requestID == refreshID, !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    public func select(group: Proxy, name: String) async {
        let group = nodes[.init(name: group.name, provider: nil)] ?? group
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
        await testCollections(groups: [group], providers: [], batch: false)
    }

    public func testProvider(_ provider: ProxyProvider) async {
        await testCollections(groups: [], providers: [provider], batch: false)
    }

    public func testAll(providers showProviders: Bool) async {
        guard !isBatchTesting else { return }
        await testCollections(groups: showProviders ? [] : groups, providers: showProviders ? providers : [], batch: true)
    }

    public func testNode(_ name: String, in group: Proxy) async {
        let leaf = resolvedAddress(address(for: name, in: group.name))
        await testNode(.init(address: leaf, options: groupProbe(group)))
    }

    public func testNode(_ name: String, in provider: ProxyProvider) async {
        let address = NodeAddress(name: name, provider: provider.name)
        await testNode(.init(address: address, options: providerProbe(provider)))
    }

    private func testNode(_ request: ProbeRequest) async {
        guard testingNodes.insert(request.address).inserted else { return }
        let generation = self.generation
        defer {
            if generation == self.generation { testingNodes.remove(request.address) }
        }
        let result = await probe(request, generation: generation)
        guard generation == self.generation, !Task.isCancelled else { return }
        await refresh()
        guard generation == self.generation, !Task.isCancelled else { return }
        probeResults[request] = result.delay
    }

    public func isTesting(_ name: String, in group: Proxy) -> Bool {
        let member = address(for: name, in: group.name)
        return (groupTesting.contains(group.name) && probeResults[.init(address: member, options: groupProbe(group))] == nil)
            || testingNodes.contains(resolvedAddress(member))
    }

    public func isTesting(_ name: String, in provider: ProxyProvider) -> Bool {
        let address = NodeAddress(name: name, provider: provider.name)
        return (providerTesting.contains(provider.name) && probeResults[.init(address: address, options: providerProbe(provider))] == nil)
            || testingNodes.contains(address)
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
        groupSources = [:]
        providerByName = [:]
        probeResults = [:]
        runningProbes = [:]
        hasLoaded = false
        loadError = nil
        isRefreshing = false
        groupTesting = []
        providerTesting = []
        providerUpdating = []
        routingChanges = []
        testingNodes = []
        isBatchTesting = false
        batchProgress = 0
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
        return resolvedAddress(address(for: now, in: group.name)).name
    }

    public func memberCount(in group: Proxy) -> Int {
        Set(group.all ?? []).count
    }

    public func testURL(for group: Proxy) -> String { groupProbe(group).url }
    public func testURL(for provider: ProxyProvider) -> String { providerProbe(provider).url }

    public func members(
        in group: Proxy, search: String, groupSearch: String, order: ProxySortOrder, hideUnavailable: Bool
    ) -> [ProxyMember] {
        let options = groupProbe(group)
        let url = options.url
        let queries = searchTerms(search, groupSearch)
        var seen: Set<String> = []
        let members = (group.all ?? []).compactMap { name -> ProxyMember? in
            guard seen.insert(name).inserted, matches(name, queries) else { return nil }
            let memberAddress = address(for: name, in: group.name)
            let leaf = resolvedAddress(memberAddress)
            let node = nodes[memberAddress]
            let history = preferredHistory(nodes[leaf], fallback: memberAddress == leaf ? nil : node, url: url)
            let delay = probeResults[.init(address: memberAddress, options: options)]
                ?? probeResults[.init(address: leaf, options: options)] ?? history.last?.delay
            let member = ProxyMember(
                name: name, node: node, selectedLeaf: memberAddress == leaf ? nil : leaf.name,
                delay: delay.flatMap { $0 > 0 ? $0 : nil }, quality: quality(of: history)
            )
            return hideUnavailable && !member.isGroupLike && member.delay == nil ? nil : member
        }
        return sorted(members, by: order)
    }

    public func members(in provider: ProxyProvider, search: String, order: ProxySortOrder) -> [ProxyMember] {
        let options = providerProbe(provider)
        let queries = searchTerms(search)
        var seen: Set<String> = []
        let members = provider.nodes.compactMap { node -> ProxyMember? in
            guard seen.insert(node.name).inserted, matches(node.name, queries) else { return nil }
            let address = NodeAddress(name: node.name, provider: provider.name)
            let history = preferredHistory(node, url: options.url)
            let delay = probeResults[.init(address: address, options: options)] ?? history.last?.delay
            return ProxyMember(
                name: node.name, node: node, selectedLeaf: nil,
                delay: delay.flatMap { $0 > 0 ? $0 : nil },
                quality: quality(of: history)
            )
        }
        return sorted(members, by: order)
    }

    private func searchTerms(_ searches: String...) -> [String] {
        searches.compactMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nonEmpty }
    }

    private func matches(_ name: String, _ queries: [String]) -> Bool {
        guard !queries.isEmpty else { return true }
        let candidate = name.lowercased()
        return queries.allSatisfy { candidate.contains($0) }
    }

    private func address(for name: String, in group: String) -> NodeAddress {
        let owner = groupSources[group]?[name]?.first ?? providerByNode[name]
        return NodeAddress(name: name, provider: owner?.nonEmpty)
    }

    private func resolvedAddress(_ member: NodeAddress) -> NodeAddress {
        var current = member
        var seen: Set<NodeAddress> = []
        while let next = nodes[current]?.now, !next.isEmpty, seen.insert(current).inserted {
            let child = address(for: next, in: current.name)
            guard nodes[child] != nil else { break }
            current = child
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

    private struct ProbeRequest: Hashable, Sendable {
        let address: NodeAddress
        let options: Probe
    }

    private struct Probe: Hashable, Sendable {
        let url: String
        let timeout: Int
        let expected: String?

        init(url: String, timeout: Int, expected: String?) {
            self.url = url
            self.timeout = timeout
            // Selectors omit the unrestricted range, automatic groups emit "*".
            self.expected = expected == "*" ? nil : expected?.nonEmpty
        }
    }

    private func groupProbe(_ group: Proxy) -> Probe {
        let provider = providerByName[group.name]
        return Probe(
            url: group.testUrl?.nonEmpty ?? provider?.testUrl?.nonEmpty ?? MihomoController.defaultTestURL,
            timeout: group.timeout ?? provider?.timeout ?? MihomoController.defaultTimeoutMs,
            expected: group.expectedStatus
        )
    }

    private func providerProbe(_ provider: ProxyProvider) -> Probe {
        Probe(
            url: provider.testUrl?.nonEmpty ?? MihomoController.defaultTestURL,
            timeout: provider.timeout ?? MihomoController.defaultTimeoutMs,
            expected: provider.expectedStatus
        )
    }

    private func testCollections(groups: [Proxy], providers: [ProxyProvider], batch: Bool) async {
        let groups = groups.filter { !routingChanges.contains($0.name) && !groupTesting.contains($0.name) }
        let providers = providers.filter { !providerTesting.contains($0.name) }
        guard !groups.isEmpty || !providers.isEmpty else { return }
        let generation = self.generation
        groupTesting.formUnion(groups.map(\.name))
        providerTesting.formUnion(providers.map(\.name))
        if batch {
            isBatchTesting = true
            batchProgress = 0
        }
        defer {
            if generation == self.generation {
                groupTesting.subtract(groups.map(\.name))
                providerTesting.subtract(providers.map(\.name))
                if batch { isBatchTesting = false }
            }
        }

        // Match mihomo's group test: release automatic selections before
        // probing, including when every member subsequently times out.
        var failure: String?
        for group in groups where group.isSelectable && !group.isSelector {
            guard self.generation == generation, !Task.isCancelled else { return }
            do {
                try await controller.unpin(group: group.name)
            } catch {
                failure = error.localizedDescription
            }
        }
        guard self.generation == generation, !Task.isCancelled else { return }
        let plan = probePlan(groups: groups, providers: providers)
        let (results, lastError) = await runProbes(plan, batch: batch, generation: generation)
        guard self.generation == generation, !Task.isCancelled else { return }
        await refresh()
        guard self.generation == generation, !Task.isCancelled else { return }
        // The core's history is keyed only by URL. Retain distinct outcomes
        // for groups with different timeouts or expected status codes.
        probeResults.merge(results) { _, new in new }
        if let failure {
            loadError = failure
        } else if !groups.isEmpty, !results.values.contains(where: { $0 > 0 }), let lastError {
            loadError = lastError
        }
    }

    private func runProbes(
        _ requests: [ProbeRequest], batch: Bool, generation: Int
    ) async -> ([ProbeRequest: Int], String?) {
        var results: [ProbeRequest: Int] = [:]
        var lastError: String?
        await withTaskGroup(of: ProbeReading.self) { tasks in
            var remaining = requests.dropFirst(ManualProbeSlots.limit).makeIterator()
            var nextUpdate = ContinuousClock.now
            var pending: [ProbeRequest: Int] = [:]
            for request in requests.prefix(ManualProbeSlots.limit) {
                tasks.addTask { await self.probe(request, generation: generation) }
            }
            while let reading = await tasks.next() {
                guard self.generation == generation, !Task.isCancelled else {
                    tasks.cancelAll()
                    return
                }
                if let request = remaining.next() {
                    tasks.addTask { await self.probe(request, generation: generation) }
                }
                if let error = reading.error { lastError = error }
                results[reading.request] = reading.delay
                pending[reading.request] = reading.delay
                if ContinuousClock.now >= nextUpdate || results.count == requests.count {
                    probeResults.merge(pending) { _, new in new }
                    pending.removeAll(keepingCapacity: true)
                    if batch { batchProgress = Double(results.count) / Double(requests.count) }
                    nextUpdate = .now + .milliseconds(100)
                }
            }
        }
        return (results, lastError)
    }

    private func probePlan(groups: [Proxy], providers: [ProxyProvider]) -> [ProbeRequest] {
        var seen: Set<ProbeRequest> = []
        var queues: [ArraySlice<ProbeRequest>] = []
        for group in groups {
            let options = groupProbe(group)
            var queue: [ProbeRequest] = []
            // Probe a nested group through its own routing policy, just as
            // GroupBase.URLTest does. It need not have a single selected leaf.
            for name in group.all ?? [] {
                if let sources = groupSources[group.name]?[name] {
                    for provider in sources {
                        let address = NodeAddress(name: name, provider: provider.nonEmpty)
                        let request = ProbeRequest(address: address, options: options)
                        if seen.insert(request).inserted { queue.append(request) }
                    }
                } else {
                    let request = ProbeRequest(address: address(for: name, in: group.name), options: options)
                    if seen.insert(request).inserted { queue.append(request) }
                }
            }
            if !queue.isEmpty { queues.append(queue[...]) }
        }
        for provider in providers {
            let options = providerProbe(provider)
            let queue = provider.nodes.compactMap { node -> ProbeRequest? in
                let address = NodeAddress(name: node.name, provider: provider.name)
                let request = ProbeRequest(address: address, options: options)
                return seen.insert(request).inserted ? request : nil
            }
            if !queue.isEmpty { queues.append(queue[...]) }
        }

        // Discard only the results that are about to be retested.
        if !probeResults.isEmpty {
            probeResults = probeResults.filter { !seen.contains($0.key) }
        }
        // Interleave collections so one large subscription cannot tie up
        // every slot until its last node has started.
        var plan: [ProbeRequest] = []
        plan.reserveCapacity(seen.count)
        while !queues.isEmpty {
            for index in queues.indices { plan.append(queues[index].removeFirst()) }
            queues.removeAll { $0.isEmpty }
        }
        return plan
    }

    private struct ProbeReading: Sendable {
        let request: ProbeRequest
        let delay: Int
        let error: String?
    }

    private final class SharedProbe {
        var waiters: [CheckedContinuation<ProbeReading, Never>] = []
    }

    private func probe(_ request: ProbeRequest, generation: Int) async -> ProbeReading {
        guard generation == self.generation, !Task.isCancelled else {
            return ProbeReading(request: request, delay: 0, error: nil)
        }
        if let running = runningProbes[request] {
            return await withCheckedContinuation { running.waiters.append($0) }
        }
        let running = SharedProbe()
        runningProbes[request] = running
        await ManualProbeSlots.acquire()
        var reading = ProbeReading(request: request, delay: 0, error: nil)
        defer {
            ManualProbeSlots.release()
            if generation == self.generation { runningProbes[request] = nil }
            for waiter in running.waiters { waiter.resume(returning: reading) }
        }
        guard generation == self.generation, !Task.isCancelled || !running.waiters.isEmpty else { return reading }
        do {
            let delay = try await controller.proxyDelay(
                name: request.address.name, provider: request.address.provider, url: request.options.url,
                timeoutMs: request.options.timeout, expectedStatus: request.options.expected
            )
            reading = ProbeReading(request: request, delay: delay, error: nil)
        } catch {
            reading = ProbeReading(request: request, delay: 0, error: error.localizedDescription)
        }
        return reading
    }
}

// All windows and manual controls share the extension's connection budget.
// A slot is returned only when the underlying request has actually finished.
@MainActor
private enum ManualProbeSlots {
    static let limit = 10
    private static var available = limit
    private static var waiting: [CheckedContinuation<Void, Never>] = []

    static func acquire() async {
        if available > 0 {
            available -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
    }

    static func release() {
        if waiting.isEmpty {
            available += 1
        } else {
            waiting.removeFirst().resume()
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
