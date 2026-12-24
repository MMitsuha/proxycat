import Foundation

/// The app and packet tunnel write the same short history. Never keep an
/// in-memory writer snapshot that could overwrite the other process's events
/// or restore history after the user clears it.
public final class NetworkEventStore: Sendable {
    public static let shared = NetworkEventStore(
        directory: FilePath.sharedDirectory.appendingPathComponent("NetworkTimeline", isDirectory: true)
    )

    let url: URL
    private let capacity: Int
    private let queue = DispatchQueue(label: "io.proxycat.network-events", qos: .utility)
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "NetworkEventStore")

    init(directory: URL, capacity: Int = 500) {
        self.url = directory.appendingPathComponent("events-v1.json")
        self.capacity = capacity
    }

    @discardableResult
    public func record(_ kind: NetworkEvent.Kind, at date: Date = Date()) -> UUID {
        let event = NetworkEvent(kind, at: date)
        queue.async { [self] in
            do {
                try write(adding: event)
            } catch {
                // Keep storage errors (which may contain file paths) out of logs.
                Self.logger.warning("Could not save network event")
            }
        }
        return event.id
    }

    /// Only compare consecutive snapshots of the same selectable groups.
    /// No attribution to a manual action, automatic selection or failover.
    public func observeProxyChanges(from previous: [Proxy], to current: [Proxy]) {
        guard !previous.isEmpty else { return }
        var before: [String: Proxy] = [:]
        for group in previous where group.isSelectable { before[group.name] = group }
        var changes = 0
        for group in current where group.isSelectable {
            guard let old = before[group.name], old.type == group.type,
                  let prior = old.now, !prior.isEmpty, let next = group.now, !next.isEmpty,
                  prior != next else { continue }
            changes += 1
        }
        if changes > 0 { record(.proxySelectionChanged(groups: changes)) }
    }

    public func events() async throws -> [NetworkEvent] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try read(from: url) })
            }
        }
    }

    public func clear() async throws {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result { try write(adding: nil) })
            }
        }
    }

    // Writes use atomic replacement, so readers see a complete old or new file.
    private func read(from url: URL) throws -> [NetworkEvent] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            let data = try Data(contentsOf: url)
            let events = try JSONDecoder().decode([NetworkEvent].self, from: data)
            return Array(events.prefix(capacity))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func write(adding event: NetworkEvent?) throws {
        // Exclude the directory so atomic replacements stay out of backups.
        var directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)

        var coordinationError: NSError?
        var result = Result<Void, Error>.failure(CocoaError(.fileWriteUnknown))
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &coordinationError) { location in
            result = Result {
                var events: [NetworkEvent] = []
                if let event {
                    events = try read(from: location)
                    // Writes from different processes may arrive out of timestamp order.
                    let index = events.firstIndex { $0.date <= event.date } ?? events.endIndex
                    events.insert(event, at: index)
                }
                try JSONFileStore.save(Array(events.prefix(capacity)), to: location.path)
            }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
    }
}
