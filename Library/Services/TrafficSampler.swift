import Foundation

/// Whole-tunnel counters cover short connections too. Only the remaining
/// dimensions depend on the bounded five-second connection sample.
struct TrafficSampler {
    private static let baselineLimit = 1024
    private static let sampleLimit = 512
    private var sampleStart = 0
    private var epoch: String?
    private var total = TrafficAmount()
    private var previous: [String: TrafficAmount] = [:]
    private var disappeared: Set<String> = []
    private var complete = false

    mutating func record(_ status: CoreStatus, rows: [CoreStatus.Row], network: String, hour: Int,
                         countDomains: Bool, day: inout TrafficAnalysis.Day) -> Bool {
        let current = TrafficAmount(up: status.upTotal, down: status.downTotal)
        let continuing = status.epoch == epoch
        let delta = continuing ? current.since(total) : TrafficAmount()
        epoch = status.epoch
        total = current
        var next: [String: TrafficAmount] = [:]
        var changes: [(CoreStatus.Row, TrafficAmount)] = []
        var sampled = TrafficAmount()
        // Keep counters for the entire bounded core window. Only rows
        // with new bytes consume the 512 attribution slots. Resume after
        // the last slot when a stable table has more active rows than fit.
        let count = min(rows.count, Self.baselineLimit)
        if !continuing || count <= Self.sampleLimit { sampleStart = 0 }
        let start = sampleStart
        for offset in 0..<count {
            let index = (start + offset) % count
            let row = rows[index]
            guard !row.id.isEmpty, next[row.id] == nil, row.up >= 0, row.down >= 0 else { continue }
            let bytes = TrafficAmount(up: row.up, down: row.down)
            next[row.id] = bytes
            guard delta.total > 0, changes.count < Self.sampleLimit else { continue }
            // When the previous pass was truncated, an unseen row might
            // have existed for hours. Never charge its lifetime counters.
            guard let old = previous[row.id] ?? (complete && !disappeared.contains(row.id) ? .init() : nil)
            else { continue }
            let change = bytes.since(old)
            guard change.total > 0 else { continue }
            sampled.add(change)
            changes.append((row, change))
            if changes.count == Self.sampleLimit { sampleStart = (index + 1) % count }
        }
        disappeared = continuing ? Set(previous.keys).subtracting(next.keys) : []
        previous = next
        complete = rows.count <= Self.baselineLimit && status.connections <= next.count
        guard delta.total > 0 else { return false }
        day.hours[hour].add(delta)
        let profile = status.profileID.flatMap(UUID.init(uuidString:))?.uuidString ?? ""
        day.add(.profile, profile, delta)
        day.add(.network, network, delta)

        // Totals and live rows are read at slightly different instants.
        // Share the available bytes proportionally instead of letting the first
        // row consume the budget. Carry rounding into the remaining rows.
        var remaining = delta
        for (row, change) in changes {
            let bytes = TrafficAmount(
                up: Self.share(change.up, of: sampled.up, budget: remaining.up),
                down: Self.share(change.down, of: sampled.down, budget: remaining.down)
            )
            remaining.up -= bytes.up
            remaining.down -= bytes.down
            sampled.up -= min(sampled.up, change.up)
            sampled.down -= min(sampled.down, change.down)
            guard bytes.total > 0 else { continue }
            if let leaf = row.chains.first, !leaf.isEmpty {
                day.add(.node, leaf, bytes)
                let fallback = switch leaf {
                case "DIRECT": "direct"
                case "REJECT", "REJECT-DROP": "reject"
                default: "proxy"
                }
                day.add(.route, row.route ?? fallback, bytes)
                if row.chains.count > 1, let group = row.chains.last { day.add(.group, group, bytes) }
            }
            // The core supplies the rule type and optional named rule set.
            // Raw match payloads stay out of the archive.
            if !row.rule.isEmpty { day.add(.rule, row.rule, bytes) }
            if countDomains, let domain = Self.domain(row.host) { day.add(.domain, domain, bytes) }
        }
        return true
    }

    private static func share(_ value: Int64, of sum: Int64, budget: Int64) -> Int64 {
        guard value > 0, budget > 0 else { return 0 }
        guard value < sum else { return min(value, budget) }
        guard sum > budget else { return value }
        return sum.dividingFullWidth(value.multipliedFullWidth(by: budget)).quotient
    }

    static func domain(_ raw: String) -> String? {
        guard raw.utf8.count <= 254, raw == raw.trimmed, let host = DNSLookup.name(raw),
              !DNSLookup.isAddress(host) else { return nil }
        return host
    }
}

private extension TrafficAmount {
    func since(_ previous: TrafficAmount) -> TrafficAmount {
        TrafficAmount(up: up >= previous.up ? up - previous.up : up,
                      down: down >= previous.down ? down - previous.down : down)
    }
}
