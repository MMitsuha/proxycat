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

    @ObservationIgnored private var goClient: LibmihomoCommandClient?
    @ObservationIgnored private var bridge: ClientBridge?
    @ObservationIgnored private var bridgeID: UUID?

    @ObservationIgnored private var logGoClient: LibmihomoCommandClient?
    @ObservationIgnored private var logBridge: ClientBridge?
    @ObservationIgnored private var logBridgeID: UUID?
    @ObservationIgnored private var logReconnectTask: Task<Void, Never>?

    // Reconnect bookkeeping. The extension may not be up the moment the
    // host app first calls connect(); a simple capped backoff handles
    // the racing-startup case as well as transient drops.
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var shouldRun: Bool = false
    @ObservationIgnored private var appIsActive: Bool = true

    public init() {}

    public var isConnected: Bool {
        connectionState == .connected
    }

    public func connect() {
        guard !shouldRun else { return }
        shouldRun = true
        connectionState = .connecting
        lastDisconnectMessage = nil
        startReconnectLoop()
        reconcileLogStreaming()
    }

    public func disconnect() {
        shouldRun = false
        reconnectTask?.cancel()
        reconnectTask = nil
        stopLogStreaming()
        let oldClient = goClient
        goClient = nil
        bridge = nil
        bridgeID = nil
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
        // CommandClient.Close() in Go calls wg.Wait() — gRPC stream
        // teardown can take 100–500ms on a Unix socket, so do it off the
        // main actor to keep the UI responsive.
        if let oldClient {
            Task.detached { oldClient.close() }
        }
    }

    public func clearLogs() {
        logBridge?.pendingLogs.clear()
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

    private func startReconnectLoop() {
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var backoff = ExponentialBackoff()
            while !Task.isCancelled, self.shouldRun {
                let connected = await self.attemptConnect()
                if connected {
                    backoff.reset()
                    // Wait until the bridge signals disconnection.
                    await self.waitForDisconnect()
                    if !self.shouldRun { return }
                }
                await backoff.sleep()
            }
        }
    }

    private func attemptConnect() async -> Bool {
        // Tear down any leftover Go client from the previous attempt.
        // Otherwise its goroutines + gRPC connection leak across each
        // reconnect cycle and the bridge's stale signal can race the
        // new bridge.
        //
        // We MUST NOT await the disconnect: Go's wg.Wait() can take up
        // to 500ms, and awaiting a detached Task with .value would
        // suspend the main actor for that whole window, freezing
        // SwiftUI updates and user touches every reconnect. The new
        // bridge owns its own one-shot signal, so the old goroutines
        // shutting down in the background can't race it.
        if let old = goClient {
            goClient = nil
            bridge = nil
            bridgeID = nil
            Task.detached { old.close() }
        }

        connectionState = .connecting
        lastDisconnectMessage = nil

        let config = LibmihomoCommandClientConfig()
        config.subscribeStatus = true
        config.subscribeLogs = false
        config.statusIntervalMs = 1_000

        let bridge = ClientBridge(owner: self)
        guard let client = LibmihomoNewCommandClient(bridge, config) else {
            connectionState = .disconnected
            return false
        }
        self.bridge = bridge
        self.bridgeID = bridge.id
        self.goClient = client
        do {
            try client.connect(FilePath.commandSocketPath)
            return true
        } catch {
            client.close()
            self.goClient = nil
            self.bridge = nil
            self.bridgeID = nil
            self.connectionState = .disconnected
            self.lastDisconnectMessage = error.localizedDescription
            return false
        }
    }

    private func waitForDisconnect() async {
        guard let bridge else { return }
        await bridge.waitForDisconnect()
    }

    // MARK: - Live logs

    private func reconcileLogStreaming() {
        if logBufferingEnabled, appIsActive, shouldRun {
            startLogReconnectLoop()
        } else {
            stopLogStreaming()
        }
    }

    private func startLogReconnectLoop() {
        guard logReconnectTask == nil else { return }
        logReconnectTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var backoff = ExponentialBackoff()
            while !Task.isCancelled, self.logBufferingEnabled, self.appIsActive, self.shouldRun {
                let connected = await self.attemptLogConnect()
                if connected {
                    backoff.reset()
                    await self.waitForLogDisconnect()
                    if !self.logBufferingEnabled || !self.appIsActive || !self.shouldRun {
                        return
                    }
                }
                await backoff.sleep()
            }
        }
    }

    private func stopLogStreaming() {
        logReconnectTask?.cancel()
        logReconnectTask = nil
        let oldClient = logGoClient
        logGoClient = nil
        logBridge = nil
        logBridgeID = nil
        if let oldClient {
            Task.detached { oldClient.close() }
        }
    }

    private func attemptLogConnect() async -> Bool {
        if let old = logGoClient {
            logGoClient = nil
            logBridge = nil
            logBridgeID = nil
            Task.detached { old.close() }
        }

        let config = LibmihomoCommandClientConfig()
        config.subscribeStatus = false
        config.subscribeLogs = true
        config.statusIntervalMs = 0

        let bridge = ClientBridge(owner: self)
        guard let client = LibmihomoNewCommandClient(bridge, config) else {
            return false
        }
        self.logBridge = bridge
        self.logBridgeID = bridge.id
        self.logGoClient = client
        do {
            try client.connect(FilePath.commandSocketPath)
            return true
        } catch {
            client.close()
            self.logGoClient = nil
            self.logBridge = nil
            self.logBridgeID = nil
            return false
        }
    }

    private func waitForLogDisconnect() async {
        guard let logBridge else { return }
        await logBridge.waitForDisconnect()
    }

    // MARK: - Bridge callbacks (called from Go via gomobile)

    fileprivate func didConnect(from bridgeID: UUID) {
        guard self.bridgeID == bridgeID else { return }
        connectionState = .connected
        lastDisconnectMessage = nil
    }

    fileprivate func didDisconnect(from bridgeID: UUID, message: String?) {
        guard self.bridgeID == bridgeID else { return }
        connectionState = shouldRun ? .connecting : .disconnected
        let message = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lastDisconnectMessage = message.isEmpty ? nil : message
    }

    fileprivate func didReceive(status: LibmihomoCommandStatus, from bridgeID: UUID, at date: Date) {
        guard self.bridgeID == bridgeID else { return }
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
        // Match only the log-stream bridge. The status bridge configures
        // subscribeLogs=false so it should never call this — but if a
        // future change ever enabled logs there, accepting frames from
        // both bridges would let log events survive after
        // disableLogBuffering nils out logBridgeID (because the status
        // bridge stays connected for traffic/memory), leaking into a
        // buffer the view believes is empty.
        guard self.logBridgeID == bridgeID else { return }
        guard logBufferingEnabled else { return }
        guard !entries.isEmpty else { return }
        logs.append(contentsOf: entries)
        if logs.count > Self.trimThreshold {
            logs.removeFirst(logs.count - Self.maxLogBuffer)
        }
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
