import Foundation
import Libmihomo
import Observation

/// Only the host writes this catalog. A single atomic replacement publishes source,
/// parameter values and script bodies together to the extension, in priority order.
@MainActor @Observable
public final class ModuleStore {
    public static let shared = ModuleStore(file: FilePath.moduleFilePath)
    public private(set) var modules: [MitmModule] = []
    public private(set) var loadError: String?
    public private(set) var refreshErrors: [UUID: String] = [:]
    public private(set) var pendingReviews: [UUID: ModuleAuthorizationChanges] = [:]

    private nonisolated static let maximumCatalogBytes = 8 * 1024 * 1024
    private static let maximumScriptBytes = 2 * 1024 * 1024
    private static let maximumFileBytes = 1024 * 1024
    private let file: URL
    private var pauseFile: URL { file.appendingPathExtension("paused") }
    private var pausedRevisions: [UUID: UUID] = [:]
    private let fetch: @Sendable (URL, Int, Bool) async throws -> Data
    @ObservationIgnored private var refreshFinished: AsyncOneShot?
    @ObservationIgnored private var lastAttempt: [UUID: Date] = [:]

    init(file: URL, fetch: @escaping @Sendable (URL, Int, Bool) async throws -> Data = ModuleResourceFetcher.fetch) {
        self.file = file
        self.fetch = fetch
        reload()
    }

    public func reload() {
        pendingReviews.removeAll()
        pausedRevisions = [:]
        do {
            let data = try Data(contentsOf: file)
            guard data.count <= Self.maximumCatalogBytes else { throw ModuleStoreError.tooLarge }
            var saved = try JSONDecoder().decode([MitmModule].self, from: data)
            guard saved.allSatisfy({ $0.revision != nil }), Set(saved.map(\.id)).count == saved.count else {
                throw ModuleStoreError.unreadable
            }
            // Resolve only direct references to original bodies. Reverse
            // order keeps earlier owners intact while checking their URLs.
            for index in saved.indices.reversed() {
                guard let refs = saved[index].scriptRefs else { continue }
                guard refs.count + saved[index].scripts.count <= 64 else { throw ModuleStoreError.unreadable }
                for (url, ref) in refs {
                    guard (0...index).contains(ref.index), !ref.url.isEmpty, saved[index].scripts[url] == nil,
                          saved[ref.index].scriptRefs?[ref.url] == nil,
                          let script = saved[ref.index].scripts[ref.url], !script.isEmpty else {
                        throw ModuleStoreError.unreadable
                    }
                    saved[index].scripts[url] = script
                }
                saved[index].scriptRefs = nil
            }
            modules = saved
            if let data = try? Data(contentsOf: pauseFile, options: .mappedIfSafe),
               data.count <= Self.maximumCatalogBytes,
               let paused = try? JSONDecoder().decode([UUID: UUID].self, from: data) {
                pausedRevisions = paused
            }
            loadError = nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            modules = []
            loadError = nil
        } catch {
            loadError = ModuleStoreError.unreadable.localizedDescription
        }
    }

    private struct Compilation: Decodable {
        var name, format, description, error, scopeKey: String?
        var parameters: [ModuleParameter]?
        var warnings, scriptURLs, fileURLs: [String]?
        var panels: [ModulePanel]?
        var impact: ModuleImpact.Details?
    }

    /// Offline: missing scripts are listed so the user can review their URLs before downloading.
    public func preview(_ module: MitmModule) throws -> MitmModule {
        try Self.inspect(module).module
    }

    /// The same offline compilation drives validation and the permissions screen.
    /// Never persist the projection or use it as a runtime authorization decision.
    public nonisolated static func inspect(_ module: MitmModule) throws -> ModuleImpact {
        guard module.source.utf8.count <= MitmModule.maximumSourceBytes else { throw ModuleStoreError.tooLarge }
        if !module.url.isEmpty {
            _ = try ModuleResourceFetcher.checkedURL(module.url)
            guard module.updatedAt != nil else { throw ModuleStoreError.changed }
        }
        let input = try JSONEncoder().encode(Self.compacted([module])[0])
        guard input.count <= Self.maximumCatalogBytes else { throw ModuleStoreError.tooLarge }
        let result = LibmihomoCompileModule(String(decoding: input, as: UTF8.self))
        guard let compiled = try? JSONDecoder().decode(Compilation.self, from: Data(result.utf8)) else {
            throw ModuleStoreError.invalid
        }
        if let error = compiled.error, !error.isEmpty { throw ProfileValidationError(message: error) }
        guard let format = compiled.format, !format.isEmpty else { throw ModuleStoreError.invalid }
        var draft = module
        draft.format = format
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.name = compiled.name.flatMap { $0.isEmpty ? nil : $0 } ?? format
        }
        draft.description = compiled.description ?? ""
        draft.parameters = compiled.parameters ?? []
        draft.warnings = compiled.warnings ?? []
        draft.scriptURLs = compiled.scriptURLs ?? []
        draft.fileURLs = compiled.fileURLs ?? []
        draft.panels = compiled.panels ?? []
        draft.scopeKey = compiled.scopeKey
        let scripts = Set(draft.scriptURLs), files = Set(draft.fileURLs)
        guard scripts.count <= 64, files.count <= 64 else { throw ModuleStoreError.tooLarge }
        draft.scripts = draft.scripts.filter { scripts.contains($0.key) }
        draft.files = draft.files.filter { files.contains($0.key) }
        return ModuleImpact(module: draft, details: compiled.impact)
    }

    private func resource(_ address: String, limit: Int, automatic: Bool) async throws -> Data {
        try Task.checkCancellation()
        guard limit > 0 else { throw ModuleStoreError.tooLarge }
        let url = try ModuleResourceFetcher.checkedURL(address)
        let data = try await fetch(url, limit, automatic)
        guard data.count <= limit else { throw ModuleStoreError.tooLarge }
        return data
    }

    private func text(_ address: String, limit: Int, automatic: Bool) async throws -> String {
        let data = try await resource(address, limit: limit, automatic: automatic)
        guard let value = String(data: data, encoding: .utf8) else { throw ModuleStoreError.notText }
        return value
    }

    /// A failed or cancelled refresh never touches the installed snapshot.
    public func download(_ module: MitmModule) async throws -> MitmModule {
        try await download(module, automatic: false)
    }

    private func download(_ module: MitmModule, automatic: Bool) async throws -> MitmModule {
        var draft = module
        if !draft.url.isEmpty {
            draft.source = try await text(draft.url, limit: MitmModule.maximumSourceBytes, automatic: automatic)
        }
        draft.updatedAt = .now
        draft.scripts = [:]
        draft.files = [:]
        draft = try preview(draft)
        // Review new remote resources before contacting them, not after downloading.
        if automatic, !Set(draft.scriptURLs).isSubset(of: module.scripts.keys) ||
            !Set(draft.fileURLs).isSubset(of: module.files.keys) {
            throw ReviewRequired(original: module, candidate: draft, newResources: true)
        }
        var remaining = Self.maximumCatalogBytes - draft.source.utf8.count
        var bodies: [Data: String] = [:]
        for address in draft.scriptURLs where draft.scripts[address] == nil {
            let limit = min(remaining, Self.maximumScriptBytes)
            let bytes = try await resource(address, limit: limit, automatic: automatic)
            if let existing = bodies[bytes] {
                draft.scripts[address] = existing
                continue
            }
            guard let script = String(data: bytes, encoding: .utf8) else { throw ModuleStoreError.notText }
            bodies[bytes] = script
            draft.scripts[address] = script
            remaining -= bytes.count
        }
        for address in draft.fileURLs where draft.files[address] == nil {
            let limit = min(remaining, Self.maximumFileBytes)
            let data = try await resource(address, limit: limit, automatic: automatic)
            draft.files[address] = data
            remaining -= data.count
        }
        try Task.checkCancellation()
        return draft.scriptURLs.isEmpty && draft.fileURLs.isEmpty ? draft : try preview(draft)
    }

    private struct ReviewRequired: Error {
        let original, candidate: MitmModule
        // A preview with missing dependencies cannot describe the full traffic scope.
        let newResources: Bool
    }

    /// Foreground checks only. Do not refresh a disabled module or one with policy access.
    public func refreshDueRemoteModules(at now: Date = .now) async {
        // SwiftUI may start a new foreground check before the cancelled
        // download has unwound. Recheck eligibility once it finishes.
        while let pending = refreshFinished {
            guard !Task.isCancelled else { return }
            await pending.wait()
        }
        guard !Task.isCancelled, loadError == nil else { return }
        let finished = AsyncOneShot()
        refreshFinished = finished
        defer {
            refreshFinished = nil
            finished.signal()
        }
        for id in modules.map(\.id) {
            guard !Task.isCancelled else { return }
            guard let saved = modules.first(where: { $0.id == id }), saved.automaticallyUpdates,
                  saved.enabled, !saved.allowPolicy, !saved.url.isEmpty, let checked = saved.updatedAt,
                  now.timeIntervalSince(max(checked, lastAttempt[id] ?? .distantPast)) >= 86_400 else { continue }
            do {
                var draft = try await download(saved, automatic: true)
                try Task.checkCancellation()
                guard let key = saved.scopeKey, !key.isEmpty, key == draft.scopeKey else {
                    throw ReviewRequired(original: saved, candidate: draft, newResources: false)
                }
                draft.updatedAt = now
                try save(draft)
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError || (error as? URLError)?.code == .cancelled { continue }
                if modules.first(where: { $0.id == id })?.revision == saved.revision {
                    lastAttempt[id] = now
                    if let review = error as? ReviewRequired {
                        pendingReviews[id] = ModuleAuthorizationChanges(
                            from: review.original, to: review.candidate, resourcesOnly: review.newResources
                        )
                        refreshErrors[id] = ModuleStoreError.review.localizedDescription
                    } else {
                        pendingReviews[id] = nil
                        refreshErrors[id] = error.localizedDescription
                    }
                }
            }
        }
    }

    private func validated(_ module: MitmModule) throws -> MitmModule {
        var draft = try preview(module)
        if !draft.allowPolicy { draft.allowControl = false }
        if draft.allowPolicy || draft.url.isEmpty { draft.automaticallyUpdates = false }
        if draft.enabled, !draft.scriptURLs.allSatisfy({ draft.scripts[$0] != nil }) {
            throw ModuleStoreError.missingScripts
        }
        if draft.enabled, !draft.fileURLs.allSatisfy({ draft.files[$0] != nil }) {
            throw ModuleStoreError.missingFiles
        }
        return draft
    }

    public func save(_ module: MitmModule) throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        let index = modules.firstIndex { $0.id == module.id }
        guard index.flatMap({ modules[$0].revision }) == module.revision else { throw ModuleStoreError.changed }
        var draft = try validated(module)
        if let index, modules[index] == draft { return }
        var next = modules
        draft.revision = UUID()
        if let index { next[index] = draft } else { next.append(draft) }
        try publish(next, checkRoutes: draft.enabled && draft.allowPolicy)
        refreshErrors[module.id] = nil
        pendingReviews[module.id] = nil
        lastAttempt[module.id] = nil
    }

    public var pausedModuleIDs: Set<UUID> {
        Set(modules.compactMap { module in
            guard !module.enabled, let revision = module.revision,
                  pausedRevisions[module.id] == revision else { return nil }
            return module.id
        })
    }

    /// The catalog is authoritative. A receipt by itself cannot switch anything
    /// on. Fresh revisions invalidate pending downloads and any stale receipts.
    public func pauseEnabledModules() throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        guard modules.contains(where: \.enabled) else { return }
        var next = modules
        let alreadyPaused = pausedModuleIDs
        var receipt = pausedRevisions.filter { alreadyPaused.contains($0.key) }
        for index in next.indices where next[index].enabled {
            let revision = UUID()
            next[index].enabled = false
            next[index].revision = revision
            receipt[next[index].id] = revision
        }
        // Write first. If publication fails, the new revisions never match.
        try JSONEncoder().encode(receipt).write(to: pauseFile, options: .atomic)
        try publish(next)
        pausedRevisions = receipt
    }

    public func resumePausedModules() throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        let paused = pausedModuleIDs
        guard !paused.isEmpty else { return }
        var next = modules
        for index in next.indices where paused.contains(next[index].id) {
            var module = next[index]
            module.enabled = true
            let checked = try validated(module)
            guard module.scopeKey != nil, checked.scopeKey == module.scopeKey else { throw ModuleStoreError.review }
            next[index] = checked
            next[index].revision = UUID()
        }
        try publish(next, checkRoutes: true)
        pausedRevisions = [:]
        try? FileManager.default.removeItem(at: pauseFile)
    }

    public func setEnabled(_ enabled: Bool, id: UUID) throws {
        guard let index = modules.firstIndex(where: { $0.id == id }) else { throw ModuleStoreError.changed }
        guard modules[index].enabled != enabled else { return }
        if enabled {
            var draft = modules[index]
            draft.enabled = true
            try save(draft)
        } else {
            // Even modules no longer understood by the compiler can be switched off.
            var next = modules
            next[index].enabled = false
            next[index].revision = UUID()
            try publish(next)
        }
    }

    public func remove(id: UUID) throws {
        try publish(modules.filter { $0.id != id })
        refreshErrors[id] = nil
        pendingReviews[id] = nil
        lastAttempt[id] = nil
    }

    public func move(fromOffsets offsets: IndexSet, toOffset destination: Int) throws {
        guard offsets.allSatisfy(modules.indices.contains), (0...modules.count).contains(destination) else {
            throw ModuleStoreError.changed
        }
        var next = modules
        let items = offsets.map { modules[$0] }
        for index in offsets.reversed() { next.remove(at: index) }
        next.insert(contentsOf: items, at: destination - offsets.count(in: 0..<destination))
        try publish(next, checkRoutes: true)
    }

    private static func sameRuntimeInput(_ lhs: MitmModule, _ rhs: MitmModule) -> Bool {
        lhs.id == rhs.id && lhs.url == rhs.url && lhs.source == rhs.source &&
            lhs.values == rhs.values && lhs.scripts == rhs.scripts && lhs.files == rhs.files &&
            lhs.allowPolicy == rhs.allowPolicy && lhs.allowControl == rhs.allowControl &&
            lhs.networkHosts == rhs.networkHosts && lhs.autoQUIC == rhs.autoQUIC
    }

    // Rebuild references on every write so reordering or deleting the first
    // module can never leave a stale owner. Equal URLs can have different versions.
    private nonisolated static func compacted(_ records: [MitmModule]) -> [MitmModule] {
        var owners: [Data: MitmModule.ScriptReference] = [:]
        var result = records
        for (index, record) in records.enumerated() {
            var refs: [String: MitmModule.ScriptReference] = [:]
            for url in record.scripts.keys.sorted() {
                guard let body = record.scripts[url] else { continue }
                let key = Data(body.utf8)
                if let owner = owners[key] {
                    refs[url] = owner
                    result[index].scripts.removeValue(forKey: url)
                } else {
                    owners[key] = .init(index: index, url: url)
                }
            }
            result[index].scriptRefs = refs.isEmpty ? nil : refs
        }
        return result
    }

    private func publish(_ next: [MitmModule], checkRoutes: Bool = false) throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        guard next != modules else { return }
        let data = try JSONEncoder().encode(Self.compacted(next))
        guard data.count <= Self.maximumCatalogBytes else { throw ModuleStoreError.tooLarge }
        // Preview already enforces per-module limits. Always permit disabling
        // or removing modules, including from older, over-limit catalogs.
        if checkRoutes, next.lazy.filter({ $0.enabled && $0.allowPolicy }).prefix(2).count == 2 {
            var error: NSError?
            LibmihomoValidateModuleRoutes(data, &error)
            if let error {
                if LibmihomoIsModuleRouteLimitError(error) { throw ModuleStoreError.routeLimit }
                throw ProfileValidationError(message: error.localizedDescription)
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        let needsReload = !modules.lazy.filter(\.enabled).elementsEqual(next.lazy.filter(\.enabled), by: Self.sameRuntimeInput)
        modules = next
        if needsReload {
            NotificationCenter.default.post(name: ProfileStore.activeContentDidChange, object: self)
        }
    }
}
