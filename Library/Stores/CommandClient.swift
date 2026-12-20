import Foundation
import Observation
// gomobile-generated types (LibmihomoCommandClient, LibmihomoCommandStatus,
// ClientBridge delegate) lack Sendable conformance; @preconcurrency downgrades
// the resulting strict-concurrency diagnostics on calls across the host/Go
// boundary.
@preconcurrency import Libmihomo

public struct ScriptJobInfo: Decodable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let cron: String?
    public let rawName: String?
    public let moduleID: String?
    public let kind: String?
}

private enum ScriptJobError: LocalizedError {
    case unavailable

    var errorDescription: String? {
        String(localized: "This script job is no longer available. Go back and refresh the job list.", bundle: .main)
    }
}

public enum CommandConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
}

struct ReloadMemoryError: LocalizedError {
    var errorDescription: String? {
        String(localized: "The VPN needs more memory to apply your changes. It is still using the previous configuration.", bundle: .main)
    }
}

/// Host-app-side counterpart to the gRPC command server running inside
/// the Network Extension. Subscribes to `Status` (traffic + memory) and,
/// only while the Logs tab is visible AND the app is foreground, the
/// `Log` stream — over a Unix-domain socket in the App Group container.
/// Exposes the unary `reload` RPC the host calls when the user changes
/// the active profile, edits the active YAML, or toggles a runtime
/// setting. Log level changes use a lightweight refresh command.
///
/// The actual gRPC speaking is done in Go (`Libmihomo.CommandClient`),
/// matching sing-box's libbox approach. Swift only implements a delegate
/// protocol the Go runtime calls back into; this keeps the dependency
/// footprint on the Swift side at zero (no grpc-swift).
@MainActor @Observable
public final class CommandClient: ControllerTransport {
    public private(set) var connectionState: CommandConnectionState = .disconnected
    public private(set) var lastDisconnectMessage: String?
    public private(set) var logs: [LogEntry] = []
    public private(set) var traffic: TrafficSnapshot = .zero
    private(set) var trafficSampleDate: Date = .distantPast
    @ObservationIgnored var onTrafficSample: ((TrafficSnapshot, Date) -> Void)?
    /// Memory used by the *extension* process. Reported by the server in
    /// every Status frame so the host always reads the right process'
    /// usage (the host app has a separate, much larger jetsam budget).
    public private(set) var memory: MemoryStats = .zero

    nonisolated public static let maxLogBuffer = 1500

    /// Soft cap above which we trim back down to `maxLogBuffer`. Trimming
    /// every append at exactly the cap is `removeFirst(1)` — O(n) on an
    /// `Array` of 1500 entries, paid every single log frame. Letting the
    /// buffer overshoot by 25% before a single bulk trim amortizes the
    /// memmove across ~375 appends, turning the per-append cost into O(1).
    private static let trimThreshold = maxLogBuffer + maxLogBuffer / 4

    /// The log stream and its in-memory buffer only exist while the
    /// Logs tab requests them AND the host app is foreground. Off by
    /// default so a host app that never visits the Logs tab pays no
    /// buffer cost — and never leaves a gRPC log stream open against
    /// a suspended reader, which would backpressure mihomo's logger.
    @ObservationIgnored private var logBufferingEnabled = false

    @ObservationIgnored private var statusStream: CommandSubscription?
    @ObservationIgnored private var logStream: CommandSubscription?
    private var goClient: LibmihomoCommandClient? { statusStream?.client }

    @ObservationIgnored private var logReconnectTask: Task<Void, Never>?

    // Reconnect bookkeeping. The extension may not be up the moment the
    // host app first calls connect(); a simple capped backoff handles
    // the racing-startup case as well as transient drops.
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    private var shouldRun: Bool { reconnectTask != nil }
    @ObservationIgnored private var appIsActive: Bool = true

    public init() {}

    deinit {
        reconnectTask?.cancel()
        logReconnectTask?.cancel()
    }

    public var isConnected: Bool {
        connectionState == .connected
    }

    public func connect() {
        guard !shouldRun else { return }
        connectionState = .connecting
        lastDisconnectMessage = nil
        reconnectTask = reconnect(.status)
        reconcileLogStreaming()
    }

    public func disconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        stopLogStreaming()
        statusStream = nil
        connectionState = .disconnected
        lastDisconnectMessage = nil
        // The last Status frame sticks around in `traffic`/`memory`
        // otherwise, so the Dashboard would keep rendering a non-zero
        // up/down rate and "N active" connections after disconnect —
        // reads like the tunnel is still doing work even though it's
        // gone. Zero them on teardown; the next reconnect will repopulate
        // from a fresh frame.
        trafficSampleDate = .distantPast
        traffic = .zero
        memory = .zero
    }

    public func clearLogs() {
        logStream?.bridge.pendingLogs.clear()
        logs.removeAll(keepingCapacity: false)
    }

    /// Asks the running mihomo core to re-read runtime_settings.json +
    /// the active profile YAML and hot-apply via hub.ApplyConfig. The
    /// host invokes this whenever the user changes the active profile,
    /// edits the active YAML, or toggles a runtime setting that needs
    /// a full rebuild (e.g. external controller).
    ///
    /// No-op (and not an error) when the gRPC connection isn't
    /// established yet: runtime_settings.json is the source of truth,
    /// so a tunnel that hasn't started will pick up the latest values
    /// on the next Start. Errors thrown here come from the Go core's
    /// reload. Preserve parse errors and localize memory refusals.
    public func reload() async throws {
        guard let client = goClient else { return }
        do {
            try await Task.detached { try client.reload() }.value
        } catch where LibmihomoIsReloadMemoryError(error as NSError) {
            throw ReloadMemoryError()
        } catch where LibmihomoIsRouteReconnectError(error as NSError) {
            throw NSError(domain: "ProxyCat.TunnelRouting", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Reconnect the VPN to apply the new tunnel routes.", bundle: .main)
            ])
        }
    }

    func refreshLogLevel() async throws {
        guard let client = goClient else { return }
        try await Task.detached { try client.refreshLogLevel() }.value
    }

    /// Sends a native-controller REST request through the command IPC
    /// channel. The Go side executes the HTTP request with net/http over
    /// mihomo's private controller Unix socket, so Swift never parses raw
    /// HTTP-over-UDS frames itself.
    public func sendControllerRequest(
        _ request: ControllerHTTPRequest,
        timeout: TimeInterval = 5
    ) async throws -> ControllerHTTPResponse {
        guard let client = goClient else { throw ControllerIPCError.notConnected }
        let timeoutMs = max(100, Int64((timeout * 1_000).rounded(.up)))
        let contentType = request.contentType ?? ""
        let body = request.body ?? Data()
        let response = try await Task.detached {
            try client.controllerRequest(
                request.method,
                path: request.path,
                contentType: contentType,
                body: body,
                timeoutMs: timeoutMs
            )
        }.value
        return ControllerHTTPResponse(status: response.status, body: response.body ?? Data())
    }

    public func listScriptJobs() async throws -> [ScriptJobInfo] {
        guard let client = goClient else { throw ControllerIPCError.notConnected }
        let data = try await Task.detached { try client.listScriptJobs() }.value
        return try JSONDecoder().decode([ScriptJobInfo].self, from: data)
    }

    public func handleNotificationTap(_ token: String) async throws {
        guard let client = goClient else { throw ControllerIPCError.notConnected }
        try await Task.detached { try client.handleNotificationTap(token) }.value
    }

    public func runScriptJob(_ job: ScriptJobInfo, input: String) async throws -> String {
        guard let client = goClient else { throw ControllerIPCError.notConnected }
        return try await Task.detached {
            let result = try client.runScriptJob(job.name, id_: job.id, input: input)
            guard !result.unavailable else { throw ScriptJobError.unavailable }
            return result.output
        }.value
    }

    /// Turn on log buffering. Subsequent log frames from the extension
    /// are appended to `logs` (capped by `maxLogBuffer`). The underlying
    /// gRPC log stream only runs while the app is active, so a suspended
    /// host app cannot backpressure the extension. Idempotent.
    public func enableLogBuffering() {
        logBufferingEnabled = true
        reconcileLogStreaming()
    }

    /// Stop live log buffering and discard the in-memory buffer. The
    /// gRPC log stream is closed too, so a backgrounded host can never
    /// hold mihomo's logger hostage. Idempotent — second call is a
    /// no-op (the buffer is already empty). For historical browsing the
    /// host reads the on-disk session log via Saved Logs; this in-memory
    /// buffer is strictly the "live page" data source.
    public func disableLogBuffering() {
        logBufferingEnabled = false
        stopLogStreaming()
        logs.removeAll(keepingCapacity: false)
    }

    /// Lets the app lifecycle suspend live log streaming before iOS freezes
    /// the host process. Status/unary IPC stays connected for foreground UI
    /// state; logs are the high-volume stream that must not be left open
    /// against a suspended reader.
    public func setAppActive(_ active: Bool) {
        guard appIsActive != active else { return }
        appIsActive = active
        reconcileLogStreaming()
    }

    // MARK: - Reconnect loop

    private func reconnect(_ kind: CommandSubscription.Kind) -> Task<Void, Never> {
        Task { [weak self] in
            await RetryLoop.run { [weak self] in
                // Hold only the bridge while waiting. The owner can release
                // the subscription and close its Go client at any time.
                guard let bridge = await self?.attemptConnect(kind) else { return false }
                await bridge.waitForDisconnect()
                return true
            }
        }
    }

    private func attemptConnect(_ kind: CommandSubscription.Kind) -> ClientBridge? {
        guard !Task.isCancelled else { return nil }
        switch kind {
        case .status:
            statusStream = nil
            connectionState = .connecting
            lastDisconnectMessage = nil
        case .logs:
            logStream = nil
        }

        do {
            if let stream = try CommandSubscription(owner: self, kind: kind) {
                switch kind {
                case .status: statusStream = stream
                case .logs: logStream = stream
                }
                return stream.bridge
            }
        } catch {
            if kind == .status { lastDisconnectMessage = error.localizedDescription }
        }
        if kind == .status { connectionState = .disconnected }
        return nil
    }

    // MARK: - Live logs

    private func reconcileLogStreaming() {
        if logBufferingEnabled, appIsActive, shouldRun {
            if logReconnectTask == nil { logReconnectTask = reconnect(.logs) }
        } else {
            stopLogStreaming()
        }
    }

    private func stopLogStreaming() {
        logReconnectTask?.cancel()
        logReconnectTask = nil
        logStream = nil
    }

    // MARK: - Bridge callbacks (called from Go via gomobile)

    fileprivate func didConnect(from bridgeID: UUID) {
        guard statusStream?.bridge.id == bridgeID else { return }
        connectionState = .connected
        lastDisconnectMessage = nil
    }

    fileprivate func didDisconnect(from bridgeID: UUID, message: String?) {
        guard statusStream?.bridge.id == bridgeID else { return }
        connectionState = shouldRun ? .connecting : .disconnected
        let message = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lastDisconnectMessage = message.isEmpty ? nil : message
    }

    fileprivate func didReceive(status: LibmihomoCommandStatus, from bridgeID: UUID, at date: Date) {
        guard statusStream?.bridge.id == bridgeID else { return }
        let snapshot = TrafficSnapshot(
            up: status.up,
            down: status.down,
            upTotal: status.upTotal,
            downTotal: status.downTotal,
            connections: status.connections,
            counterEpoch: status.counterEpoch
        )
        receiveTraffic(snapshot, at: date)
        let resident = Int(status.memoryResident)
        let budget = Int(status.memoryBudget)
        let available = max(0, budget - resident)
        memory = MemoryStats(resident: resident, available: available)
    }

    func receiveTraffic(_ snapshot: TrafficSnapshot, at date: Date) {
        guard snapshot.upTotal >= 0, snapshot.downTotal >= 0 else { return }
        trafficSampleDate = date
        traffic = snapshot
        onTrafficSample?(snapshot, date)
    }

    fileprivate func didReceive(logs entries: [LogEntry], from bridgeID: UUID) {
        // Never accept frames from a previous log subscription or the status stream.
        guard logStream?.bridge.id == bridgeID else { return }
        guard logBufferingEnabled else { return }
        guard !entries.isEmpty else { return }
        logs.append(contentsOf: entries)
        if logs.count > Self.trimThreshold {
            logs.removeFirst(logs.count - Self.maxLogBuffer)
        }
    }
}

/// A subscription owns exactly one Go client and its callback identity.
private final class CommandSubscription {
    enum Kind { case status, logs }

    let client: LibmihomoCommandClient
    let bridge: ClientBridge

    init?(owner: CommandClient, kind: Kind) throws {
        let config = LibmihomoCommandClientConfig()
        config.subscribeStatus = kind == .status
        config.subscribeLogs = kind == .logs
        config.statusIntervalMs = kind == .status ? 1_000 : 0
        let bridge = ClientBridge(owner: owner)
        guard let client = LibmihomoNewCommandClient(bridge, config) else { return nil }
        self.bridge = bridge
        self.client = client
        try client.connect(FilePath.commandSocketPath)
    }

    deinit {
        // Go waits for stream goroutines to exit. Keep that wait off the main actor.
        Task.detached { [client] in client.close() }
    }
}

/// Glue between the gomobile-generated delegate protocol and our Swift
/// view-model. Methods are invoked from arbitrary Go-runtime threads,
/// so every UI-touching update is dispatched onto the main actor.
private final class ClientBridge: NSObject, LibmihomoCommandClientDelegateProtocol, @unchecked Sendable {
    let id = UUID()
    let pendingLogs = PendingLogBatch(capacity: CommandClient.maxLogBuffer)
    private weak var owner: CommandClient?
    private let disconnect = AsyncOneShot()

    init(owner: CommandClient) {
        self.owner = owner
    }

    func waitForDisconnect() async {
        await disconnect.wait()
    }

    // MARK: LibmihomoCommandClientDelegateProtocol

    func onConnected() {
        let id = id
        Task { @MainActor [weak owner] in owner?.didConnect(from: id) }
    }

    func onDisconnected(_ message: String?) {
        let id = id
        Task { @MainActor [weak owner] in owner?.didDisconnect(from: id, message: message) }
        disconnect.signal()
    }

    func onStatus(_ status: LibmihomoCommandStatus?) {
        guard let status else { return }
        let id = id
        let receivedAt = Date()
        Task { @MainActor [weak owner] in owner?.didReceive(status: status, from: id, at: receivedAt) }
    }

    func onLog(_ level: Int, payload: String?, timestampNs: Int64) {
        let entry = LogEntry(rawLevel: level, message: payload ?? "", timestampNs: timestampNs)
        guard pendingLogs.enqueue(entry) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            owner?.didReceive(logs: pendingLogs.drain(), from: id)
        }
    }
}

/// The Go callback can outpace the main actor. Keep only the newest pending
/// lines and request one main-actor drain when the first line arrives.
final class PendingLogBatch: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var entries: [LogEntry] = []
    private var oldest = 0
    private var drainScheduled = false

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func enqueue(_ entry: LogEntry) -> Bool {
        lock.withLock {
            if entries.count < capacity {
                entries.append(entry)
            } else {
                entries[oldest] = entry
                oldest = (oldest + 1) % capacity
            }
            guard !drainScheduled else { return false }
            drainScheduled = true
            return true
        }
    }

    func drain() -> [LogEntry] {
        lock.withLock {
            defer {
                entries = []
                oldest = 0
                drainScheduled = false
            }
            guard oldest != 0 else { return entries }
            return Array(entries[oldest...] + entries[..<oldest])
        }
    }

    func clear() {
        lock.withLock {
            entries = []
            oldest = 0
        }
    }
}
