import Foundation

/// The actor serializes ownership. A generation also has a synchronous gate
/// because NetworkExtension delivers packet callbacks outside the actor.
public actor TunnelLifecycle {
    private enum LifecycleError: Error { case alreadyActive }

    public final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var active = true

        fileprivate init() {}

        fileprivate func revoke() {
            lock.withLock { active = false }
        }

        /// Enqueuing a read and revoking the session must be mutually exclusive.
        /// The operation must be synchronous and must not reenter this gate.
        @discardableResult
        public func ifActive(_ operation: () -> Void) -> Bool {
            lock.withLock {
                guard active else { return false }
                operation()
                return true
            }
        }

        fileprivate func check() throws {
            try Task.checkCancellation()
            guard lock.withLock({ active }) else { throw CancellationError() }
        }

        /// Detached preparation and OS callbacks can finish after cancellation.
        /// Check both sides of each suspension before advancing the startup.
        public func step<Value: Sendable>(
            _ operation: () async throws -> Value
        ) async throws -> Value {
            try check()
            let value = try await operation()
            try check()
            return value
        }
    }

    private struct Run {
        let session: Session
        let startup: Task<Void, Error>
        let cleanup: @Sendable () async -> Void
    }

    private var run: Run?
    private var shutdown: Task<Void, Never>?

    public init() {}

    public func start(
        setup: @escaping @Sendable (Session) async throws -> Void,
        cleanup: @escaping @Sendable () async -> Void
    ) async throws {
        guard run == nil else { throw LifecycleError.alreadyActive }
        let session = Session()
        let startup = Task { try await session.step { try await setup(session) } }
        run = Run(session: session, startup: startup, cleanup: cleanup)
        do {
            try await withTaskCancellationHandler {
                try await startup.value
                try session.check()
            } onCancel: {
                session.revoke()
                startup.cancel()
            }
        } catch {
            if run?.session === session { await stop() }
            throw error
        }
    }

    public func stop() async {
        guard let current = run else { return }
        let task: Task<Void, Never>
        if let shutdown {
            task = shutdown
        } else {
            current.session.revoke()
            current.startup.cancel()
            task = Task {
                // Join even non-cancellable work before releasing what it built.
                _ = await current.startup.result
                await current.cleanup()
            }
            shutdown = task
        }
        await task.value
        // Another stop waiter might already have admitted a new generation.
        if run?.session === current.session {
            run = nil
            shutdown = nil
        }
    }
}

/// A lost path blocks startup. A running tunnel retains its last binding
/// until the replacement has been successfully installed by the core.
public struct TunnelUplink: Sendable {
    public private(set) var lastBound: String?
    public private(set) var isUsable = false

    public init() {}

    public mutating func update(_ name: String, bind: (String) throws -> Void) throws {
        isUsable = false
        guard !name.isEmpty, !name.hasPrefix("utun"), !name.hasPrefix("lo") else {
            throw URLError(.notConnectedToInternet)
        }
        try bind(name)
        lastBound = name
        isUsable = true
    }

    public func requireUsable() throws {
        guard isUsable else { throw URLError(.notConnectedToInternet) }
    }
}
