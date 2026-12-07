import SwiftUI
import WidgetKit

@main
struct ProxyCatWidgetBundle: WidgetBundle {
    var body: some Widget {
        ProxyCatStatusWidget()
    }
}

/// Home Screen status widget: selected profile, live up/down rates,
/// active connections, today's traffic, and a connect/disconnect
/// button.
///
/// Data flow: the host app's `WidgetStateCoordinator` publishes a
/// `WidgetStateSnapshot` into the App Group container whenever the
/// tunnel, traffic, profile, or daily usage changes. The widget renders
/// the latest snapshot; WidgetKit's refresh budget (plus host-driven
/// `reloadTimelines`) keeps it as current as the platform allows.
struct ProxyCatStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: AppConfiguration.widgetKind, provider: ProxyCatWidgetProvider()) { entry in
            ProxyCatWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("ProxyCat")
        .description("Live status, traffic, and quick connect.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct ProxyCatWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetStateSnapshot
}

struct ProxyCatWidgetProvider: TimelineProvider {
    /// Best-effort cadence for system-driven refreshes. The system may
    /// defer or throttle this; meaningful changes force reloads from the
    /// host app instead.
    static let refreshInterval: TimeInterval = 5 * 60

    func placeholder(in context: Context) -> ProxyCatWidgetEntry {
        ProxyCatWidgetEntry(date: .now, snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (ProxyCatWidgetEntry) -> Void) {
        completion(ProxyCatWidgetEntry(date: .now, snapshot: Self.publishedSnapshot()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ProxyCatWidgetEntry>) -> Void) {
        let date = Date.now
        let entry = ProxyCatWidgetEntry(date: date, snapshot: Self.publishedSnapshot())
        completion(Timeline(entries: [entry], policy: .after(date.addingTimeInterval(Self.refreshInterval))))
    }

    /// Reads the host-published snapshot and reconciles it against the
    /// tunnel activity lock. The Network Extension holds the lock for
    /// the tunnel's whole lifetime, so the widget reports the true
    /// connection state even when the host app is suspended (an on-demand
    /// connection started after the last publish) or terminated (the
    /// tunnel died without the app observing it). Transient states are
    /// left alone: the lock may not exist yet while connecting.
    static func publishedSnapshot() -> WidgetStateSnapshot {
        var snapshot = WidgetState.load() ?? .empty
        // Transitional states are only trustworthy for a short grace
        // period: if the host app died mid-toggle, nothing will ever
        // republish, so after the grace the lock decides.
        if snapshot.state == .connecting || snapshot.state == .disconnecting {
            if snapshot.isStale(tolerance: Self.transitionalGrace) {
                var running = false
                if let url = TunnelActivity.fileURL {
                    running = (try? TunnelActivity.isRunning(at: url)) ?? false
                }
                snapshot.state = running ? .connected : .disconnected
            }
        } else if let url = TunnelActivity.fileURL,
                  let running = try? TunnelActivity.isRunning(at: url) {
            if !snapshot.state.isActive, running {
                snapshot.state = .connected
            } else if snapshot.state == .connected, !running {
                snapshot.state = .disconnected
            }
        }
        // Day rollover: yesterday's totals must not keep being labeled
        // "Today" while the host app stays suspended across midnight.
        if let day = snapshot.day, day != WidgetStateSnapshot.dayKey(for: Date()) {
            snapshot.todayUp = 0
            snapshot.todayDown = 0
        }
        return snapshot
    }

    /// How long a transitional state may age before the tunnel lock
    /// overrides it. Long enough to cover a healthy negotiation
    /// window, short enough that a dead host cannot pin the widget.
    static let transitionalGrace: TimeInterval = 60
}

// MARK: - View

struct ProxyCatWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ProxyCatWidgetEntry

    private var snapshot: WidgetStateSnapshot { entry.snapshot }
    private var isSmall: Bool { family == .systemSmall }
    private var isLarge: Bool { family == .systemLarge }

    var body: some View {
        VStack(alignment: .leading, spacing: isSmall ? 4 : 6) {
            header
            profileRow
            if isSmall {
                compactSpeedRow
                compactMetricsRow
            } else {
                speedCards
                metricsRow
            }
            Spacer(minLength: 0)
            toggleButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 2)
        .padding(.vertical, 2)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(statusColor)
                .frame(width: 7, height: 7)
            Text(statusLabel)
                .font(isSmall ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            if !isSmall {
                Image("ProxyCatFace")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
    }

    private var statusLabel: LocalizedStringKey {
        switch snapshot.state {
        case .connected: return "Connected"
        case .connecting: return "Connecting"
        case .disconnecting: return "Disconnecting"
        case .disconnected: return "Disconnected"
        }
    }

    /// Mirrors the Dashboard's status colors.
    private var statusColor: Color {
        switch snapshot.state {
        case .connected: return .green
        case .connecting: return .orange
        case .disconnecting: return .yellow
        case .disconnected: return .gray
        }
    }

    // MARK: Profile

    private var profileRow: some View {
        HStack(spacing: 4) {
            Image(systemName: "doc.text")
                .accessibilityHidden(true)
            Text(snapshot.profileName.isEmpty ? String(localized: "No profile selected") : snapshot.profileName)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: Metrics

    private var speedCards: some View {
        HStack(spacing: 8) {
            speedCard(
                title: "Download speed",
                symbol: "arrow.down.circle.fill",
                tint: .green,
                rate: snapshot.downloadSpeed,
                total: isLarge ? snapshot.sessionDownTotal : nil
            )
            speedCard(
                title: "Upload speed",
                symbol: "arrow.up.circle.fill",
                tint: .blue,
                rate: snapshot.uploadSpeed,
                total: isLarge ? snapshot.sessionUpTotal : nil
            )
        }
    }

    private func speedCard(
        title: LocalizedStringKey,
        symbol: String,
        tint: Color,
        rate: Int64,
        total: Int64?
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                Text(title)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            Text(ByteFormatter.rate(rate))
                .font((isLarge ? Font.subheadline : Font.footnote).weight(.semibold).monospacedDigit())
                .foregroundStyle(snapshot.isLive ? Color.primary : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let total {
                Text(ByteFormatter.string(total))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .padding(.horizontal, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var metricsRow: some View {
        HStack(spacing: 8) {
            statCell(
                value: "\(snapshot.connections)",
                label: "Connections",
                valueColor: snapshot.isLive ? .primary : .secondary
            )
            statCell(
                value: ByteFormatter.string(snapshot.todayTotal),
                label: "Today",
                valueColor: .primary
            )
        }
    }

    private func statCell(value: String, label: LocalizedStringKey, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.footnote.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Small family: rates and metrics collapse into single compact rows.
    private var compactSpeedRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(ByteFormatter.rate(snapshot.downloadSpeed))
                    .foregroundStyle(snapshot.isLive ? .primary : .secondary)
            }
            HStack(spacing: 2) {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(ByteFormatter.rate(snapshot.uploadSpeed))
                    .foregroundStyle(snapshot.isLive ? .primary : .secondary)
            }
            Spacer(minLength: 0)
        }
        .font(.caption2.weight(.medium))
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var compactMetricsRow: some View {
        HStack(spacing: 4) {
            Image(systemName: "network")
                .accessibilityHidden(true)
            Text("\(snapshot.connections)")
                .foregroundStyle(snapshot.isLive ? .primary : .secondary)
            Spacer(minLength: 6)
            Text("Today")
                .foregroundStyle(.secondary)
            Text(ByteFormatter.string(snapshot.todayTotal))
        }
        .font(.caption2)
        .monospacedDigit()
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .accessibilityLabel(
            "\(String(localized: "Connections")) \(snapshot.connections), \(String(localized: "Today")) \(ByteFormatter.string(snapshot.todayTotal))"
        )
    }

    // MARK: Toggle

    private var toggleButton: some View {
        let isActive = snapshot.state.isActive
        return Button(intent: ProxyCatToggleVPNIntent.toggle(from: snapshot.state)) {
            HStack(spacing: 4) {
                Image(systemName: isActive ? "stop.fill" : "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .accessibilityHidden(true)
                Text(isActive ? String(localized: "Disconnect") : String(localized: "Connect"))
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .foregroundStyle(.white)
            .background(
                isActive ? Color.red : Color.accentColor,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Intent construction

extension ProxyCatToggleVPNIntent {
    /// The intent for a widget button rendering `state`: tapping it asks
    /// the app for the opposite of the current connection state.
    static func toggle(from state: WidgetVPNState) -> ProxyCatToggleVPNIntent {
        // Parameter assignment goes through the reference-type property
        // wrapper, matching Apple's widget template pattern.
        let intent = ProxyCatToggleVPNIntent()
        intent.connected = !state.isActive
        return intent
    }
}

// MARK: - Preview data

extension WidgetStateSnapshot {
    /// Fictional values for the widget gallery placeholder and Xcode
    /// previews. Never published by the host app.
    static var sample: WidgetStateSnapshot {
        WidgetStateSnapshot(
            state: .connected,
            profileName: "Sample Profile",
            downloadSpeed: 1_572_864,
            uploadSpeed: 122_880,
            connections: 12,
            todayUp: 262_144_000,
            todayDown: 1_288_490_189,
            sessionUpTotal: 52_428_800,
            sessionDownTotal: 262_144_000,
            updatedAt: Date()
        )
    }
}

#Preview("Small", as: .systemSmall) {
    ProxyCatStatusWidget()
} timeline: {
    ProxyCatWidgetEntry(date: .now, snapshot: .sample)
}

#Preview("Medium", as: .systemMedium) {
    ProxyCatStatusWidget()
} timeline: {
    ProxyCatWidgetEntry(date: .now, snapshot: .sample)
}

#Preview("Large", as: .systemLarge) {
    ProxyCatStatusWidget()
} timeline: {
    ProxyCatWidgetEntry(date: .now, snapshot: .sample)
}