import Library
import SwiftUI

public struct NetworkTimelineView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var events: [NetworkEvent]?
    @State private var filter = NetworkEventFilter()
    @State private var now = Date()
    @State private var loadFailed = false
    @State private var confirmClear = false
    @State private var clearing = false
    @State private var clearFailed = false
    @State private var revision = 0

    public init() {}

    public var body: some View {
        Group {
            if loadFailed {
                ProxyCatLoadFailureView(message: String(localized: "Could not read the network timeline.")) {
                    Task { await reload() }
                }
            } else if let events {
                timeline(events)
            } else {
                ProxyCatLoadingView()
            }
        }
        .navigationTitle("Network Timeline")
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .proxyCatTrailing) {
                Button(role: .destructive) {
                    confirmClear = true
                } label: {
                    Label("Clear Timeline", systemImage: "trash")
                }
                .accessibilityIdentifier("timeline.clear")
                .disabled(clearing || (!loadFailed && events?.isEmpty != false))
            }
        }
        .alert("Clear the network timeline?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) { Task { await clear() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All events will be removed, including those hidden by filters. Saved logs will be kept.")
        }
        .alert("Could not clear the network timeline.", isPresented: $clearFailed) {
            Button("OK", role: .cancel) {}
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            // The packet tunnel also writes while this view is open. Refresh
            // only on screen so no observer or polling survives navigation.
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func timeline(_ events: [NetworkEvent]) -> some View {
        let visible = filter.apply(to: events, now: now)
        return List {
            Section {
                TimelineSummary(summary: NetworkEventSummary(events: events, now: now))
            } header: {
                Text("Last 24 Hours")
            } footer: {
                Text("The app and tunnel keep the latest 500 observed events on this device. Network and proxy names are omitted.")
            }

            Section {
                Picker("Range", selection: $filter.period) {
                    ForEach(NetworkEventFilter.Period.allCases, id: \.self) { period in
                        Text(period.title).tag(period)
                    }
                }
                .accessibilityIdentifier("timeline.range")
                Picker("Event Type", selection: $filter.category) {
                    Text("All Events").tag(NetworkEvent.Category?.none)
                    ForEach(NetworkEvent.Category.allCases, id: \.self) { category in
                        Text(category.title).tag(Optional(category))
                    }
                }
                .accessibilityIdentifier("timeline.type")
                Toggle("Issues Only", isOn: $filter.issuesOnly)
                    .accessibilityIdentifier("timeline.issues")
            }
            .pickerStyle(.menu)

            Section {
                if events.isEmpty {
                    ProxyCatEmptyState(
                        title: "No network events yet", systemImage: "clock",
                        description: "Network, VPN and proxy changes will appear here as they are observed."
                    )
                } else if visible.isEmpty {
                    ContentUnavailableView {
                        Label("No matching events", systemImage: "line.3.horizontal.decrease.circle")
                    } actions: {
                        Button("Show All Events") {
                            filter = NetworkEventFilter()
                            filter.period = .all
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    ForEach(visible) { event in
                        TimelineEventRow(event: event)
                    }
                }
            } header: {
                HStack {
                    Text("Events")
                    Spacer()
                    Text(visible.count, format: .number).monospacedDigit()
                }
            }
        }
        .listStyle(.proxyCatGrouped)
        .refreshable { await reload() }
    }

    private func reload() async {
        guard !clearing else { return }
        revision &+= 1
        let request = revision
        do {
            let updated = try await NetworkEventStore.shared.events()
            guard !Task.isCancelled, request == revision else { return }
            events = updated
            now = Date()
            loadFailed = false
        } catch {
            if !Task.isCancelled, request == revision { loadFailed = true }
        }
    }

    private func clear() async {
        revision &+= 1
        clearing = true
        defer { clearing = false }
        do {
            try await NetworkEventStore.shared.clear()
            events = []
            loadFailed = false
        } catch {
            clearFailed = true
        }
    }
}

private struct TimelineSummary: View {
    let summary: NetworkEventSummary

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            metric("Issues", value: summary.issueCount.formatted(), tint: summary.issueCount > 0 ? .orange : .primary)
            Divider()
            metric("Path Losses", value: summary.pathLossCount.formatted())
            Divider()
            metric("Avg. Recovery", value: recovery)
        }
        .padding(.vertical, 6)
    }

    private var recovery: String {
        guard let seconds = summary.averageRecovery else { return "—" }
        return Duration.seconds(seconds).formatted(.units(
            allowed: [.hours, .minutes, .seconds, .milliseconds], width: .narrow, maximumUnitCount: 2
        ))
    }

    private func metric(_ label: LocalizedStringKey, value: String, tint: Color = .primary) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(tint)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

private struct TimelineEventRow: View {
    let event: NetworkEvent

    var body: some View {
        let category = event.kind.category
        HStack(alignment: .top, spacing: 12) {
            ProxyCatIconTile(
                systemImage: event.kind.isIssue ? "exclamationmark.triangle.fill" : category.symbol,
                tint: event.kind.isIssue ? .orange : category.tint
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(event.kind.title)
                    .font(.subheadline.weight(.medium))
                switch event.kind {
                case .path(let from, let to, _):
                    HStack(spacing: 6) {
                        Text(from.title)
                        Image(systemName: "arrow.forward")
                        Text(to.title)
                    }
                    .font(.subheadline)
                case .proxySelectionChanged(let count):
                    HStack {
                        Text("Changed groups")
                        Text(count, format: .number)
                    }
                    .font(.subheadline)
                default: EmptyView()
                }
                HStack {
                    Text(category.title)
                    Text(event.date, format: .dateTime.year().month().day().hour().minute().second())
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

private extension NetworkEventFilter.Period {
    var title: LocalizedStringKey {
        switch self {
        case .hour: "Last Hour"
        case .day: "Last 24 Hours"
        case .week: "Last 7 Days"
        case .all: "All Time"
        }
    }
}

private extension NetworkEvent.Category {
    var title: LocalizedStringKey {
        switch self {
        case .network: "Network"
        case .vpn: "VPN"
        case .proxy: "Proxy"
        }
    }

    var symbol: String {
        switch self {
        case .network: "network"
        case .vpn: "lock.shield"
        case .proxy: "arrow.triangle.branch"
        }
    }

    var tint: Color {
        switch self {
        case .network: .blue
        case .vpn: .green
        case .proxy: .purple
        }
    }
}

extension NetworkEvent.Path {
    var title: LocalizedStringKey {
        switch self {
        case .wifi: "Wi-Fi"
        case .cellular: "Cellular"
        case .wired: "Ethernet"
        case .multiple: "Multiple interfaces"
        case .other: "Other interface"
        case .requiresConnection: "Connection required"
        case .unavailable: "Unavailable"
        }
    }
}

private extension NetworkEvent.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .path(_, .unavailable, _): "Network path unavailable"
        case .path(_, _, .some): "Network path restored"
        case .path: "Network path changed"
        case .vpn(let state):
            switch state {
            case .connecting: "Connecting"
            case .connected: "Connected"
            case .reasserting: "Reasserting"
            case .disconnecting: "Disconnecting"
            case .disconnected: "Disconnected"
            case .unconfigured: "Not configured"
            }
        case .tunnelStartFailed: "Tunnel failed to start"
        case .settingsUpdateFailed: "Could not apply VPN settings"
        case .autoConnectUpdateFailed: "Could not update Auto Connect"
        case .proxySelectionChanged: "Proxy selection changed"
        case .proxyChangeFailed: "Could not change proxy selection"
        case .proxyTestFailed: "Proxy test failed"
        }
    }
}
