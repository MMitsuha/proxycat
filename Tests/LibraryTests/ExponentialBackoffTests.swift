import Foundation
import Testing
@testable import Library

@Suite struct ExponentialBackoffTests {
    @Test func startsAtInitial() {
        let b = ExponentialBackoff(initialMs: 200, maxMs: 5_000)
        #expect(b.currentDelayMs == 200)
    }

    @Test func doublesAndCaps() async {
        var b = ExponentialBackoff(initialMs: 1, maxMs: 4)
        await b.sleep()
        #expect(b.currentDelayMs == 2)
        await b.sleep()
        #expect(b.currentDelayMs == 4)
        // Capped — no further growth.
        await b.sleep()
        #expect(b.currentDelayMs == 4)
    }

    @Test func resetReturnsToInitial() async {
        var b = ExponentialBackoff(initialMs: 1, maxMs: 4)
        await b.sleep()
        await b.sleep()
        #expect(b.currentDelayMs == 4)
        b.reset()
        #expect(b.currentDelayMs == 1)
    }

    /// Cancellation must not throw out of `sleep()` — calling loops use
    /// `Task.isCancelled` for the exit signal.
    @Test func sleepSwallowsCancellation() async {
        let task = Task {
            var b = ExponentialBackoff(initialMs: 100_000, maxMs: 100_000)
            await b.sleep()
        }
        task.cancel()
        await task.value  // would throw if sleep() didn't swallow CancellationError
    }

    @Test func retryLoopRunsBodyUntilCancelled() async {
        let attempts = Box<Int>(value: 0)
        let task = Task {
            await RetryLoop.run(
                backoff: ExponentialBackoff(initialMs: 1, maxMs: 4)
            ) {
                _ = await attempts.increment()
                return false
            }
        }
        // Under load the first attempt may be scheduled after the old
        // wall-clock cutoff. Wait for the behavior we intend to assert.
        let deadline = ContinuousClock.now + .seconds(2)
        while await attempts.value < 2, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        task.cancel()
        await task.value
        let total = await attempts.value
        #expect(total > 1, "RetryLoop must run body more than once before cancellation")
    }

    @Test func retryLoopExitsImmediatelyWhenCancelled() async {
        // Body runs at most once (or zero times if the cancellation
        // beats the first iteration); the loop must not deadlock.
        let task = Task {
            await RetryLoop.run(
                backoff: ExponentialBackoff(initialMs: 1, maxMs: 1)
            ) {
                return true   // success: backoff reset; loop exits next iter
            }
        }
        task.cancel()
        // Should not hang — the cancellation is observed at the top of
        // the next loop pass after the body returns true.
        await task.value
    }
}

/// Tiny actor box for sharing mutable state across an async closure
/// without forming a Sendable headache.
private actor Box<T: Sendable> {
    private(set) var value: T
    init(value: T) { self.value = value }
    func set(_ v: T) { value = v }
}

extension Box where T == Int {
    func increment() -> Int {
        value += 1
        return value
    }
}
