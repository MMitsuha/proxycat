import Foundation

/// Subscription-wide values, in bytes. Device traffic is deliberately never
/// used to fill gaps in a provider's counters.
public struct SubscriptionValues: Codable, Hashable, Sendable {
    public var usedBytes: Int64?
    public var quotaBytes: Int64?
    public var expiresAt: Date?
    public var resetsAt: Date?

    public init(usedBytes: Int64? = nil, quotaBytes: Int64? = nil, expiresAt: Date? = nil, resetsAt: Date? = nil) {
        self.usedBytes = usedBytes
        self.quotaBytes = quotaBytes
        self.expiresAt = expiresAt
        self.resetsAt = resetsAt
    }

    public var remainingBytes: Int64? {
        guard let usedBytes, usedBytes >= 0, let quotaBytes, quotaBytes > 0 else { return nil }
        return max(0, quotaBytes - usedBytes)
    }

    public var fractionUsed: Double? {
        guard let usedBytes, usedBytes >= 0, let quotaBytes, quotaBytes > 0 else { return nil }
        return min(1, Double(usedBytes) / Double(quotaBytes))
    }

    /// Parse ungrouped decimal GB exactly, including localized keypad input.
    /// Reject partial conversions such as "10GB", exponents and byte overflow.
    public static func bytes(fromGigabytes input: String, locale: Locale = .current) -> Int64? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let decimal = locale.decimalSeparator ?? "."
        var digits = ""
        var fractionLength: Int?
        for character in text {
            if character == "." || String(character) == decimal {
                guard fractionLength == nil else { return nil }
                fractionLength = 0
            } else if character.isNumber, let digit = character.wholeNumberValue, digit < 10 {
                digits.append(String(digit))
                if let length = fractionLength { fractionLength = length + 1 }
            } else { return nil }
        }
        let length = fractionLength ?? 0
        guard !digits.isEmpty, length <= 9 else { return nil }
        return Int64(digits + String(repeating: "0", count: 9 - length))
    }
}

public struct SubscriptionUsage: Codable, Hashable, Sendable {
    public private(set) var checkedAt: Date
    public private(set) var reportedAt: Date?
    public private(set) var uploadBytes: Int64?
    public private(set) var downloadBytes: Int64?
    public private(set) var quotaBytes: Int64?
    public private(set) var expiresAt: Date?
    public private(set) var resetsAt: Date?

    public var isStale: Bool { reportedAt != nil && checkedAt != reportedAt }

    public var usedBytes: Int64? {
        // A missing direction is unknown, not zero.
        guard let uploadBytes, let downloadBytes, uploadBytes >= 0, downloadBytes >= 0 else { return nil }
        let (sum, overflow) = uploadBytes.addingReportingOverflow(downloadBytes)
        return overflow ? nil : sum
    }

    private struct Sample: Codable, Hashable, Sendable {
        let date: Date
        let used: Int64
    }

    private var baseline: Sample?

    init(header: String?, at date: Date = .now) {
        checkedAt = date
        guard let header else { return }
        // URLSession may join multiple header lines with commas. Accept only
        // whole decimal counters, and let later valid fields win individually.
        for field in header.split(whereSeparator: { $0 == ";" || $0 == "," }) {
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let raw = pair[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard raw.utf8.allSatisfy({ (48...57).contains($0) }), let value = Int64(raw) else { continue }
            switch key {
            case "upload": uploadBytes = value
            case "download": downloadBytes = value
            case "total": quotaBytes = value > 0 ? value : nil
            case "expire", "reset", "reset_at":
                // The usual zero sentinel clears a date. Ignore implausible
                // timestamps (in particular a day of the month or a duration).
                let seconds = value >= 1_000_000_000_000 ? value / 1_000 : value
                guard value == 0 || (946_684_800...253_402_300_799).contains(seconds) else { continue }
                let timestamp = value == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(seconds))
                if key == "expire" { expiresAt = timestamp } else { resetsAt = timestamp }
            default: continue
            }
            reportedAt = date
        }
    }

    /// Failed downloads never enter this path. A successful YAML download
    /// without usable metadata retains the last report and its original date.
    func following(_ previous: Self?) -> Self {
        guard var previous else { return self }
        guard let reportedAt else {
            previous.checkedAt = checkedAt
            return previous
        }
        guard let usedBytes, let earlier = previous.usedBytes, let date = previous.reportedAt,
              date < reportedAt, earlier <= usedBytes, previous.quotaBytes == quotaBytes,
              previous.resetsAt == resetsAt, resetsAt.map({ $0 > reportedAt }) ?? true
        else { return self }
        var next = self
        next.baseline = previous.baseline ?? Sample(date: date, used: earlier)
        return next
    }

    /// Project from provider reports at least an hour apart in the same
    /// billing period. A reset or a counter decrease starts a new sample.
    public func estimatedDepletion(remainingBytes: Int64?) -> Date? {
        guard !isStale, let baseline, let reportedAt, let usedBytes, usedBytes > baseline.used,
              let remainingBytes, remainingBytes > 0 else { return nil }
        let elapsed = reportedAt.timeIntervalSince(baseline.date)
        guard elapsed >= 3_600 else { return nil }
        let seconds = elapsed * Double(remainingBytes) / (Double(usedBytes) - Double(baseline.used))
        guard seconds.isFinite, seconds < Date.distantFuture.timeIntervalSince(reportedAt) else { return nil }
        return reportedAt.addingTimeInterval(seconds)
    }
}

/// Sum remaining data per subscription. Overage on one plan cannot consume
/// another plan's allowance. Missing and expired plans stay visible in the list.
public struct SubscriptionSummary: Sendable {
    public private(set) var count = 0
    public private(set) var usedBytes: Int64? = 0
    public private(set) var quotaBytes: Int64? = 0
    public private(set) var remainingBytes: Int64? = 0

    public init(profiles: [Profile], now: Date = .now) {
        for profile in profiles where profile.remoteURL != nil {
            let values = profile.subscription
            guard let used = values.usedBytes, let quota = values.quotaBytes, let remaining = values.remainingBytes,
                  values.expiresAt.map({ $0 > now }) ?? true else { continue }
            count += 1
            usedBytes = Self.add(usedBytes, used)
            quotaBytes = Self.add(quotaBytes, quota)
            remainingBytes = Self.add(remainingBytes, remaining)
        }
    }

    private static func add(_ total: Int64?, _ value: Int64) -> Int64? {
        guard let total else { return nil }
        let (sum, overflow) = total.addingReportingOverflow(value)
        return overflow ? nil : sum
    }
}
