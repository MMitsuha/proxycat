import Foundation
import Observation

public enum ProxySortOrder: String, CaseIterable, Sendable {
    case configuration, latencyAscending, latencyDescending, qualityAscending, qualityDescending
    case availabilityDescending, jitterAscending, nameAscending, nameDescending
}

public struct ProxyMember: Identifiable {
    public let name: String
    public let node: Proxy?
    public let selectedLeaf: String?
    public let delay: Int?
    public let quality: Int
    public let qualitySummary: ProxyQualitySummary?
    let qualityKey: String?
    let qualityProfileID: UUID?
    public var supportsQualityHistory: Bool { qualityKey != nil }
    public var id: String { name }

    var isGroupLike: Bool {
        node?.isGroup == true || ["direct", "reject", "loadbalance"].contains(node?.type.lowercased() ?? "")
    }
}

@MainActor @Observable
public final class ProxiesStore {
    public private(set) var groups: [Proxy] = []
    public private(set) var providers: [ProxyProvider] = []
    public private(set) var hasLoaded = false
    public internal(set) var loadError: String?
    public private(set) var isRefreshing = false
    public internal(set) var groupTesting: Set<String> = []
    public internal(set) var providerTesting: Set<String> = []
    public private(set) var providerUpdating: Set<String> = []
    public internal(set) var isBatchTesting = false
    public internal(set) var batchProgress = 0.0
    public private(set) var isBatchUpdating = false

    var nodes: [NodeAddress: Proxy] = [:]
    var providerByNode: [String: String] = [:]
    var ambiguousNodeNames: Set<String> = []
    var groupSources: [String: [String: [String]]] = [:]
    var probeResults: [ProbeRequest: Int] = [:]
    private var expanded: Set<String>
    private var groupSearches: [String: String]
    var routingChanges: Set<String> = []
    var testingNodes: Set<NodeAddress> = []

    @ObservationIgnored let controller: MeowController
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored let qualityHistory: ProxyQualityHistory
    @ObservationIgnored var qualityKeys: [ProbeRequest: String] = [:]
    var profileID: UUID?
    @ObservationIgnored private static let expandedKey = "io.proxycat.proxies.expanded"
    @ObservationIgnored private static let searchesKey = "io.proxycat.proxies.groupSearches"
    public static let autoCloseKey = "io.proxycat.proxies.autoCloseConnections"

    @ObservationIgnored var generation = 0
    @ObservationIgnored private var refreshID = 0
    @ObservationIgnored private var configurationRevision: Int?
    @ObservationIgnored var runningProbes: [ProbeRequest: SharedProbe] = [:]

    public convenience init(transport: any ControllerTransport, defaults: UserDefaults = .standard) {
        self.init(controller: MeowController(transport: transport), defaults: defaults, qualityHistory: .shared)
    }

    init(controller: MeowController, defaults: UserDefaults = .standard, qualityHistory: ProxyQualityHistory) {
        self.controller = controller
        self.defaults = defaults
        self.qualityHistory = qualityHistory
        expanded = Set(defaults.stringArray(forKey: Self.expandedKey) ?? [])
        groupSearches = defaults.dictionary(forKey: Self.searchesKey) as? [String: String] ?? [:]
    }

    public func refresh(configurationRevision: Int? = nil, profileID: UUID? = nil) async {
        if let configurationRevision, configurationRevision != self.configurationRevision || profileID != self.profileID {
            // A failed read of the new configuration must never leave the old nodes actionable.
            reset()
            self.configurationRevision = configurationRevision
            self.profileID = profileID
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

            let providers = allProviders.values.sorted { $0.name < $1.name }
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
            await qualityHistory.load()
            guard generation == self.generation, requestID == refreshID, !Task.isCancelled else { return }
            NetworkEventStore.shared.observeProxyChanges(from: self.groups, to: groups)
            self.groups = groups
            self.providers = providers
            nodes = merged
            qualityKeys.removeAll(keepingCapacity: true)
            providerByNode = owners
            ambiguousNodeNames = ambiguous
            groupSources = sources
            probeResults = probeResults.filter { merged[$0.key.address] != nil }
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
            if !Task.isCancelled { NetworkEventStore.shared.record(.proxyChangeFailed) }
            loadError = error.localizedDescription
        }
    }

    private func closeConnection(_ id: String, generation: Int) async {
        guard generation == self.generation else { return }
        try? await controller.closeConnection(id: id)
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
        configurationRevision = nil
        profileID = nil
        qualityKeys = [:]
        groups = []
        providers = []
        nodes = [:]
        providerByNode = [:]
        ambiguousNodeNames = []
        groupSources = [:]
        probeResults = [:]
        for probe in runningProbes.values { probe.task?.cancel() }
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

    /// The tunnel may identify its applied profile after this revision's
    /// controller snapshot arrives. Changing the scope needs no extra poll.
    public func setQualityProfile(_ id: UUID?) {
        guard profileID != id else { return }
        qualityKeys = [:]
        profileID = id
    }

    public func qualitySamples(for member: ProxyMember) -> [ProxyQualitySample] {
        guard member.qualityProfileID == profileID, let key = member.qualityKey else { return [] }
        return qualityHistory[key]?.samples ?? []
    }

    public func clearQualityHistory(for member: ProxyMember) {
        guard member.qualityProfileID == profileID, let key = member.qualityKey else { return }
        qualityHistory.clear(key)
    }

    public var hasQualityHistory: Bool { !qualityHistory.isEmpty }

    public func clearAllQualityHistory() { qualityHistory.clearAll() }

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
}
