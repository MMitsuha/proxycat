import Foundation
import Observation

/// Shared bounds and native policy review for the host and the packet extension.
enum SurgeCatalog {
    private static let maximumBytes = 8 * 1024 * 1024

    static func load(_ file: URL) throws -> [SurgeModule] {
        let data: Data
        do {
            let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType
            guard type == .typeRegular else { throw ModuleStoreError.unreadable }
            data = try SurgeModule.read(file, limit: maximumBytes)
        } catch where error.isFileNotFound {
            return []
        }
        let modules = try JSONDecoder().decode([SurgeModule].self, from: data)
        try validate(modules)
        return modules
    }

    private static func validate(_ modules: [SurgeModule]) throws {
        guard modules.count <= 128 else { throw ModuleStoreError.tooLarge }
        var ids = Set<UUID>()
        var origins = [UUID?: Set<URL>]()
        for module in modules {
            guard ids.insert(module.id).inserted else { throw ModuleStoreError.unreadable }
            guard module.source.utf8.count <= SurgeModule.maximumSourceBytes else { throw ModuleStoreError.tooLarge }
            guard !module.url.isEmpty else { continue }
            let url = try ModuleResourceFetcher.checkedURL(module.url)
            guard module.updatedAt != nil else { throw ModuleStoreError.changed }
            guard origins[module.profileID, default: []].insert(url).inserted else { throw ModuleStoreError.changed }
        }
    }

    static func encode(_ modules: [SurgeModule]) throws -> Data {
        try validate(modules)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(modules)
        guard data.count <= maximumBytes else { throw ModuleStoreError.tooLarge }
        return data
    }

    static func review(_ data: Data, profileID: UUID?, yaml: String? = nil) throws -> SurgeReview {
        var args: [String: Any] = ["catalog": try JSONSerialization.jsonObject(with: data)]
        if let profileID { args["profileID"] = profileID.uuidString }
        if let yaml { args["yaml"] = yaml }
        return try CoreBridge.call("surge.review", args)
    }
}

/// Only the host writes this catalog. Pending updates never reach the tunnel
/// until the user has reviewed the combined policy and explicitly saved it.
@MainActor @Observable
public final class ModuleStore {
    public static let shared = ModuleStore(
        file: FilePath.moduleFilePath, activeProfileID: { RuntimeSettings.shared.activeProfileID }
    )
    public private(set) var modules: [SurgeModule] = []
    public private(set) var loadError: String?
    public private(set) var refreshErrors: [UUID: String] = [:]
    public private(set) var pendingReviews: [UUID: SurgeModule] = [:]

    private let file: URL
    private let activeProfileID: () -> UUID?
    private let certificate: () throws -> SurgeCertificate.Status
    private let fetch: @Sendable (URL, Int, Bool) async throws -> Data
    @ObservationIgnored private var refreshFinished: AsyncOneShot?
    @ObservationIgnored private var lastAttempt: [UUID: Date] = [:]
    @ObservationIgnored private var downloads: [UUID: UUID] = [:]
    @ObservationIgnored private var deletedIDs = Set<UUID>()

    init(file: URL, fetch: @escaping @Sendable (URL, Int, Bool) async throws -> Data = ModuleResourceFetcher.fetch,
         activeProfileID: @escaping () -> UUID? = { nil },
         certificate: @escaping () throws -> SurgeCertificate.Status = { try SurgeCertificate.status(createIfNeeded: false) }) {
        self.file = file
        self.activeProfileID = activeProfileID
        self.certificate = certificate
        self.fetch = fetch
        do {
            modules = try SurgeCatalog.load(file)
        } catch {
            loadError = ModuleStoreError.unreadable.localizedDescription
        }
    }

    public func preview(_ module: SurgeModule) throws -> SurgeReview {
        _ = try SurgeCatalog.encode([module])
        return try CoreBridge.call("surge.inspect", ["source": module.source, "values": module.values])
    }

    public func review(_ modules: [SurgeModule], profileID: UUID?, yaml: String? = nil) throws -> SurgeReview {
        try SurgeCatalog.review(SurgeCatalog.encode(modules), profileID: profileID, yaml: yaml)
    }

    private func checkRevision(_ module: SurgeModule) throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        let saved = modules.first { $0.id == module.id }
        guard !deletedIDs.contains(module.id), module.revision == (saved?.revision ?? module.id) else {
            throw ModuleStoreError.changed
        }
    }

    public func download(_ module: SurgeModule) async throws -> SurgeModule {
        try await download(module, automatic: false)
    }

    private func download(_ module: SurgeModule, automatic: Bool) async throws -> SurgeModule {
        try Task.checkCancellation()
        try checkRevision(module)
        let url = try ModuleResourceFetcher.checkedURL(module.url)
        let token = UUID()
        downloads[module.id] = token
        defer { if downloads[module.id] == token { downloads[module.id] = nil } }

        let data = try await fetch(url, SurgeModule.maximumSourceBytes, automatic)
        try Task.checkCancellation()
        try checkRevision(module)
        guard downloads[module.id] == token else { throw CancellationError() }
        var draft = module
        let source = try SurgeModule.sourceText(data)
        let changed = !module.source.utf8.elementsEqual(source.utf8)
        if changed {
            draft.enabled = false
            draft.source = source
        }
        draft.updatedAt = .now
        do {
            _ = try preview(draft)
        } catch where changed && !draft.values.isEmpty {
            // An author can remove a parameter. Try the new defaults in the
            // unapproved draft, leaving the running values untouched.
            draft.values.removeAll()
            _ = try preview(draft)
        }
        return draft
    }

    public func refreshDueRemoteModules(at now: Date = .now) async {
        // A new foreground check can arrive while a cancelled fetch unwinds.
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
                  saved.enabled, !saved.url.isEmpty, let checked = saved.updatedAt,
                  downloads[id] == nil, pendingReviews[id] == nil,
                  now.timeIntervalSince(max(checked, lastAttempt[id] ?? .distantPast)) >= 86_400 else { continue }
            do {
                var draft = try await download(saved, automatic: true)
                try Task.checkCancellation()
                try checkRevision(saved)
                draft.updatedAt = now
                if saved.source.utf8.elementsEqual(draft.source.utf8) {
                    try save(draft)
                } else {
                    pendingReviews[id] = draft
                    refreshErrors[id] = nil
                    lastAttempt[id] = now
                }
            } catch {
                guard !Task.isCancelled else { return }
                if !error.isCancellation, modules.first(where: { $0.id == id })?.revision == saved.revision {
                    lastAttempt[id] = now
                    refreshErrors[id] = error.localizedDescription
                }
            }
        }
    }

    public func save(_ module: SurgeModule) throws {
        try checkRevision(module)
        let info = try preview(module)
        var draft = module
        if draft.name.trimmed.isEmpty { draft.name = info.name.nonEmpty ?? "Surge" }
        if draft.url.isEmpty { draft.automaticallyUpdates = false }
        if info.rules.isEmpty { draft.allowPolicy = false }
        if !info.needsHTTPS { draft.allowHTTPS = false }
        if !draft.allowHTTPS { draft.caFingerprint = "" }
        var next = modules
        if let index = next.firstIndex(where: { $0.id == draft.id }) {
            if draft == next[index], draft.sameExecution(as: next[index]) { return }
            next[index] = draft
        } else {
            next.append(draft)
        }
        try publish(next, changed: [draft.id])
    }

    public func setEnabled(_ enabled: Bool, id: UUID) throws {
        guard let index = modules.firstIndex(where: { $0.id == id }) else { throw ModuleStoreError.changed }
        guard modules[index].enabled != enabled else { return }
        var next = modules
        next[index].enabled = enabled
        if enabled {
            try save(next[index])
        } else {
            next[index].clearGrants()
            try publish(next, changed: [id])
        }
    }

    /// One atomic revocation is always possible after losing CA trust,
    /// including when removing only an exclusion would expand another grant.
    public func disableHTTPSModules() throws {
        var next = modules
        var changed = Set<UUID>()
        for index in next.indices where next[index].allowHTTPS {
            next[index].enabled = false
            next[index].clearGrants()
            changed.insert(next[index].id)
        }
        guard !changed.isEmpty else { return }
        try publish(next, changed: changed)
    }

    public func remove(id: UUID) throws {
        guard modules.contains(where: { $0.id == id }) else { throw ModuleStoreError.changed }
        try publish(modules.filter { $0.id != id }, changed: [id])
    }

    public func move(fromOffsets offsets: IndexSet, toOffset destination: Int) throws {
        guard offsets.allSatisfy(modules.indices.contains), (0...modules.count).contains(destination) else {
            throw ModuleStoreError.changed
        }
        var next = modules
        let items = offsets.map { modules[$0] }
        for index in offsets.reversed() { next.remove(at: index) }
        next.insert(contentsOf: items, at: destination - offsets.count(in: 0..<destination))
        let changed = Set(next.indices.filter { next[$0].id != modules[$0].id }.map { next[$0].id })
        guard !changed.isEmpty else { return }
        try publish(next, changed: changed)
    }

    private func publish(_ proposed: [SurgeModule], changed: Set<UUID>) throws {
        guard loadError == nil else { throw ModuleStoreError.unreadable }
        // A second host editor may have revoked a different module since
        // this catalog was opened. Never publish an older copy of that row.
        guard try SurgeCatalog.load(file) == modules else { throw ModuleStoreError.changed }
        var next = proposed
        for index in next.indices where changed.contains(next[index].id) { next[index].revision = UUID() }
        let data = try SurgeCatalog.encode(next)

        // Recheck every affected combination, including when a removal exposes
        // hosts or headers from another module. The global policy runs first.
        let before = modules.filter(\.enabled)
        let after = next.filter(\.enabled)
        let scopes = Set((before + after).map(\.profileID))
        var status: SurgeCertificate.Status?
        var reload = false
        let selected = activeProfileID()
        for scope in scopes {
            let old = before.filter { $0.profileID == nil || $0.profileID == scope }
            let new = after.filter { $0.profileID == nil || $0.profileID == scope }
            let executionChanged = !old.elementsEqual(new, by: { $0.sameExecution(as: $1) })
            if executionChanged && (scope == nil || scope == selected) { reload = true }
            guard executionChanged || new.contains(where: { changed.contains($0.id) && $0.allowHTTPS }) else { continue }
            guard !new.isEmpty else { continue }
            let result = try SurgeCatalog.review(data, profileID: scope)
            if result.needsHTTPS {
                if status == nil { status = try certificate() }
                try SurgeCertificate.validate(status, for: new)
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        modules = next
        for id in changed {
            // The original, never-published editor copy can outlive its row.
            if !next.contains(where: { $0.id == id }) { deletedIDs.insert(id) }
            pendingReviews[id] = nil
            refreshErrors[id] = nil
            lastAttempt[id] = nil
        }
        if reload { NotificationCenter.default.post(name: ProfileStore.activeContentDidChange, object: self) }
    }
}
