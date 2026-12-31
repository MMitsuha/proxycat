import Foundation

/// Owns the provider's activity pipe. A temporarily unavailable App Group can
/// recover while the tunnel is running, including after a locked-device start.
public actor TunnelActivityPublisher {
    private let acquire: @Sendable () throws -> FileHandle
    private var handle: FileHandle?
    private var retry: Task<Void, Never>?
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "TunnelActivity")

    public init() {
        acquire = {
            guard let url = TunnelActivity.fileURL else { throw CocoaError(.fileNoSuchFile) }
            return try TunnelActivity.markRunning(at: url)
        }
    }

    init(acquire: @escaping @Sendable () throws -> FileHandle) {
        self.acquire = acquire
    }

    public func start(onPublished: @escaping @Sendable () -> Void) {
        stop()
        do {
            handle = try acquire()
            onPublished()
        } catch {
            Self.logger.warning("Could not publish tunnel activity, retrying: \(error.localizedDescription)")
            retry = Task { [weak self] in
                var backoff = ExponentialBackoff(initialMs: 1_000, maxMs: 60_000)
                while !Task.isCancelled {
                    await backoff.sleep()
                    guard !Task.isCancelled, let self else { return }
                    if await self.retryPublication(onPublished) { return }
                }
            }
        }
    }

    private func retryPublication(_ onPublished: @Sendable () -> Void) -> Bool {
        guard !Task.isCancelled else { return true }
        guard let handle = try? acquire() else { return false }
        self.handle = handle
        onPublished()
        return true
    }

    public func stop() {
        retry?.cancel()
        retry = nil
        handle = nil
    }

    deinit { retry?.cancel() }
}
