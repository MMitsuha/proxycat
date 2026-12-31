import Foundation

extension ProxiesStore {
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
        let queries = searchTerms(search, groupSearch)
        var seen: Set<String> = []
        let members = (group.all ?? []).compactMap { name -> ProxyMember? in
            guard seen.insert(name).inserted, matches(name, queries) else { return nil }
            let address = address(for: name, in: group.name)
            let leaf = resolvedAddress(address)
            // Leave ambiguous namesakes without a unique provider source unattributed;
            // their individual provider cards still have an exact identity.
            let knownSource = !ambiguousNodeNames.contains(name) || groupSources[group.name]?[name]?.count == 1
            let member = makeMember(
                at: address, node: nodes[address], options: options, leaf: leaf == address ? nil : leaf,
                knownSource: knownSource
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
            return makeMember(at: address, node: node, options: options)
        }
        return sorted(members, by: order)
    }

    private func makeMember(
        at address: NodeAddress, node: Proxy?, options: Probe, leaf: NodeAddress? = nil, knownSource: Bool = true
    ) -> ProxyMember {
        let history = preferredHistory(leaf.flatMap { nodes[$0] }, fallback: node, url: options.url)
        let request = ProbeRequest(address: address, options: options)
        let key = knownSource ? qualityKey(for: request) : nil
        let series = key.flatMap { qualityHistory[$0] }
        let delay = probeResults[request]
            ?? leaf.flatMap { probeResults[.init(address: $0, options: options)] }
            ?? history.last?.delay
        return ProxyMember(
            name: address.name, node: node, selectedLeaf: leaf?.name,
            delay: delay.flatMap { $0 > 0 ? $0 : nil },
            quality: series?.score ?? ProxyQualitySummary.score(delays: history.map(\.delay)),
            qualitySummary: series?.summary, qualityKey: key, qualityProfileID: profileID
        )
    }

    private func searchTerms(_ searches: String...) -> [String] {
        searches.compactMap { $0.trimmed.lowercased().nonEmpty }
    }

    private func matches(_ name: String, _ queries: [String]) -> Bool {
        guard !queries.isEmpty else { return true }
        let candidate = name.lowercased()
        return queries.allSatisfy { candidate.contains($0) }
    }

    func address(for name: String, in group: String) -> NodeAddress {
        let owner = groupSources[group]?[name]?.first ?? providerByNode[name]
        return NodeAddress(name: name, provider: owner?.nonEmpty)
    }

    func resolvedAddress(_ member: NodeAddress) -> NodeAddress {
        var current = member
        var seen: Set<NodeAddress> = []
        while let next = nodes[current]?.now, !next.isEmpty, seen.insert(current).inserted {
            let child = address(for: next, in: current.name)
            guard nodes[child] != nil else { break }
            current = child
        }
        return current
    }

    private func preferredHistory(_ node: Proxy?, fallback: Proxy?, url: String) -> [ProxyDelayPoint] {
        let candidates = [node, fallback].compactMap { $0 }
        for candidate in candidates {
            let defaultURL = candidate.testUrl?.nonEmpty ?? MeowController.defaultTestURL
            if url == defaultURL, !candidate.history.isEmpty {
                return candidate.history
            }
        }
        for candidate in candidates where (candidate.history.last?.delay ?? 0) > 0 {
            return candidate.history
        }
        return []
    }

    func qualityKey(for request: ProbeRequest) -> String? {
        if let cached = qualityKeys[request] { return cached }
        // A group test exercises a routing policy. Its selected child can
        // change mid-test, so never transfer a group result to that child.
        guard let profileID, let node = nodes[request.address], !node.isGroup, !node.isSelectable,
              node.type != "LoadBalance" else { return nil }
        let options = request.options
        let fields: [String?] = [
            profileID.uuidString, request.address.provider, request.address.name, node.type,
            options.url, String(MeowController.defaultTimeoutMs), options.expected
        ]
        guard let encoded = try? JSONEncoder().encode(fields) else { return nil }
        let key = encoded.sha256Base64
        qualityKeys[request] = key
        return key
    }

    private func sorted(_ members: [ProxyMember], by order: ProxySortOrder) -> [ProxyMember] {
        guard order != .configuration else { return members }
        return members.sorted { lhs, rhs in
            if lhs.isGroupLike != rhs.isGroupLike { return lhs.isGroupLike }
            switch order {
            case .configuration: return false
            case .nameAscending: return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            case .nameDescending: return lhs.name.localizedCompare(rhs.name) == .orderedDescending
            case .availabilityDescending:
                return (lhs.qualitySummary?.availability ?? -1) > (rhs.qualitySummary?.availability ?? -1)
            case .jitterAscending:
                return (lhs.qualitySummary?.jitter ?? .infinity) < (rhs.qualitySummary?.jitter ?? .infinity)
            case .qualityAscending, .qualityDescending:
                let left = lhs.qualitySummary != nil || lhs.delay != nil
                let right = rhs.qualitySummary != nil || rhs.delay != nil
                if left != right { return left }
                return order == .qualityAscending ? lhs.quality < rhs.quality : lhs.quality > rhs.quality
            case .latencyAscending, .latencyDescending:
                if (lhs.delay == nil) != (rhs.delay == nil) { return lhs.delay != nil }
                guard let left = lhs.delay, let right = rhs.delay else { return false }
                return order == .latencyAscending ? left < right : left > right
            }
        }
    }
}
