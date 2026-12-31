import Foundation
import Observation

/// Shared by all proxy browsers. Only the fingerprint and results go to disk,
/// so node names, test URLs and controller error details stay out of the file.
@MainActor @Observable
final class ProxyQualityHistory {
    static let shared = ProxyQualityHistory(
        path: FilePath.sharedDirectory.appendingPathComponent("proxy_quality.json").path
    )

    struct Series: Sendable {
        let samples: [ProxyQualitySample]
        let summary: ProxyQualitySummary
        let score: Int

        init(samples: [ProxyQualitySample]) {
            self.samples = samples
            summary = ProxyQualitySummary(samples: samples)
            score = ProxyQualitySummary.score(delays: samples.map { $0.delay ?? 0 })
        }
    }

    private let path: String
    private let sampleLimit: Int
    private let nodeLimit: Int
    private var entries: [String: Series] = [:]
    @ObservationIgnored private var buffered: [String: [ProxyQualitySample]] = [:]
    @ObservationIgnored private var pendingFlushed: [String: [ProxyQualitySample]] = [:]
    @ObservationIgnored private var clearedKeys: Set<String> = []
    @ObservationIgnored private var hasPendingMutation = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var loading: Task<[String: Series], Never>?
    @ObservationIgnored private var writeTask: Task<Void, Never>?
    @ObservationIgnored private var deferredSaveTask: Task<Void, Never>?
    var pendingWrite: Task<Void, Never>? { writeTask ?? deferredSaveTask }

    init(path: String, sampleLimit: Int = 96, nodeLimit: Int = 1024) {
        self.path = path
        self.sampleLimit = sampleLimit
        self.nodeLimit = nodeLimit
    }

    func load() async {
        guard !loaded else { return }
        let generation = loadGeneration
        let read = loading ?? Task.detached(priority: .utility) { [path, sampleLimit] in
            let stored = JSONFileStore.load([String: [ProxyQualitySample]].self, at: path, default: [:])
            return stored.mapValues { Series(samples: Array($0.suffix(sampleLimit))) }
        }
        loading = read
        let stored = await read.value
        guard !loaded, generation == loadGeneration else { return }
        var merged = stored
        for key in clearedKeys {
            merged[key] = nil
        }
        for (key, additions) in pendingFlushed {
            let samples = (merged[key]?.samples ?? []) + additions
            merged[key] = Series(samples: Array(samples.suffix(sampleLimit)))
        }
        let shouldSave = hasPendingMutation
        clearedKeys.removeAll()
        pendingFlushed.removeAll()
        hasPendingMutation = false
        entries = merged
        trim()
        loading = nil
        loaded = true
        if shouldSave {
            save()
        }
    }

    subscript(key: String) -> Series? { entries[key] }
    var isEmpty: Bool { entries.isEmpty }

    /// Each actual request contributes once. Publish and persist together at
    /// the end of a test or batch, keeping work out of the live progress loop.
    func buffer(_ sample: ProxyQualitySample, for key: String) {
        buffered[key, default: []].append(sample)
    }

    func flush() {
        guard !buffered.isEmpty else { return }
        for (key, additions) in buffered {
            let samples = (entries[key]?.samples ?? []) + additions
            entries[key] = Series(samples: Array(samples.suffix(sampleLimit)))
            if !loaded {
                let pending = (pendingFlushed[key] ?? []) + additions
                pendingFlushed[key] = Array(pending.suffix(sampleLimit))
            }
        }
        buffered.removeAll()
        trim()
        if loaded {
            save()
        } else {
            scheduleDeferredSave()
        }
    }

    func clear(_ key: String) {
        buffered[key] = nil
        entries[key] = nil
        if loaded {
            save()
        } else {
            pendingFlushed[key] = nil
            clearedKeys.insert(key)
            scheduleDeferredSave()
        }
    }

    func clearAll() {
        loadGeneration &+= 1
        buffered.removeAll()
        pendingFlushed.removeAll()
        clearedKeys.removeAll()
        hasPendingMutation = false
        entries.removeAll()
        loading = nil
        deferredSaveTask = nil
        loaded = true
        save()
    }

    private func scheduleDeferredSave() {
        hasPendingMutation = true
        guard deferredSaveTask == nil else { return }
        let generation = loadGeneration
        deferredSaveTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.loadGeneration == generation {
                    self.deferredSaveTask = nil
                }
            }
            guard let self else { return }
            await self.load()
            await self.writeTask?.value
        }
    }

    private func trim() {
        guard entries.count > nodeLimit else { return }
        let oldest = entries.sorted {
            ($0.value.samples.last?.date ?? .distantPast) < ($1.value.samples.last?.date ?? .distantPast)
        }
        for entry in oldest.prefix(entries.count - nodeLimit) { entries[entry.key] = nil }
    }

    private func save() {
        // Serialize snapshots so a slow write cannot resurrect cleared history.
        writeTask = Task.detached(priority: .utility) { [previous = writeTask, path, entries] in
            await previous?.value
            JSONFileStore.saveOrLog(entries.mapValues(\.samples), to: path, category: "ProxyQualityHistory")
        }
    }
}
