import Foundation
import os

/// Bridges `ProcessInfo.performExpiringActivity` around synchronous critical
/// sections so the expiring background assertion stays held until the body
/// completes, and expiration triggers cancellation immediately.
final class ExpiringActivityGate: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let began = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    private struct State {
        var started = false
        var expired = false
        var waitingForCompletion = false
        var completed = false
    }

    var isExpired: Bool {
        state.withLock(\.expired)
    }

    @discardableResult
    func run<T>(
        using startActivity: (@escaping @Sendable (Bool) -> Void) -> Void,
        onExpire: @escaping @Sendable () -> Void = {},
        body: () throws -> T
    ) throws -> T {
        startActivity { expired in
            if expired {
                let action: (signalBegin: Bool, notifyExpire: Bool) = self.state.withLock { state in
                    state.expired = true
                    if !state.started {
                        state.started = true
                        return (true, false)
                    }
                    return (false, !state.completed)
                }
                if action.signalBegin {
                    self.began.signal()
                } else if action.notifyExpire {
                    onExpire()
                }
                return
            }

            let shouldRun = self.state.withLock { state -> Bool in
                guard !state.started else { return false }
                state.started = true
                state.waitingForCompletion = true
                return true
            }
            guard shouldRun else { return }
            self.began.signal()
            self.finished.wait()
        }

        began.wait()
        let mustSignalFinished = state.withLock(\.waitingForCompletion)
        defer {
            state.withLock { $0.completed = true }
            if mustSignalFinished {
                finished.signal()
            }
        }
        guard !isExpired else {
            throw CancellationError()
        }
        return try body()
    }

    #if os(iOS)
    @discardableResult
    static func perform<T>(
        reason: String,
        onExpire: @escaping @Sendable () -> Void = {},
        body: (ExpiringActivityGate) throws -> T
    ) throws -> T {
        let gate = ExpiringActivityGate()
        return try gate.run(
            using: { handler in
                ProcessInfo.processInfo.performExpiringActivity(withReason: reason, using: handler)
            },
            onExpire: onExpire
        ) {
            try body(gate)
        }
    }
    #endif
}
