import Foundation
import Observation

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

/// The extension also reads this snapshot locally, with connection details
/// that never cross the status socket.
struct CoreStatus: Decodable, Sendable {
    struct Message: Decodable, Sendable {
        let id: UInt64
        let level: Int
        let time: Int64
        let message: String

        var entry: LogEntry { LogEntry(rawLevel: level, message: message, timestampNs: time) }
    }

    struct Row: Decodable, Sendable {
        let id: String
        let up, down: Int64
        let chains: [String]
        let rule, host: String
        var route: String?
    }

    let epoch: String
    let up, down, upTotal, downTotal, connections: Int64
    let resident, available: Int
    let cursor: UInt64
    let logs: [Message]
    let profileID: String?
    let rows: [Row]?

    var traffic: TrafficSnapshot {
        TrafficSnapshot(up: up, down: down, upTotal: upTotal, downTotal: downTotal,
                        connections: connections, counterEpoch: epoch)
    }
}

@MainActor @Observable
public final class CommandClient: ControllerTransport {
    public private(set) var connectionState: CommandConnectionState = .disconnected
    public private(set) var lastDisconnectMessage: String?
    public private(set) var logs: [LogEntry] = []
    public private(set) var traffic: TrafficSnapshot = .zero
    public private(set) var memory: MemoryStats = .zero
    private(set) var trafficSampleDate: Date = .distantPast
    @ObservationIgnored var onTrafficSample: ((TrafficSnapshot, Date) -> Void)?

    nonisolated public static let maxLogBuffer = 1500

    typealias SendRequest = @Sendable (ControllerHTTPRequest, Int) throws -> ControllerHTTPResponse
    private let send: SendRequest
    private let verifiedGrant: @Sendable () throws -> String?
    private let interval: Duration
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored private var session = UUID()
    @ObservationIgnored private var logRevision = 0
    @ObservationIgnored private var logCursor: UInt64?
    @ObservationIgnored private var logBufferingEnabled = false
    @ObservationIgnored private var appIsActive = true

    public convenience init() {
        self.init(interval: .seconds(1), send: Self.ipc)
    }

    init(interval: Duration, send: @escaping SendRequest,
         verifiedGrant: @escaping @Sendable () throws -> String? = SurgeCertificate.verifiedGrant) {
        self.interval = interval
        self.send = send
        self.verifiedGrant = verifiedGrant
    }

    deinit { polling?.cancel() }

    public var isConnected: Bool { connectionState == .connected }

    public func connect() {
        guard polling == nil else { return }
        connectionState = .connecting
        lastDisconnectMessage = nil
        polling = Task { [weak self, interval, send] in
            var backoff = ExponentialBackoff()
            while !Task.isCancelled {
                let deadline = ContinuousClock.now + interval
                guard let revision = self?.logRevision else { return }
                let cursor = self?.logCursor
                do {
                    let status = try await Task.detached {
                        let path = "/proxycat/status" + (cursor.map { "?since=\($0)" } ?? "")
                        let reply = try send(.init(method: "GET", path: path), 2_000)
                        guard reply.status == 200 else { throw URLError(.badServerResponse) }
                        return try JSONDecoder().decode(CoreStatus.self, from: reply.body)
                    }.value
                    guard !Task.isCancelled else { return }
                    self?.receive(status, logRevision: revision)
                    backoff.reset()
                    try? await Task.sleep(until: deadline, clock: .continuous)
                } catch {
                    guard !Task.isCancelled else { return }
                    self?.reset(state: .connecting, message: error.localizedDescription)
                    await backoff.sleep()
                }
            }
        }
    }

    public func disconnect() {
        polling?.cancel()
        polling = nil
        reset(state: .disconnected, message: nil)
    }

    private func reset(state: CommandConnectionState, message: String?) {
        session = UUID()
        connectionState = state
        lastDisconnectMessage = message
        logCursor = nil
        // These display-only zeros must never enter daily usage accounting.
        trafficSampleDate = .distantPast
        traffic = .zero
        memory = .zero
    }

    public func clearLogs() {
        restartLogs()
        logs.removeAll(keepingCapacity: false)
    }

    public func enableLogBuffering() {
        guard !logBufferingEnabled else { return }
        logBufferingEnabled = true
        restartLogs()
    }

    public func disableLogBuffering() {
        logBufferingEnabled = false
        clearLogs()
    }

    public func setAppActive(_ active: Bool) {
        guard appIsActive != active else { return }
        appIsActive = active
        restartLogs()
    }

    private func restartLogs() {
        // Invalidate an in-flight response and establish a fresh cursor on
        // the next tick. Never replay the interval spent in the background.
        logRevision &+= 1
        logCursor = nil
    }

    private func receive(_ status: CoreStatus, logRevision revision: Int) {
        if let epoch = traffic.counterEpoch, status.epoch != epoch {
            session = UUID()
            logCursor = nil
        }
        connectionState = .connected
        lastDisconnectMessage = nil
        memory = MemoryStats(resident: status.resident, available: status.available)
        receiveTraffic(status.traffic, at: .now)
        guard logBufferingEnabled, appIsActive, revision == logRevision else { return }
        defer { logCursor = status.cursor }
        guard let cursor = logCursor else { return }
        let entries = status.logs.filter { $0.id > cursor }.map(\.entry)
        guard !entries.isEmpty else { return }
        logs.append(contentsOf: entries)
        if logs.count > Self.maxLogBuffer {
            logs.removeFirst(logs.count - Self.maxLogBuffer)
        }
    }

    func receiveTraffic(_ snapshot: TrafficSnapshot, at date: Date) {
        guard snapshot.upTotal >= 0, snapshot.downTotal >= 0 else { return }
        trafficSampleDate = date
        traffic = snapshot
        onTrafficSample?(snapshot, date)
    }

    public func reload() async throws {
        guard isConnected else { return }
        let expected = session
        let grant = try await Task.detached(priority: .userInitiated, operation: verifiedGrant).value
        guard expected == session else { throw ControllerIPCError.notConnected }
        try await apply("/proxycat/reload", timeout: 120, body: grant.map { Data($0.utf8) })
    }

    func refreshLogLevel() async throws {
        try await apply("/proxycat/log-level", timeout: 5)
    }

    private func apply(_ path: String, timeout: TimeInterval, body: Data? = nil) async throws {
        guard isConnected else { return }
        let reply = try await sendControllerRequest(.init(method: "POST", path: path, body: body), timeout: timeout)
        guard reply.status != 204 else { return }
        let message = String(decoding: reply.body, as: UTF8.self)
        switch (reply.status, message) {
        case (409, "RELOAD_MEMORY"):
            throw ReloadMemoryError()
        case (409, "ROUTES_RECONNECT"):
            throw NSError(domain: "ProxyCat.TunnelRouting", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Reconnect the VPN to apply the new tunnel routes.", bundle: .main)
            ])
        default:
            throw MeowControllerError.requestFailed(status: reply.status, body: message)
        }
    }

    public func sendControllerRequest(
        _ request: ControllerHTTPRequest,
        timeout: TimeInterval = 5
    ) async throws -> ControllerHTTPResponse {
        guard isConnected else { throw ControllerIPCError.notConnected }
        try Task.checkCancellation()
        let expected = session
        guard timeout.isFinite else { throw URLError(.timedOut) }
        let timeoutMs = Int((max(0.1, min(timeout, 120)) * 1_000).rounded(.up))
        let response = try await Task.detached { [send] in try send(request, timeoutMs) }.value
        try Task.checkCancellation()
        guard expected == session else { throw ControllerIPCError.notConnected }
        return response
    }

    /// The Rust client and server bound both frames and enforce the native
    /// route allowlist. JSONDecoder decodes the base64 response directly.
    nonisolated static func ipc(_ request: ControllerHTTPRequest, timeoutMs: Int) throws -> ControllerHTTPResponse {
        try CoreBridge.call("ipc", [
            "method": request.method, "path": request.path,
            "body": request.body?.base64EncodedString() ?? "", "timeoutMs": timeoutMs,
        ])
    }
}
