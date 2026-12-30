import Foundation

/// One completed latency test. Failure is distinct from an unmeasured node.
public struct ProxyQualitySample: Codable, Sendable {
    public let date: Date
    public let delay: Int?
}

public struct ProxyQualitySummary: Sendable {
    public let median: Double?
    public let p95: Int?
    public let jitter: Double?
    public let availability: Double?
    public let lastFailure: Date?

    /// Samples are in completion order. A failure breaks the chain of
    /// consecutive delays used to measure jitter.
    public init(samples: [ProxyQualitySample]) {
        let delays = samples.compactMap(\.delay).sorted()
        availability = samples.isEmpty ? nil : Double(delays.count) / Double(samples.count)
        lastFailure = samples.last { $0.delay == nil }?.date
        if delays.isEmpty {
            median = nil
            p95 = nil
        } else {
            let lower = delays[(delays.count - 1) / 2]
            let upper = delays[delays.count / 2]
            median = (Double(lower) + Double(upper)) / 2
            p95 = delays[Int(ceil(Double(delays.count) * 0.95)) - 1]
        }
        var variation = 0.0
        var pairs = 0
        for (left, right) in zip(samples, samples.dropFirst()) {
            guard let a = left.delay, let b = right.delay else { continue }
            variation += abs(Double(b) - Double(a))
            pairs += 1
        }
        jitter = pairs == 0 ? nil : variation / Double(pairs)
    }

    /// Keep the same scale for persisted results and the short history that
    /// meow-rs provides before the first local test.
    static func score(delays: [Int]) -> Int {
        let successes = delays.compactMap { $0 > 0 ? Double($0) : nil }
        guard !successes.isEmpty else { return 0 }
        let count = Double(successes.count)
        let mean = successes.reduce(0, +) / count
        let latencyScore = min(100, max(0, 100 * (1 - log10(mean / 50) / 2))).rounded()
        let variance = successes.reduce(0) { $0 + pow($1 - mean, 2) } / count
        let variation = sqrt(variance) / mean
        let stabilityScore = successes.count == 1 ? 50 : min(100, max(0, 100 * (1 - (variation - 0.1) / 0.4))).rounded()
        let successRate = (100 * count / Double(delays.count)).rounded()
        return Int((0.5 * latencyScore + 0.3 * stabilityScore + 0.2 * successRate).rounded())
    }
}
