import Foundation

public struct TrafficSnapshot: Equatable, Sendable {
    public let up: Int64
    public let down: Int64
    public let upTotal: Int64
    public let downTotal: Int64
    public let connections: Int64
    public let counterEpoch: String?

    public static let zero = TrafficSnapshot(up: 0, down: 0, upTotal: 0, downTotal: 0, connections: 0)

    /// Aggregates byte counters within the range the dashboard can display.
    public static func addBytes(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = max(0, lhs).addingReportingOverflow(max(0, rhs))
        return overflow ? .max : sum
    }

    public init(up: Int64, down: Int64, upTotal: Int64, downTotal: Int64, connections: Int64, counterEpoch: String? = nil) {
        self.up = up
        self.down = down
        self.upTotal = upTotal
        self.downTotal = downTotal
        self.connections = connections
        self.counterEpoch = counterEpoch == "" ? nil : counterEpoch
    }
}

/// The extension reports its own memory footprint and available headroom
/// with each status sample. The host process has a separate memory budget.
public struct MemoryStats: Equatable, Sendable {
    /// Bytes the kernel currently bills against the process. This is the
    /// number jetsam compares to the per-process memory limit.
    public let resident: Int
    /// Bytes still available before jetsam terminates the extension.
    /// Sourced from `os_proc_available_memory()`.
    public let available: Int

    public static let zero = MemoryStats(resident: 0, available: 0)

    public init(resident: Int, available: Int) {
        self.resident = resident
        self.available = available
    }

    /// Best-effort estimate of the per-process memory limit on this device.
    /// Apple doesn't expose it publicly so we infer it from
    /// `resident + available`. Returns `0` when `available <= 0` (matching
    /// `MemoryMonitor.Snapshot.estimatedLimit` on macOS where headroom is
    /// unavailable). Caller should treat as "rough budget".
    public var estimatedLimit: Int {
        guard available > 0 else { return 0 }
        return resident + available
    }

    /// 0...1 fraction of the budget consumed.
    public var fraction: Double {
        let total = estimatedLimit
        guard total > 0 else { return 0 }
        return min(1.0, Double(resident) / Double(total))
    }
}
