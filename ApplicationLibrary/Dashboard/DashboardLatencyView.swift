import Library
import SwiftUI

struct DashboardLatencyView: View {
    let isConnected: Bool
    let isNetworkTransitioning: Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var history: [WebsiteLatency.Site: [WebsiteLatency.Sample]] = [:]
    @State private var isMeasuring = false
    @State private var refreshRequest = 0

    private static let historyLimit = 12

    private var canMeasure: Bool {
        scenePhase == .active && !isNetworkTransitioning
    }

    private struct MeasurementTrigger: Equatable {
        let canMeasure: Bool
        let isConnected: Bool
        let refreshRequest: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Latency Test", systemImage: "stopwatch")
                    .font(.headline)
                Spacer()
                Button {
                    refreshRequest += 1
                } label: {
                    Label("Refresh latency", systemImage: "arrow.clockwise")
                        .labelStyle(.iconOnly)
                        .opacity(isMeasuring ? 0 : 1)
                        .overlay {
                            if isMeasuring {
                                ProgressView().controlSize(.small)
                            }
                        }
                }
                .buttonStyle(.bordered)
                .disabled(!canMeasure || isMeasuring)
                .accessibilityValue(isMeasuring ? Text("Testing latency") : Text(""))
                .accessibilityIdentifier("dashboard.latency.refresh")
            }

            if dynamicTypeSize.isAccessibilitySize {
                stackedSites
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        ForEach(WebsiteLatency.Site.allCases, id: \.self) { siteView($0) }
                    }
                    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 14) {
                        GridRow {
                            siteView(.bilibili)
                            siteView(.douyin)
                        }
                        GridRow {
                            siteView(.google)
                            siteView(.cloudflare)
                        }
                    }
                    stackedSites
                }
            }
        }
        .proxyCatCard()
        .accessibilityIdentifier("dashboard.latency")
        .task(id: MeasurementTrigger(
            canMeasure: canMeasure,
            isConnected: isConnected,
            refreshRequest: refreshRequest
        )) {
            await measureWhileVisible()
        }
    }

    private var stackedSites: some View {
        VStack(spacing: 14) {
            ForEach(WebsiteLatency.Site.allCases, id: \.self) { siteView($0) }
        }
    }

    private func siteView(_ site: WebsiteLatency.Site) -> some View {
        LatencySiteView(site: site, samples: history[site] ?? [], historyLimit: Self.historyLimit)
    }

    private func measureWhileVisible() async {
        guard !Task.isCancelled else { return }
        isMeasuring = false
        guard canMeasure else { return }

        while !Task.isCancelled {
            isMeasuring = true
            guard let samples = try? await WebsiteLatency.measureAll(), !Task.isCancelled else { return }
            for (site, sample) in samples {
                history[site] = Array(((history[site] ?? []) + [sample]).suffix(Self.historyLimit))
            }
            isMeasuring = false
            try? await Task.sleep(for: .seconds(30))
        }
    }
}

private struct LatencySiteView: View {
    let site: WebsiteLatency.Site
    let samples: [WebsiteLatency.Sample]
    let historyLimit: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    siteLabel
                    regionBadge
                }
                VStack(alignment: .leading, spacing: 4) {
                    siteLabel
                    regionBadge
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    latestValue
                    historyDots
                }
                VStack(alignment: .leading, spacing: 5) {
                    latestValue
                    historyDots
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("dashboard.latency.\(site.rawValue)")
    }

    private var siteLabel: some View {
        Label {
            Text(appearance.title)
                .font(.subheadline.weight(.semibold))
        } icon: {
            Image(systemName: appearance.symbol)
                .foregroundStyle(appearance.tint)
        }
    }

    private var regionBadge: some View {
        ProxyCatBadge(
            text: appearance.isDomestic ? String(localized: "Domestic") : String(localized: "International"),
            tint: appearance.isDomestic ? .blue : .teal
        )
    }

    private var latestValue: some View {
        Group {
            switch samples.last {
            case .milliseconds(let milliseconds):
                Text("\(milliseconds) ms")
            case .unavailable:
                Text("Unavailable")
            case nil:
                Text(verbatim: "—")
                    .accessibilityLabel(Text("No latency measurement"))
            }
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .foregroundStyle(sampleColor(samples.last))
    }

    private var historyDots: some View {
        HStack(spacing: 3) {
            ForEach(0..<historyLimit, id: \.self) { index in
                let sampleIndex = index - (historyLimit - samples.count)
                let sample = sampleIndex >= 0 ? samples[sampleIndex] : nil
                Circle()
                    .fill(sampleColor(sample))
                    .frame(width: 5, height: 5)
            }
        }
        .accessibilityHidden(true)
    }

    private var appearance: (title: LocalizedStringKey, symbol: String, tint: Color, isDomestic: Bool) {
        switch site {
        case .bilibili: ("Bilibili", "tv", .pink, true)
        case .douyin: ("Douyin", "music.note", .purple, true)
        case .google: ("Google", "magnifyingglass", .blue, false)
        case .cloudflare: ("Cloudflare", "cloud.fill", .orange, false)
        }
    }

    private func sampleColor(_ sample: WebsiteLatency.Sample?) -> Color {
        switch sample {
        case .milliseconds(..<100):
            colorScheme == .dark ? .green : Color(red: 0.06, green: 0.48, blue: 0.24)
        case .milliseconds(..<160):
            colorScheme == .dark ? Color(red: 0.58, green: 0.82, blue: 0.12) : Color(red: 0.33, green: 0.46, blue: 0.03)
        case .milliseconds(..<250):
            colorScheme == .dark ? .yellow : Color(red: 0.58, green: 0.41, blue: 0.02)
        case .milliseconds:
            colorScheme == .dark ? .orange : Color(red: 0.73, green: 0.29, blue: 0.02)
        case .unavailable:
            .red
        case nil:
            .secondary.opacity(0.25)
        }
    }
}
