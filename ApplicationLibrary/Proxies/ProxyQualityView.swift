import Charts
import Library
import SwiftUI

struct ProxyQualityView: View {
    enum Source {
        case group(Proxy)
        case provider(ProxyProvider)
    }

    let member: ProxyMember
    let store: ProxiesStore
    let source: Source

    @Environment(\.dismiss) private var dismiss
    @State private var days = 1
    @State private var confirmClear = false

    var body: some View {
        let history = store.qualitySamples(for: member)
        let cutoff = Date().addingTimeInterval(-Double(days) * 86_400)
        let samples = days == 0 ? history : history.filter { $0.date >= cutoff }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ProxyCatUI.pageSpacing) {
                    header(history.last)
                    if !history.isEmpty {
                        Picker("Range", selection: $days) {
                            Text("24 hours").tag(1)
                            Text("7 days").tag(7)
                            Text("All tests").tag(0)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("proxies.quality.range")
                    }
                    if samples.isEmpty {
                        Label("No tests in this period", systemImage: "chart.xyaxis.line")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .proxyCatCard()
                    } else {
                        ProxyQualityChart(samples: samples)
                        metrics(ProxyQualitySummary(samples: samples))
                    }
                    Text("Only completed tests from the Proxies page are saved on this device. Results are separate for each profile, node and set of test settings.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if !history.isEmpty {
                        Button(role: .destructive) { confirmClear = true } label: {
                            Label("Clear quality history", systemImage: "trash")
                        }
                        .accessibilityIdentifier("proxies.quality.clear")
                    }
                }
                .proxyCatPage()
            }
            .background(ProxyCatUI.pageBackground.ignoresSafeArea())
            .navigationTitle("Quality history")
            .proxyCatInlineTitle()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Clear quality history?", isPresented: $confirmClear) {
                Button("Clear", role: .destructive) { store.clearQualityHistory(for: member) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes all saved tests for this node with the current profile and test settings.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 500, minHeight: 500, idealHeight: 660)
        #endif
    }

    private func header(_ latest: ProxyQualitySample?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(member.name)
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)
            if let latest {
                LabeledContent {
                    if let delay = latest.delay {
                        Text("\(delay) ms").monospacedDigit()
                    } else {
                        Text("Failed").foregroundStyle(.red)
                    }
                } label: {
                    Text(latest.date, format: .dateTime.month().day().hour().minute().second())
                }
                .font(.subheadline)
            }
            ViewThatFits(in: .horizontal) {
                HStack { actions }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) { actions }
            }
        }
        .proxyCatCard()
    }

    @ViewBuilder private var actions: some View {
        Button {
            HapticFeedback.impact.play()
            Task {
                switch source {
                case .group(let group): await store.testNode(member.name, in: group)
                case .provider(let provider): await store.testNode(member.name, in: provider)
                }
            }
        } label: {
            if isTesting {
                ProgressView().controlSize(.small)
            } else {
                Label("Test latency", systemImage: "stopwatch")
            }
        }
        .buttonStyle(.borderedProminent)
        .disabled(isTesting)
        .accessibilityIdentifier("proxies.quality.test")
        if case .group(let group) = source, group.isSelectable, group.now != member.name {
            Button {
                HapticFeedback.selection.play()
                Task { await store.select(group: group, name: member.name) }
                dismiss()
            } label: {
                Label("Use this node", systemImage: "checkmark.circle")
            }
            .buttonStyle(.bordered)
            .disabled(store.isChangingRouting(in: group.name) || store.groupTesting.contains(group.name))
        }
    }

    private var isTesting: Bool {
        switch source {
        case .group(let group): store.isTesting(member.name, in: group)
        case .provider(let provider): store.isTesting(member.name, in: provider)
        }
    }

    private func metrics(_ summary: ProxyQualitySummary) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            LabeledContent("Median latency") { milliseconds(summary.median) }
            LabeledContent("P95 latency") { milliseconds(summary.p95.map(Double.init)) }
            LabeledContent("Jitter") { milliseconds(summary.jitter) }
            LabeledContent("Availability") {
                if let availability = summary.availability {
                    Text(availability, format: .percent.precision(.fractionLength(0...1)))
                }
            }
            LabeledContent("Last failure") {
                if let date = summary.lastFailure {
                    Text(date, format: .dateTime.month().day().hour().minute().second())
                } else {
                    Text(verbatim: "—")
                }
            }
            Divider()
            Text("Jitter is the average absolute difference between consecutive successful tests. A failure starts a new sequence.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline.monospacedDigit())
        .proxyCatCard()
    }

    private func milliseconds(_ value: Double?) -> Text {
        guard let value else { return Text(verbatim: "—") }
        return Text("\(value, format: .number.precision(.fractionLength(0...1))) ms")
    }
}

private struct ProxyQualityChart: View {
    private struct Point: Identifiable {
        let id: Int
        let sample: ProxyQualitySample
        let segment: Int
    }

    private let points: [Point]

    init(samples: [ProxyQualitySample]) {
        var segment = 0
        points = samples.enumerated().map { index, sample in
            if sample.delay == nil { segment += 1 }
            return Point(id: index, sample: sample, segment: segment)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Latency (ms)").font(.subheadline.weight(.semibold))
                Spacer()
                Label("Failed", systemImage: "diamond.fill")
                    .foregroundStyle(.red)
                    .font(.caption)
            }
            Chart(points) { point in
                if let delay = point.sample.delay {
                    LineMark(
                        x: .value("Test time", point.sample.date),
                        y: .value("Latency (ms)", delay),
                        series: .value("Test sequence", point.segment)
                    )
                    .foregroundStyle(Color.accentColor)
                    .symbol(.circle)
                    .symbolSize(points.count > 30 ? 10 : 28)
                    .accessibilityValue(Text("\(delay) ms"))
                } else {
                    PointMark(
                        x: .value("Test time", point.sample.date),
                        y: .value("Latency (ms)", 0)
                    )
                    .foregroundStyle(.red)
                    .symbol(.diamond)
                    .symbolSize(45)
                    .accessibilityValue(Text("Failed"))
                }
            }
            .chartXAxis {
                if points.count > 1 {
                    AxisMarks(values: .automatic(desiredCount: 3))
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 4))
            }
            .frame(height: 150)
            .accessibilityIdentifier("proxies.quality.chart")
            LabeledContent("Tests") { Text(points.count, format: .number) }
                .font(.caption.monospacedDigit())
        }
        .proxyCatCard()
    }
}
