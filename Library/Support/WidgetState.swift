import Foundation

/// Connection state the widget renders, mapped from `NEVPNStatus` by the
/// host app. Kept as a plain string-backed enum so the widget extension
/// never needs to import NetworkExtension.
public enum WidgetVPNState: String, Codable, Equatable, Hashable, Sendable {
    case disconnected
    case connecting
    case connected
    case disconnecting

    /// States in which the tunnel is (or is becoming) up. The widget's
    /// button offers "Disconnect" for every one of them so a tap during
    /// a transition cancels it instead of queueing a second start.
    public var isActive: Bool { self != .disconnected }
}

/// Cross-process snapshot of the dashboard state, published by the host
/// app into the App Group container and read by the iOS Home Screen
/// widget. WidgetKit cannot sample live counters on a timer, so the
/// widget renders whatever the host last published; `updatedAt` lets
/// the widget grey out values that stopped being refreshed (app
/// suspended or terminated while the tunnel kept running).
public struct WidgetStateSnapshot: Codable, Equatable, Sendable {
    public var state: WidgetVPNState
    public var profileName: String
    /// Bytes per second, as published by the extension's 1 Hz status frames.
    public var downloadSpeed: Int64
    public var uploadSpeed: Int64
    public var connections: Int64
    /// Cumulative bytes credited to the local calendar day by
    /// `DailyUsageStore`.
    public var todayUp: Int64
    public var todayDown: Int64
    /// Session-scoped extension totals, shown under the rates on the
    /// large widget family.
    public var sessionUpTotal: Int64
    public var sessionDownTotal: Int64
    /// Local-calendar day the `today*` totals were accumulated for.
    /// Lets the widget zero yesterday's totals after midnight even
    /// when the host app has not republished since. `nil` in snapshots
    /// published before this field existed.
    public var day: String?
    /// Time of the VPN state change. Older snapshots only have `updatedAt`.
    public var stateChangedAt: Date?
    public var updatedAt: Date

    public init(
        state: WidgetVPNState,
        profileName: String,
        downloadSpeed: Int64,
        uploadSpeed: Int64,
        connections: Int64,
        todayUp: Int64,
        todayDown: Int64,
        sessionUpTotal: Int64,
        sessionDownTotal: Int64,
        day: String? = nil,
        stateChangedAt: Date? = nil,
        updatedAt: Date
    ) {
        self.state = state
        self.profileName = profileName
        self.downloadSpeed = downloadSpeed
        self.uploadSpeed = uploadSpeed
        self.connections = connections
        self.todayUp = todayUp
        self.todayDown = todayDown
        self.sessionUpTotal = sessionUpTotal
        self.sessionDownTotal = sessionDownTotal
        self.day = day
        self.stateChangedAt = stateChangedAt
        self.updatedAt = updatedAt
    }

    /// `YYYY-MM-DD` in `calendar` for `date`, in the fixed POSIX locale
    /// so keys never depend on the user's region. Kept in the same
    /// format as `DailyUsage.dayKey`; duplicated here because the
    /// widget extension compiles this file without the Library models.
    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        var cal = calendar
        cal.locale = Locale(identifier: "en_US_POSIX")
        let components = cal.dateComponents([.year, .month, .day], from: date)
        return String(
            format: "%04d-%02d-%02d",
            components.year ?? 1970,
            components.month ?? 1,
            components.day ?? 1
        )
    }

    public var todayTotal: Int64 { Self.addBytes(todayUp, todayDown) }
    public var sessionTotal: Int64 { Self.addBytes(sessionUpTotal, sessionDownTotal) }

    /// Sums byte counters with the same clamp-and-saturate rule the
    /// dashboard uses (`TrafficSnapshot.addBytes`). Duplicated here so
    /// this file stays dependency-free for the widget extension target.
    public static func addBytes(_ lhs: Int64, _ rhs: Int64) -> Int64 {
        let (sum, overflow) = max(0, lhs).addingReportingOverflow(max(0, rhs))
        return overflow ? .max : sum
    }

    /// True when the host has not published anything yet (fresh install,
    /// or the widget was added before the app ever ran).
    public static let empty = WidgetStateSnapshot(
        state: .disconnected,
        profileName: "",
        downloadSpeed: 0,
        uploadSpeed: 0,
        connections: 0,
        todayUp: 0,
        todayDown: 0,
        sessionUpTotal: 0,
        sessionDownTotal: 0,
        updatedAt: .distantPast
    )

    /// Live values render in primary color only while the tunnel is
    /// connected and the snapshot is recent enough to still describe
    /// the running session.
    public var isLive: Bool { state == .connected && !isStale() }

    /// How long a published snapshot may age before the widget treats
    /// its rates as stale. Longer than any refresh interval the host
    /// sustains while foreground, shorter than a day.
    public static let staleTolerance: TimeInterval = 5 * 60

    /// Used by a headless intent that knows the new VPN state but has no new traffic sample.
    public mutating func recordState(_ state: WidgetVPNState, at date: Date = Date()) {
        self.state = state
        stateChangedAt = date
    }

    public var transitionDeadline: Date? {
        guard state == .connecting || state == .disconnecting else { return nil }
        return (stateChangedAt ?? updatedAt).addingTimeInterval(60)
    }

    public func hasRecentTransition(now: Date = Date()) -> Bool {
        transitionDeadline.map { now < $0 } ?? false
    }

    /// The activity probe settles a transition as soon as it reaches its requested state.
    /// In the opposite direction the host may still be starting or stopping.
    public mutating func reconcile(activity: TunnelActivity.Status, now: Date) {
        // Legacy snapshots used the same timestamp for state and traffic.
        if stateChangedAt == nil { stateChangedAt = updatedAt }
        switch activity {
        case .stopped:
            if state != .connecting || !hasRecentTransition(now: now) { state = .disconnected }
        case let .running(since: startedAt):
            let hadSession = state != .disconnected
            if state != .disconnecting || !hasRecentTransition(now: now) { state = .connected }
            if hadSession && updatedAt >= startedAt { return }
        }
        downloadSpeed = 0
        uploadSpeed = 0
        connections = 0
        sessionUpTotal = 0
        sessionDownTotal = 0
        updatedAt = .distantPast
    }

    public func isStale(now: Date = Date(), tolerance: TimeInterval = staleTolerance) -> Bool {
        now.timeIntervalSince(updatedAt) > tolerance
    }
}

/// App Group rendezvous for the widget state file, mirroring
/// `TunnelActivity`'s pipe probe. Both the host app (writer, via
/// the Library framework) and the widget extension (reader, compiling
/// this file directly) compute the same path.
public enum WidgetState {
    public static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConfiguration.appGroupID)?
            .appendingPathComponent(AppConfiguration.widgetStateFileName)
    }

    /// Decodes the published snapshot, or returns `nil` when the file is
    /// missing or unreadable. Never throws: a widget timeline must not
    /// fail because of a stale or corrupt snapshot.
    public static func load(from url: URL? = nil) -> WidgetStateSnapshot? {
        guard let url = url ?? fileURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(WidgetStateSnapshot.self, from: data)
    }

    /// Atomically writes the snapshot for the widget extension to read.
    public static func save(_ snapshot: WidgetStateSnapshot, to url: URL? = nil) throws {
        guard let url = url ?? fileURL else { throw CocoaError(.fileNoSuchFile) }
        let data = try JSONEncoder().encode(snapshot)
        // On a real device the App Group container always exists once
        // `containerURL` resolves. Simulator builds can hand back a path
        // whose directory has not been created yet (e.g. after the app
        // was reinstalled), so ensure it before writing.
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
    }
}