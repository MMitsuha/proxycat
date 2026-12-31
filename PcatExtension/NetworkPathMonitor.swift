import Foundation
import Library
import Network

/// Watches the OS default network path and nudges meow-rs when it changes.
///
/// Refresh DNS and adapter pools after network transitions. On macOS,
/// the physical interface is sampled before installing the tunnel routes.
///
/// All mutable state lives on one serial queue. The class deliberately
/// owns the whole debounce / generation state machine so
/// `PacketTunnelProvider` only has to call `start`, `stop`, and
/// `handleWake` (plus `startAndWaitForPath`, `requireUplink`, and
/// `beginStartupSettleWindow` on macOS).
final class NetworkPathMonitor {
    private enum Baseline: String {
        case awaiting
        case sawUnsatisfied
        case established
    }

    /// How long to coalesce NWPathMonitor updates before nudging meow-rs.
    /// iOS often emits two or three updates back-to-back during a single
    /// transition (e.g. "Wi-Fi up but unsatisfied" → "cellular satisfied"
    /// → "Wi-Fi satisfied" all within a second); collapse them so meow-rs
    /// only refreshes once per real-world transition.
    private static let pathChangeDebounce: DispatchTimeInterval = .milliseconds(500)
    /// Short post-start grace window during which non-transport path
    /// settling (e.g. auxiliary interfaces or flags stabilizing right after
    /// utun comes up) refreshes meow-rs without tearing down active tunnels.
    private static let startupSettleWindow: DispatchTimeInterval = .milliseconds(1500)
    private static let wakeConnectionCloseMinimumInterval: TimeInterval = 30

    private let logger: ProxyCatLogger
    private let queue = DispatchQueue(label: "io.proxycat.pcat.path", qos: .utility)

    private var monitor: NWPathMonitor?
    private var timeline = NetworkPathRecorder()
    private var generation = 0
    private var baseline: Baseline = .awaiting
    private var currentSignature: NetworkPathSignature?
    private var startupSettleDeadline: DispatchTime?
    private var pendingWorkItem: DispatchWorkItem?
    private var pendingClosesConnections = false
    private var pendingReason: String?
    private var lastWakeConnectionCloseAt: Date?

    init(logger: ProxyCatLogger) {
        self.logger = logger
    }

    deinit {
        pendingWorkItem?.cancel()
        monitor?.cancel()
    }

    #if os(macOS)
    private var uplink = TunnelUplink()

    func requireUplink() throws {
        try queue.sync { try uplink.requireUsable() }
    }

    /// Provider downloads and DNS queries can begin inside the core's Start.
    /// Bound the wait even if Network.framework never delivers a first path.
    func startAndWaitForPath() async throws {
        let (ready, signal) = AsyncStream<Void>.makeStream()
        start(onUpdate: { signal.finish() })
        queue.asyncAfter(deadline: .now() + 1) { signal.finish() }
        for await _ in ready {}
        try Task.checkCancellation()
        try requireUplink()
    }
    #endif

    func start(onUpdate: (@Sendable () -> Void)? = nil) {
        queue.sync {
            guard monitor == nil else { return }
            resetState()
            startupSettleDeadline = .now() + Self.startupSettleWindow
            let capturedGeneration = generation
            let monitor = NWPathMonitor()
            monitor.pathUpdateHandler = { [weak self] path in
                guard let self, capturedGeneration == self.generation else { return }
                self.handlePathUpdate(path, generation: capturedGeneration)
                #if os(macOS)
                guard self.uplink.isUsable else { return }
                #endif
                onUpdate?()
            }
            self.monitor = monitor
            monitor.start(queue: queue)
            logger.info("started NWPathMonitor generation=\(capturedGeneration)")
        }
    }

    /// Resets the post-start grace window once tunnel routes are installed.
    /// On macOS `startAndWaitForPath()` runs before `CoreBridge.prepare()`,
    /// which can exceed the initial 1.5s window.
    func beginStartupSettleWindow() {
        queue.sync {
            guard monitor != nil else { return }
            startupSettleDeadline = .now() + Self.startupSettleWindow
        }
    }

    func stop() {
        queue.sync {
            monitor?.cancel()
            monitor = nil
            resetState()
        }
        TrafficAnalysisCollector.setNetworkType("unavailable")
    }

    /// Treat every wake as a potential interface change, but throttle the
    /// destructive close-all side so repeated wake callbacks do not look
    /// like a tunnel outage.
    func handleWake() {
        queue.async { [weak self] in
            guard let self, monitor != nil else { return }
            let closeConnections = self.shouldCloseConnectionsForWake()
            self.performPathRefresh(closeConnections: closeConnections, reason: "wake")
        }
        logger.info("wake -> scheduled meow-rs path refresh")
    }

    // MARK: - State machine (queue-isolated)

    private func clearPendingRefresh() {
        pendingWorkItem?.cancel()
        pendingWorkItem = nil
        pendingClosesConnections = false
        pendingReason = nil
    }

    /// Bumps the generation counter and clears pending work + baseline.
    /// Must be called from `queue`.
    private func resetState() {
        generation += 1
        #if os(macOS)
        uplink = TunnelUplink()
        #endif
        timeline = NetworkPathRecorder()
        clearPendingRefresh()
        baseline = .awaiting
        currentSignature = nil
        startupSettleDeadline = nil
    }

    /// Routes each NWPathMonitor callback to either a debounced refresh
    /// or a baseline transition. iOS can emit repeated callbacks for the
    /// same still-satisfied path while the host app backgrounds; those
    /// must not close all tunneled connections. Real transitions still
    /// refresh meow-rs and force active apps to reconnect through the
    /// fresh route.
    private func handlePathUpdate(_ path: NWPath, generation: Int) {
        guard generation == self.generation else { return }
        timeline.observe(path)
        let signature = NetworkPathSignature(path)
        #if os(macOS)
        // New dials must switch immediately, before the debounced DNS reset.
        do {
            try uplink.update(signature.uplink) { name in
                _ = try CoreBridge.updatePath(uplink: name)
            }
        } catch {
            // Do not clear the previous physical binding. During a transient
            // loss, new sockets must never fall back to the tunnel route.
            clearPendingRefresh()
            baseline = .sawUnsatisfied
            currentSignature = signature
            TrafficAnalysisCollector.setNetworkType("unavailable")
            logger.warning("Physical uplink unavailable, waiting for recovery: \(error.localizedDescription)")
            return
        }
        #endif
        let network = signature.networkType
        TrafficAnalysisCollector.setNetworkType(network)
        logger.info(
            "NWPathMonitor update generation=\(generation) baseline=\(baseline.rawValue) \(signature.logDescription(rawInterfaces: path.availableInterfaces))"
        )

        switch baseline {
        case .established:
            guard path.status == .satisfied else {
                baseline = .sawUnsatisfied
                currentSignature = signature
                logger.info("NWPathMonitor baseline -> \(baseline.rawValue)")
                return
            }
            guard let previous = currentSignature else {
                currentSignature = signature
                return
            }
            guard previous != signature else {
                schedulePathRefresh(closeConnections: false, reason: "path update")
                return
            }
            currentSignature = signature
            if isWithinStartupSettleWindow(), previous.hasSamePrimaryTransport(as: signature) {
                schedulePathRefresh(closeConnections: false, reason: "startup path settle")
                return
            }
            schedulePathRefresh(closeConnections: true, reason: "path changed")
        case .awaiting:
            currentSignature = signature
            baseline = path.status == .satisfied ? .established : .sawUnsatisfied
            logger.info("NWPathMonitor baseline -> \(baseline.rawValue)")
        case .sawUnsatisfied:
            guard path.status == .satisfied else { return }
            currentSignature = signature
            baseline = .established
            schedulePathRefresh(closeConnections: true, reason: "path recovered")
        }
    }

    private func schedulePathRefresh(closeConnections: Bool, reason: String) {
        let captured = generation
        pendingClosesConnections = pendingClosesConnections || closeConnections
        if closeConnections || pendingReason == nil {
            pendingReason = reason
        }
        pendingWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, captured == self.generation else { return }
            let closeConnections = self.pendingClosesConnections
            let reason = self.pendingReason ?? reason
            self.clearPendingRefresh()
            self.performPathRefresh(closeConnections: closeConnections, reason: reason)
        }
        pendingWorkItem = work
        queue.asyncAfter(deadline: .now() + Self.pathChangeDebounce, execute: work)
    }

    private func performPathRefresh(closeConnections: Bool, reason: String) {
        #if os(macOS)
        guard uplink.isUsable else { return }
        #endif
        do {
            let closed = try CoreBridge.updatePath(close: closeConnections)
            logger.info("refreshed meow-rs path reason=\(reason), closed \(closed) connections")
        } catch {
            logger.error("Cannot refresh path: \(error.localizedDescription)")
        }
    }

    private func isWithinStartupSettleWindow() -> Bool {
        guard let deadline = startupSettleDeadline else { return false }
        return DispatchTime.now() < deadline
    }

    private func shouldCloseConnectionsForWake() -> Bool {
        let now = Date()
        if let lastWakeConnectionCloseAt,
           now.timeIntervalSince(lastWakeConnectionCloseAt) < Self.wakeConnectionCloseMinimumInterval {
            return false
        }
        lastWakeConnectionCloseAt = now
        return true
    }
}
