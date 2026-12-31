import Foundation

public enum TrafficDimension: String, CaseIterable, Sendable {
    case node, group, rule, profile, route, network, domain
}

public struct TrafficAmount: Codable, Sendable, Equatable {
    public var up: Int64 = 0
    public var down: Int64 = 0
    public var total: Int64 { TrafficSnapshot.addBytes(up, down) }

    mutating func add(_ other: TrafficAmount) {
        up = TrafficSnapshot.addBytes(up, other.up)
        down = TrafficSnapshot.addBytes(down, other.down)
    }
}

public struct TrafficBreakdownEntry: Identifiable, Sendable {
    public let id: String
    public let bytes: TrafficAmount
}

/// Immutable snapshot of the extension's 30 local days. The existing host
/// daily log remains independent, including its baseline across launches.
public struct TrafficAnalysis: Sendable, Equatable {
    struct Day: Codable, Sendable, Equatable {
        var day: String
        let generation: String
        var consent: String
        var hours: [TrafficAmount]
        var breakdown: [String: [String: TrafficAmount]]
    }

    struct Policy: Codable {
        var generation = ""
        var consent = ""
    }

    public static let empty = TrafficAnalysis(days: [], domainsEnabled: false)
    let days: [Day]
    public let domainsEnabled: Bool
    public var isEmpty: Bool { days.isEmpty }

    static func load(directory: URL, now: Date = .now, calendar: Calendar = .current) throws -> Self {
        let decoder = JSONDecoder()
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return .empty }
        let policyURL = directory.appendingPathComponent("policy.json")
        let policy = manager.fileExists(atPath: policyURL.path)
            ? try decoder.decode(Policy.self, from: Data(contentsOf: policyURL)) : Policy()
        let gregorian = DailyUsage.gregorianCalendar(in: calendar.timeZone)
        var days: [Day] = []
        for offset in (0..<DailyUsage.maxRetainedDays).reversed() {
            guard let date = gregorian.date(byAdding: .day, value: -offset, to: now) else { continue }
            let key = DailyUsage.dayKey(for: date, calendar: gregorian)
            let url = directory.appendingPathComponent(key + ".json")
            // A single corrupt or concurrently removed day must not make
            // the other days unreadable or prevent the user from clearing.
            guard var day = try? Day.loadValidated(
                from: url, expectedKey: key, generation: policy.generation, decoder: decoder
            ) else { continue }
            if policy.consent.isEmpty || day.consent != policy.consent {
                day.breakdown.removeValue(forKey: TrafficDimension.domain.rawValue)
            }
            days.append(day)
        }
        return Self(days: days, domainsEnabled: !policy.consent.isEmpty)
    }

    public func filtered(to keys: ClosedRange<String>) -> Self {
        Self(days: days.filter { keys.contains($0.day) }, domainsEnabled: domainsEnabled)
    }

    /// Equal local hours across the selected dates share an hour-of-day bin.
    public var hours: [TrafficAmount] {
        var result = Array(repeating: TrafficAmount(), count: 24)
        for day in days {
            for (hour, amount) in day.hours.prefix(24).enumerated() { result[hour].add(amount) }
        }
        return result
    }

    public func entries(for dimension: TrafficDimension) -> [TrafficBreakdownEntry] {
        if dimension == .domain && !domainsEnabled { return [] }
        var result: [String: TrafficAmount] = [:]
        for day in days {
            guard let rows = day.breakdown[dimension.rawValue] else { continue }
            for (key, amount) in rows {
                result[key, default: TrafficAmount()].add(amount)
            }
        }
        return result.map { TrafficBreakdownEntry(id: $0.key, bytes: $0.value) }
            .sorted { lhs, rhs in
                lhs.bytes.total == rhs.bytes.total ? lhs.id < rhs.id : lhs.bytes.total > rhs.bytes.total
            }
    }

    /// Each dimension describes the same bytes from a different perspective.
    /// Stable machine-readable headings and explicit units keep spreadsheets
    /// unambiguous across locales. Domains require a second export opt-in.
    public func csv(
        daily: [DailyUsageEntry],
        profileNames: [String: String] = [:],
        includeDomains: Bool = false
    ) -> Data {
        var csv = "day,dimension,key,upload_bytes,download_bytes\r\n"
        func append(_ day: String, _ dimension: String, _ key: String, _ bytes: TrafficAmount) {
            csv += "\(Self.quoted(day)),\(dimension),\(Self.quoted(key)),\(bytes.up),\(bytes.down)\r\n"
        }
        for entry in daily.sorted(by: { $0.day < $1.day }) {
            append(entry.day, "daily", "", TrafficAmount(up: entry.up, down: entry.down))
        }
        for day in days {
            for (hour, amount) in day.hours.enumerated() where amount.total > 0 {
                append(day.day, "hour", String(format: "%02d:00", hour), amount)
            }
            for dimension in TrafficDimension.allCases {
                if dimension == .domain && !(includeDomains && domainsEnabled) { continue }
                guard let rows = day.breakdown[dimension.rawValue] else { continue }
                for (key, amount) in rows.sorted(by: { $0.key < $1.key }) {
                    let label = dimension == .profile ? profileNames[key] ?? key : key
                    append(day.day, dimension.rawValue, label.isEmpty ? "other" : label, amount)
                }
            }
        }
        return Data(csv.utf8)
    }

    /// Spreadsheet programs may interpret a quoted node or profile name
    /// as a formula even when a CSV parser correctly unescapes the quotes.
    private static func quoted(_ value: String) -> String {
        let first = value.trimmed.first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

extension TrafficAnalysis.Day {
    private static let maximumFileBytes = 1 << 20

    static func loadValidated(
        from url: URL,
        expectedKey: String,
        generation: String,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> Self? {
        let size: Int?
        do {
            size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        } catch where error.isFileNotFound {
            return nil
        }
        guard let size, size <= maximumFileBytes else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch where error.isFileNotFound {
            return nil
        }
        guard let day = try? decoder.decode(Self.self, from: data),
              day.day == expectedKey,
              day.generation == generation,
              day.hours.count == 24
        else { return nil }
        return day
    }
}
