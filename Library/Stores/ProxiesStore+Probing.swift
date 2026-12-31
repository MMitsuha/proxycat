import Foundation

extension ProxiesStore {
    struct NodeAddress: Hashable, Sendable {
        let name: String
        let provider: String?
    }

    struct ProbeRequest: Hashable, Sendable {
        let address: NodeAddress
        let options: Probe
    }

    struct Probe: Hashable, Sendable {
        let url: String
        let expected: String?

        init(url: String, expected: String?) {
            self.url = url
            // Selectors omit the unrestricted range, automatic groups emit "*".
            self.expected = expected == "*" ? nil : expected?.nonEmpty
        }
    }

    struct ProbeReading: Sendable {
        let request: ProbeRequest
        let delay: Int
        let error: String?
    }

    @MainActor
    final class SharedProbe {
        var waiters: [CheckedContinuation<ProbeReading, Never>] = []
        var task: Task<(reading: ProbeReading, recordable: Bool), Never>?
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

    func groupProbe(_ group: Proxy) -> Probe {
        Probe(
            url: group.testUrl?.nonEmpty ?? MeowController.defaultTestURL,
            expected: group.expectedStatus
        )
    }

    func providerProbe(_ provider: ProxyProvider) -> Probe {
        Probe(
            url: provider.testUrl?.nonEmpty ?? MeowController.defaultTestURL,
            expected: provider.expectedStatus
        )
    }

    private func testNode(_ request: ProbeRequest) async {
        guard testingNodes.insert(request.address).inserted else { return }
        let generation = self.generation
        defer {
            qualityHistory.flush()
            if generation == self.generation { testingNodes.remove(request.address) }
        }
        let result = await probe(request, generation: generation)
        guard generation == self.generation, !Task.isCancelled else { return }
        await refresh()
        guard generation == self.generation, !Task.isCancelled else { return }
        if result.delay <= 0 { NetworkEventStore.shared.record(.proxyTestFailed) }
        probeResults[request] = result.delay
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
            qualityHistory.flush()
            if generation == self.generation {
                groupTesting.subtract(groups.map(\.name))
                providerTesting.subtract(providers.map(\.name))
                if batch { isBatchTesting = false }
            }
        }

        // Match meow-rs's group test: release automatic selections before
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
        // The core stores one flat history per proxy. Retain distinct outcomes
        // for groups with different test URLs or expected status codes.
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
            // Probe a nested group through its own routing policy;
            // it need not have a single selected leaf.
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
        let key = qualityKey(for: request)
        let probeTask = Task { () -> (reading: ProbeReading, recordable: Bool) in
            do {
                let delay = try await self.controller.proxyDelay(
                    name: request.address.name, provider: request.address.provider, url: request.options.url,
                    timeoutMs: MeowController.defaultTimeoutMs, expectedStatus: request.options.expected
                )
                return (ProbeReading(request: request, delay: delay, error: nil), !Task.isCancelled)
            } catch {
                let reading = ProbeReading(request: request, delay: 0, error: error.localizedDescription)
                // Only these controller responses mean the node test failed.
                // IPC, cancellation, malformed replies and missing nodes do not.
                guard !Task.isCancelled,
                      case MeowControllerError.requestFailed(let status, _) = error,
                      status == 503 || status == 504 else {
                    return (reading, false)
                }
                return (reading, true)
            }
        }
        running.task = probeTask
        let result = await withTaskCancellationHandler {
            await probeTask.value
        } onCancel: {
            Task { @MainActor in
                if running.waiters.isEmpty { running.task?.cancel() }
            }
        }
        reading = result.reading
        guard result.recordable else { return reading }
        // This is the sole producer, before any shared waiters resume. The
        // next /proxies refresh can contain this same test in multiple arrays.
        if let key, generation == self.generation, (!Task.isCancelled || !running.waiters.isEmpty),
           reading.delay >= 0, key == qualityKey(for: request) {
            let sample = ProxyQualitySample(date: Date(), delay: reading.delay == 0 ? nil : reading.delay)
            qualityHistory.buffer(sample, for: key)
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
