import Foundation

/// Extension-only sampler. The host changes policy through the archive and
/// reads published days without opening a second connection ledger.
public enum TrafficAnalysisCollector {
    static var directory: URL {
        FilePath.sharedDirectory.appendingPathComponent("TrafficAnalysis", isDirectory: true)
    }

    private static let worker = Worker()

    public static func start() { worker.start() }
    public static func stop() { worker.stop() }
    public static func setNetworkType(_ type: String) { worker.setNetworkType(type) }

    static func configure(domains: Bool, reset: Bool) throws {
        try FileManager.default.createPrivateDirectory(at: directory)
        try TrafficArchive.configure(directory: directory, domains: domains, reset: reset)
    }

    /// All mutable state is confined to the serial timer queue. Stop joins
    /// the final sample before the extension releases its core session.
    private final class Worker: @unchecked Sendable {
        private let queue = DispatchQueue(label: "io.proxycat.telemetry", qos: .utility)
        private let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "TrafficAnalysis")
        private var timer: DispatchSourceTimer?
        private var network = "other"
        private var archive: TrafficArchive?
        private var cursor: UInt64 = 0
        private var nextRecord = ContinuousClock.now

        func start() {
            queue.async { [self] in
                guard timer == nil else { return }
                cursor = 0
                nextRecord = .now
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.schedule(deadline: .now() + 1, repeating: 1)
                source.setEventHandler { [weak self] in self?.sample(final: false) }
                timer = source
                source.resume()
                sample(final: false)
            }
        }

        func stop() {
            queue.sync {
                guard let timer else { return }
                timer.cancel()
                self.timer = nil
                sample(final: true)
                archive = nil
                network = "other"
            }
        }

        func setNetworkType(_ type: String) {
            queue.async { [self] in
                network = ["wifi", "cellular", "wired"].contains(type) ? type : "other"
            }
        }

        private func sample(final: Bool) {
            do {
                _ = try CoreBridge.json("memory", [
                    "resident": MemoryMonitor.residentBytes(), "available": MemoryMonitor.availableBytes(),
                ])
                let status: CoreStatus = try CoreBridge.call("sample", ["since": cursor])
                ProxyCatLogPersistence.shared.append(status.logs, since: cursor)
                cursor = status.cursor
                guard final || ContinuousClock.now >= nextRecord else { return }
                if archive == nil {
                    try FileManager.default.createPrivateDirectory(at: directory)
                    archive = TrafficArchive(directory: directory)
                }
                try archive?.record(status, network: network, now: .now, force: final)
                nextRecord += .seconds(5)
                if nextRecord <= .now { nextRecord = .now + .seconds(5) }
            } catch {
                if final { try? archive?.finish() }
                logger.warning("Cannot record local telemetry: \(error.localizedDescription)")
            }
        }
    }
}
