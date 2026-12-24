import Charts
import Library
import SwiftUI

struct TrafficHourlyChart: View {
    let hours: [TrafficAmount]

    var body: some View {
        Chart {
            ForEach(hours.indices, id: \.self) { hour in
                BarMark(x: .value("Hour", hour), y: .value("Upload", hours[hour].up))
                    .foregroundStyle(.blue)
                BarMark(x: .value("Hour", hour), y: .value("Download", hours[hour].down))
                    .foregroundStyle(.green)
            }
        }
        .chartXAxis {
            AxisMarks(values: [0, 4, 8, 12, 16, 20, 23]) { value in
                AxisValueLabel {
                    if let hour = value.as(Int.self) {
                        Text(verbatim: String(format: "%02d", hour)).font(.caption2.monospacedDigit())
                    }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let bytes = value.as(Int64.self) {
                        Text(ByteFormatter.string(bytes)).font(.caption2)
                    }
                }
            }
        }
    }
}

private extension TrafficDimension {
    var title: LocalizedStringKey {
        switch self {
        case .node: "Node"
        case .group: "Proxy Group"
        case .rule: "Rule"
        case .profile: "Profile"
        case .route: "Direct / Proxy"
        case .network: "Network"
        case .domain: "Domain"
        }
    }
}

struct TrafficBreakdownCard: View {
    let store: TrafficAnalysisStore
    let keys: ClosedRange<String>
    @Environment(ProfileStore.self) private var profiles
    @State private var dimension: TrafficDimension = .node
    @State private var limit = 10

    var body: some View {
        let rows = store.analysis.filtered(to: keys).entries(for: dimension)
        let total = rows.reduce(Int64(0)) { TrafficSnapshot.addBytes($0, $1.bytes.total) }
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                ProxyCatMetricHeader(
                    title: "Traffic Breakdown", systemImage: "chart.bar.xaxis", tint: .accentColor,
                    titleFont: .subheadline.weight(.semibold)
                )
                Spacer(minLength: 4)
                Picker("Traffic Breakdown", selection: $dimension) {
                    ForEach(TrafficDimension.allCases, id: \.self) { value in
                        Text(value.title).tag(value)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityIdentifier("statistics.dimension")
                .onChange(of: dimension) { limit = 10 }
                .onChange(of: keys) { limit = 10 }
            }

            if dimension == .domain {
                Toggle("Record Domain Usage", isOn: Binding(
                    get: { store.analysis.domainsEnabled },
                    set: { enabled in Task { await store.configure(domains: enabled) } }
                ))
                .disabled(!store.hasLoaded || store.isUpdating)
                .accessibilityIdentifier("statistics.domains")
                Text("Off by default. Domain names stay on this device for up to 30 days. Turning this off deletes saved domain usage.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !store.hasLoaded && store.errorMessage == nil {
                ProgressView().frame(maxWidth: .infinity)
            } else if dimension != .domain || store.analysis.domainsEnabled {
                if rows.isEmpty {
                    Text("No breakdown data for these dates.")
                        .foregroundStyle(.secondary)
                        .font(.subheadline)
                } else {
                    ForEach(rows.prefix(limit)) { row in
                        usageRow(row, total: total)
                    }
                    if rows.count > limit {
                        Button("Show More") { limit += 20 }
                            .font(.subheadline)
                    }
                }
            }
            Divider()
            Text("The tunnel updates hourly, profile and network totals about every 30 seconds. The app tracks daily totals separately.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Other breakdowns sample up to 512 active connections every 5 seconds and may miss short connections. Each category keeps 128 names per day. Additional names are grouped under Other.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if dimension == .rule {
                Text("Rules are grouped by type and named rule set. Domain conditions and addresses are omitted.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .proxyCatCard()
    }

    private func usageRow(_ row: TrafficBreakdownEntry, total: Int64) -> some View {
        let fraction = Double(row.bytes.total) / Double(max(total, 1))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                label(row.id)
                    .lineLimit(2)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(ByteFormatter.string(row.bytes.total))
                    .monospacedDigit()
                    .fixedSize()
            }
            .font(.subheadline.weight(.medium))
            ProgressView(value: fraction)
                .tint(.accentColor)
                .accessibilityHidden(true)
            HStack {
                Label(ByteFormatter.string(row.bytes.up), systemImage: "arrow.up").foregroundStyle(.blue)
                Label(ByteFormatter.string(row.bytes.down), systemImage: "arrow.down").foregroundStyle(.green)
                Spacer()
                Text(fraction, format: .percent.precision(.fractionLength(0...1)))
                    .foregroundStyle(.secondary)
            }
            .font(.caption.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }

    private func label(_ key: String) -> Text {
        guard !key.isEmpty else { return Text("Other") }
        switch (dimension, key) {
        case (.network, "wifi"): return Text("Wi-Fi")
        case (.network, "cellular"): return Text("Cellular")
        case (.network, "wired"): return Text("Wired")
        case (.network, "other"): return Text("Other")
        case (.route, "direct"): return Text("Direct")
        case (.route, "proxy"): return Text("Proxy")
        case (.route, "reject"): return Text("Reject")
        case (.profile, _):
            let id = UUID(uuidString: key)
            return Text(verbatim: profiles.profiles.first { $0.id == id }?.name ?? key)
        default: return Text(verbatim: key)
        }
    }
}
