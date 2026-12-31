import Darwin
import Foundation
import os

/// Only the extension accumulates bytes. The host can change consent or
/// reset the archive at any time, including while a day is still dirty.
struct TrafficArchive {
    let directory: URL
    private var day = TrafficAnalysis.Day(day: "", generation: "", consent: "", hours: [], breakdown: [:])
    private var sampler = TrafficSampler()
    private var dirty = false
    private var lastFlush: Date?

    init(directory: URL) {
        self.directory = directory
    }

    mutating func record(_ status: CoreStatus, network: String, now: Date, force: Bool,
                         timeZone: TimeZone = .current) throws {
        guard status.upTotal >= 0, status.downTotal >= 0, let rows = status.rows else { return }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let key = DailyUsage.dayKey(for: now, calendar: calendar)
        try Self.locked(directory, retry: force) {
            let policy = try Self.policy(in: directory)
            if day.generation != policy.generation {
                day = .init(day: "", generation: policy.generation, consent: "", hours: [], breakdown: [:])
                sampler = TrafficSampler()
                dirty = false
            }
            // Skip an interval spanning a consent change, even at midnight.
            let countDomains = !policy.consent.isEmpty && day.consent == policy.consent
            if day.day != key {
                try flush(policy)
                let cutoff = calendar.date(byAdding: .day, value: 1 - DailyUsage.maxRetainedDays, to: now)
                let oldest = cutoff.map { DailyUsage.dayKey(for: $0, calendar: calendar) } ?? ""
                try Self.visitDays(directory) { file, date in
                    // Moving west can make an already recorded day look
                    // like tomorrow. The reader will show it again in time.
                    if date < oldest {
                        try FileManager.default.removeItem(at: file)
                    }
                }
                day = try Self.readDay(directory.appendingPathComponent(key + ".json"), key: key, policy: policy)
                    ?? .init(day: key, generation: policy.generation, consent: policy.consent,
                             hours: Array(repeating: TrafficAmount(), count: 24), breakdown: [:])
                lastFlush = nil
            }
            day.apply(policy)
            let changed = sampler.record(status, rows: rows, network: network, hour: calendar.component(.hour, from: now),
                                         countDomains: countDomains, day: &day)
            dirty = dirty || changed
            if dirty && (force || lastFlush.map { abs(now.timeIntervalSince($0)) >= 30 } ?? true) {
                try flush(policy)
                lastFlush = now
            }
        }
    }

    /// Also flush a pending interval if the final kernel sample fails.
    mutating func finish() throws {
        try Self.locked(directory, retry: true) {
            try flush(Self.policy(in: directory))
        }
    }

    private mutating func flush(_ policy: TrafficAnalysis.Policy) throws {
        guard dirty, day.generation == policy.generation else { return }
        day.apply(policy)
        try Self.write(day, to: directory.appendingPathComponent(day.day + ".json"))
        dirty = false
    }

    static func configure(directory: URL, domains: Bool, reset: Bool) throws {
        try locked(directory, retry: true) {
            var policy: TrafficAnalysis.Policy
            do { policy = try self.policy(in: directory) }
            catch {
                guard reset else { throw error }
                policy = .init()
            }
            if reset { policy.generation = UUID().uuidString }
            if !domains { policy.consent = "" }
            else if policy.consent.isEmpty { policy.consent = UUID().uuidString }
            try write(policy, to: directory.appendingPathComponent("policy.json"))
            guard reset || !domains else { return }
            try visitDays(directory) { file, key in
                if !reset, var day = try readDay(file, key: key, policy: policy) {
                    day.apply(policy)
                    try write(day, to: file)
                } else {
                    // A corrupt file cannot be reliably redacted.
                    try FileManager.default.removeItem(at: file)
                }
            }
        }
    }

    private static func policy(in directory: URL) throws -> TrafficAnalysis.Policy {
        let url = directory.appendingPathComponent("policy.json")
        do { return try JSONDecoder().decode(TrafficAnalysis.Policy.self, from: Data(contentsOf: url)) }
        catch where error.isFileNotFound { return .init() }
    }

    private static func readDay(_ url: URL, key: String, policy: TrafficAnalysis.Policy) throws -> TrafficAnalysis.Day? {
        do {
            guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1 << 20 else { return nil }
            let data = try Data(contentsOf: url)
            guard let day = try? JSONDecoder().decode(TrafficAnalysis.Day.self, from: data),
                  day.day == key, day.hours.count == 24, day.generation == policy.generation else { return nil }
            return day
        } catch where error.isFileNotFound { return nil }
    }

    private static func visitDays(_ directory: URL, visit: (URL, String) throws -> Void) throws {
        var failure: Error?
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) {
            guard file.lastPathComponent.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}\.json/) != nil,
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            do { try visit(file, file.deletingPathExtension().lastPathComponent) }
            catch { failure = error }
        }
        if let failure { throw failure }
    }

    private static func write(_ value: some Encodable, to url: URL) throws {
        try JSONFileStore.save(value, to: url.path)
    }

    static func openLockFile(in directory: URL) throws -> Int32 {
        let fd = Darwin.open(
            directory.appendingPathComponent(".lock").path,
            O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC,
            0o600
        )
        guard fd >= 0 else { throw POSIXError.currentErrno }
        return fd
    }

    /// Policy and day files live in two processes. Never wait indefinitely
    /// for a suspended peer. A missed tick is covered by cumulative counters.
    /// On iOS, guard the critical section with an expiring activity so
    /// RunningBoard does not suspend the process while `flock` is held
    /// (`0xdead10cc`), aborting promptly if the activity expires.
    static func locked(
        _ directory: URL,
        retry: Bool,
        isExpired: () -> Bool = { false },
        operation: () throws -> Void
    ) throws {
        #if os(iOS)
        let gate = ExpiringActivityGate()
        try gate.run(using: { handler in
            ProcessInfo.processInfo.performExpiringActivity(
                withReason: "ProxyCat Traffic Archive",
                using: handler
            )
        }) {
            try acquireAndRun(
                in: directory,
                retry: retry,
                isExpired: { gate.isExpired || isExpired() },
                operation: operation
            )
        }
        #else
        try acquireAndRun(in: directory, retry: retry, isExpired: isExpired, operation: operation)
        #endif
    }

    private static func acquireAndRun(
        in directory: URL,
        retry: Bool,
        isExpired: () -> Bool,
        operation: () throws -> Void
    ) throws {
        guard !isExpired() else { throw CancellationError() }
        let fd = try openLockFile(in: directory)
        defer { Darwin.close(fd) }
        let deadline = ContinuousClock.now + .milliseconds(250)
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let err = errno
            if isExpired() { throw CancellationError() }
            guard retry, err == EWOULDBLOCK, ContinuousClock.now < deadline else {
                throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
            }
            usleep(5_000)
            if isExpired() { throw CancellationError() }
        }
        defer { flock(fd, LOCK_UN) }
        guard !isExpired() else { throw CancellationError() }
        try operation()
    }
}

/// Bridges `ProcessInfo.performExpiringActivity` around synchronous critical
/// sections so the expiring background assertion stays held until the lock fd
/// has been closed, and expiration aborts lock acquisition immediately.
final class ExpiringActivityGate: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let began = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)

    private struct State {
        var started = false
        var expired = false
        var waitingForCompletion = false
    }

    var isExpired: Bool {
        state.withLock(\.expired)
    }

    func run(
        using startActivity: (@escaping @Sendable (Bool) -> Void) -> Void,
        body: () throws -> Void
    ) throws {
        startActivity { expired in
            if expired {
                let shouldSignalBegin = self.state.withLock { state -> Bool in
                    state.expired = true
                    guard !state.started else { return false }
                    state.started = true
                    return true
                }
                if shouldSignalBegin {
                    self.began.signal()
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
            if mustSignalFinished {
                finished.signal()
            }
        }
        guard !isExpired else {
            throw CancellationError()
        }
        try body()
    }
}

extension TrafficAnalysis.Day {
    mutating func apply(_ policy: TrafficAnalysis.Policy) {
        if policy.consent.isEmpty || consent != policy.consent { breakdown.removeValue(forKey: "domain") }
        consent = policy.consent
    }

    mutating func add(_ dimension: TrafficDimension, _ name: String, _ bytes: TrafficAmount) {
        let key = dimension.rawValue
        let limit = breakdown[key]?[""] == nil ? 128 : 129
        let full = (breakdown[key]?.count ?? 0) >= limit && breakdown[key]?[name] == nil
        let label = full || name.utf8.count > 256 ? "" : name
        breakdown[key, default: [:]][label, default: TrafficAmount()].add(bytes)
    }
}
