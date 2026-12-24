import Foundation
import Library
import SwiftUI

/// Window selector for the Statistics screen.
enum StatisticsRange: Int, CaseIterable, Identifiable {
    case week = 7
    case twoWeeks = 14
    case month = 30
    case custom = 0

    var id: Int { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .week: return "7 days"
        case .twoWeeks: return "14 days"
        case .month: return "30 days"
        case .custom: return "Custom"
        }
    }

}

/// The same inclusive window drives daily totals, hourly buckets, rankings,
/// and the CSV. Count local dates, including daylight-saving transitions.
struct StatisticsWindow {
    let dayCount: Int
    let endingAt: Date
    let keys: ClosedRange<String>

    init(range: StatisticsRange, start: Date, end: Date, today: Date = .now, calendar: Calendar = .current) {
        let last = calendar.startOfDay(for: range == .custom ? end : today)
        let first = range == .custom ? min(last, calendar.startOfDay(for: start))
            : calendar.date(byAdding: .day, value: 1 - range.rawValue, to: last) ?? last
        dayCount = (calendar.dateComponents([.day], from: first, to: last).day ?? 0) + 1
        endingAt = last
        keys = DailyUsage.dayKey(for: first, calendar: calendar)...DailyUsage.dayKey(for: last, calendar: calendar)
    }

    var xAxisStrideDays: Int { max(1, (dayCount + 6) / 7) }

    var xAxisFormat: Date.FormatStyle {
        dayCount <= 7 ? Date.FormatStyle().weekday(.abbreviated)
            : Date.FormatStyle().month(.defaultDigits).day(.defaultDigits)
    }
}

enum ChartDirection {
    case up, down

    var localizedTitle: String {
        switch self {
        case .up: return String(localized: "Upload", bundle: .main)
        case .down: return String(localized: "Download", bundle: .main)
        }
    }
}

struct ChartPoint: Identifiable {
    let id: String
    let date: Date
    let bytes: Int64
    let direction: ChartDirection
}

struct UsageModel {
    let recent: [DailyUsageEntry]
    let series: [ChartPoint]
    let totalUp: Int64
    let totalDown: Int64

    var total: Int64 { TrafficSnapshot.addBytes(totalUp, totalDown) }
}

/// Pure shaping of the persisted daily log into the windowed model the
/// Statistics screen renders. Kept out of the view so the summary and
/// the chart share exactly one windowing rule (and can be unit-tested).
enum StatisticsUsage {
    static func model(
        entries: [DailyUsageEntry],
        window: StatisticsWindow,
        calendar: Calendar = .current
    ) -> UsageModel {
        let windowed = DailyUsage.entriesInWindow(
            entries,
            days: window.dayCount,
            endingAt: window.endingAt,
            calendar: calendar
        )
        let totalUp = windowed.reduce(Int64(0)) { TrafficSnapshot.addBytes($0, $1.up) }
        let totalDown = windowed.reduce(Int64(0)) { TrafficSnapshot.addBytes($0, $1.down) }
        return UsageModel(
            recent: Array(windowed.reversed()),
            series: series(entries: entries, window: window, calendar: calendar),
            totalUp: totalUp,
            totalDown: totalDown
        )
    }

    /// Builds chart points covering exactly `window.dayCount` days,
    /// ending at `endingAt`. Days with no recorded traffic show as zero
    /// bars rather than gaps so the x-axis stays evenly spaced.
    static func series(
        entries: [DailyUsageEntry],
        window: StatisticsWindow,
        calendar: Calendar = .current
    ) -> [ChartPoint] {
        let startOfToday = calendar.startOfDay(for: window.endingAt)
        // Build the lookup defensively instead of `uniqueKeysWithValues`:
        // a hand-edited / restored daily log could contain duplicate day
        // keys, and a trap in a chart body is not an acceptable failure.
        var lookup: [String: DailyUsageEntry] = [:]
        lookup.reserveCapacity(entries.count)
        for entry in entries {
            lookup[entry.day] = entry
        }
        var points: [ChartPoint] = []
        points.reserveCapacity(window.dayCount * 2)

        for offset in stride(from: window.dayCount - 1, through: 0, by: -1) {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: startOfToday) else {
                continue
            }
            let key = DailyUsage.dayKey(for: date, calendar: calendar)
            let entry = lookup[key]
            points.append(ChartPoint(id: "\(key)-up", date: date, bytes: entry?.up ?? 0, direction: .up))
            points.append(ChartPoint(id: "\(key)-down", date: date, bytes: entry?.down ?? 0, direction: .down))
        }
        return points
    }
}
