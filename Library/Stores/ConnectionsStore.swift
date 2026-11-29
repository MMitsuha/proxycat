import Foundation
import Observation

public enum ConnectionSortOrder: CaseIterable, Hashable, Sendable {
    case newest
    case traffic
    case speed
}

/// Polls mihomo's `/connections` over the App-Group Unix-domain socket
/// once per second and exposes the live list to SwiftUI. One instance
/// per ConnectionsView appearance — not a shared singleton, so the
/// poller is torn down when the user leaves the screen.
///
/// Replaced an earlier WebSocket implementation that ran over the
/// loopback HTTP listener. The wire shape is identical (mihomo's
/// connectionRouter returns the same snapshot JSON whether the request
/// upgrades or not), so the rate of UI refresh is the same — it just
/// rides the command IPC now and stays up regardless of the user's
/// "Disable Web Controller" toggle.
@MainActor @Observable
public final class ConnectionsStore {
    public private(set) var connections: [Connection] = []
    public private(set) var uploadTotal: Int64 = 0
    public private(set) var downloadTotal: Int64 = 0
    public private(set) var isStreaming: Bool = false
    public private(set) var hasSnapshot: Bool = false
    public private(set) var loadError: String?
    public private(set) var actionError: String?
    public private(set) var isClosing: Bool = false

    /// User's search box content. Two-way: the view binds it to a
    /// `.searchable` field; the didSet debounces and recomputes
    /// `filteredConnections`. Skip when the value didn't change so a
    /// re-render that re-binds the same string doesn't kick a
    /// pointless debounce + refilter pass.
    public var searchQuery: String = "" {
        didSet {
            guard searchQuery != oldValue else { return }
            scheduleFilterDebounce()
        }
    }

    public var sortOrder: ConnectionSortOrder = .newest {
        didSet {
            if sortOrder != oldValue { recomputeFilter() }
        }
    }

    /// Visible connections in display order, updated before rendering.
    public private(set) var filteredConnections: [Connection] = []

    /// `chain → bytes/sec` aggregate, mirroring metacubexd's
    /// `speedGroupByName`. Useful for color-coding rows by outbound.
    public private(set) var speedByChain: [String: Int64] = [:]

    @ObservationIgnored private let controller: MihomoController
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var filterDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var appliedQuery = ""
    /// Bumped by stop(); a poll task that outlives its generation must
    /// not apply a snapshot or clear `isStreaming` after a restart.
    @ObservationIgnored private var generation = 0

    /// Reused across polls to avoid allocating a fresh ID→connection
    /// dictionary at 1 Hz. Never published to SwiftUI, so the buffer
    /// keeps its storage between polls.
    @ObservationIgnored private var prevByID: [String: Connection] = [:]
    @ObservationIgnored private var lastSnapshotTime: ContinuousClock.Instant?

    /// Polling interval. Matches the WebSocket cadence the server-side
    /// /connections endpoint pushes at, so the UI feels identical.
    private static let pollInterval: Duration = .milliseconds(1_000)

    public init(transport: any ControllerTransport) {
        self.controller = MihomoController(transport: transport)
    }

    private func scheduleFilterDebounce() {
        filterDebounceTask?.cancel()
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            appliedQuery = ""
            recomputeFilter()
            return
        }
        filterDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.appliedQuery = query
            self.recomputeFilter()
        }
    }

    private func recomputeFilter() {
        let matches = Self.applyFilter(query: appliedQuery, to: connections)
        // Swift's stable sort keeps newest-first order for equal metrics.
        switch sortOrder {
        case .newest: filteredConnections = matches
        case .traffic: filteredConnections = matches.sorted { $0.totalBytes > $1.totalBytes }
        case .speed: filteredConnections = matches.sorted { $0.totalSpeed > $1.totalSpeed }
        }
    }

    private static func applyFilter(query: String, to connections: [Connection]) -> [Connection] {
        guard !query.isEmpty else { return connections }
        return connections.filter { connection in
            let metadata = connection.metadata
            let fields = [
                metadata.targetAddress, metadata.destinationAddress, metadata.sourceAddress,
                metadata.sniffHost ?? "", metadata.process, metadata.processPath,
                metadata.network, metadata.type, connection.rule, connection.rulePayload
            ]
            return fields.contains { $0.localizedStandardContains(query) }
                || connection.chains.contains { $0.localizedStandardContains(query) }
        }
    }

    public func start() {
        guard pollTask == nil else { return }
        appliedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        generation &+= 1
        let generation = self.generation
        pollTask = Task { @MainActor [weak self] in
            await RetryLoop.run { [weak self] in
                guard let self else { return true }
                return await self.runPollLoop(generation: generation)
            }
            guard let self, generation == self.generation else { return }
            self.isStreaming = false
        }
    }

    public func stop() {
        generation &+= 1
        pollTask?.cancel()
        pollTask = nil
        filterDebounceTask?.cancel()
        filterDebounceTask = nil
        isStreaming = false
        hasSnapshot = false
        isClosing = false
        // Drop the snapshot too — otherwise on reconnect, rows from the
        // previous session render until the first fresh poll lands, and
        // a swipe-close in that gap would target a stale ID against the
        // new controller.
        connections = []
        filteredConnections = []
        uploadTotal = 0
        downloadTotal = 0
        speedByChain = [:]
        loadError = nil
        actionError = nil
        prevByID.removeAll(keepingCapacity: true)
        lastSnapshotTime = nil
    }

    deinit {
        pollTask?.cancel()
        filterDebounceTask?.cancel()
    }

    public func close(id: String) async {
        await performClose(id: id)
    }

    public func closeAll() async {
        await performClose(id: nil)
    }

    public func clearActionError() {
        actionError = nil
    }

    private func performClose(id: String?) async {
        guard !isClosing else { return }
        let generation = self.generation
        isClosing = true
        actionError = nil
        defer {
            if generation == self.generation { isClosing = false }
        }
        do {
            if let id {
                try await controller.closeConnection(id: id)
            } else {
                try await controller.closeAllConnections()
            }
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            actionError = error.localizedDescription
        }
    }

    // MARK: - Private

    /// One iteration of the poll-and-sleep cycle. Returns true on a
    /// successfully decoded snapshot so `RetryLoop` resets its backoff —
    /// transport / HTTP failures keep the backoff growing so a stuck
    /// extension doesn't pin the loop hot.
    private func runPollLoop(generation: Int) async -> Bool {
        do {
            let snapshot = try await controller.connections()
            try Task.checkCancellation()
            guard generation == self.generation else { return false }
            apply(snapshot)
            isStreaming = true
            loadError = nil
        } catch is CancellationError {
            return true
        } catch {
            guard generation == self.generation else { return false }
            loadError = error.localizedDescription
            isStreaming = false
            return false
        }

        // Wait the rest of the interval before the next poll. Cancellation
        // throws out of `Task.sleep`, which we treat as a clean exit
        // (RetryLoop will see `Task.isCancelled` and stop).
        try? await Task.sleep(for: Self.pollInterval)
        return true
    }

    func apply(_ snapshot: ConnectionsSnapshot, at instant: ContinuousClock.Instant = .now) {
        // Poll latency and retry delays both count toward the sampling interval.
        let seconds = lastSnapshotTime.map { $0.duration(to: instant) / .seconds(1) } ?? 0
        lastSnapshotTime = instant
        let prev = connections
        prevByID.removeAll(keepingCapacity: true)
        prevByID.reserveCapacity(prev.count)
        for c in prev { prevByID[c.id] = c }

        let incoming = snapshot.connections ?? []
        var next: [Connection] = []
        next.reserveCapacity(incoming.count)
        var chainSpeeds: [String: Int64] = [:]
        chainSpeeds.reserveCapacity(prevByID.count)

        // A negative cumulative count cannot establish a baseline. Once the
        // row returns with valid totals, its first rate starts at zero.
        for var c in incoming where c.upload >= 0 && c.download >= 0 {
            if let p = prevByID[c.id], seconds > 0 {
                c.uploadSpeed = Self.bytesPerSecond(delta: c.upload - p.upload, seconds: seconds)
                c.downloadSpeed = Self.bytesPerSecond(delta: c.download - p.download, seconds: seconds)
            } else {
                c.uploadSpeed = 0
                c.downloadSpeed = 0
            }
            next.append(c)
            for chain in c.chains {
                chainSpeeds[chain] = TrafficSnapshot.addBytes(chainSpeeds[chain, default: 0], c.downloadSpeed)
            }
        }

        // Most-recent first by start time. Stable to keep the table from
        // shuffling when several connections share a timestamp (DoH does
        // this routinely).
        next.sort { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start > rhs.start }
            return lhs.id < rhs.id
        }
        connections = next
        uploadTotal = max(0, snapshot.uploadTotal)
        downloadTotal = max(0, snapshot.downloadTotal)
        speedByChain = chainSpeeds
        recomputeFilter()
        hasSnapshot = true
    }

    private static func bytesPerSecond(delta: Int64, seconds: Double) -> Int64 {
        let rate = Double(max(0, delta)) / seconds
        return Int64(exactly: rate.rounded(.towardZero)) ?? .max
    }
}
