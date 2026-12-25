import Library
import SwiftUI

struct DashboardLatencyView: View {
    /// UserDefaults key of the Settings → General toggle that shows or
    /// hides this card on the dashboard. Read through `@AppStorage` by
    /// `DashboardView` (which gates the card) and `SettingsView`.
    static let visibilityKey = "io.proxycat.dashboard.showWebsiteLatency"

    let isConnected: Bool
    let isNetworkTransitioning: Bool

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var history: [WebsiteLatency.Site: [WebsiteLatency.Sample]] = [:]
    @State private var isMeasuring = false
    @State private var refreshRequest = 0
    @State private var lastObservedConnected: Bool?
    @State private var lastRefreshRequest = 0
    @State private var pendingPostConnectDelay = false

    private static let historyLimit = 12
    private static let postConnectProbeDelay: Duration = .milliseconds(800)
    private static let siteColumns = Array(
        repeating: GridItem(.flexible(), spacing: 12, alignment: .topLeading),
        count: 2
    )

    private var canMeasure: Bool {
        scenePhase == .active && !isNetworkTransitioning
    }

    private struct MeasurementTrigger: Equatable {
        let canMeasure: Bool
        let isConnected: Bool
        let refreshRequest: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Latency Test", systemImage: "stopwatch")
                    .font(.headline)
                Spacer()
                Button {
                    HapticFeedback.impact.play()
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
                VStack(spacing: 14) { sites }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) { sites }
                    LazyVGrid(columns: Self.siteColumns, spacing: 10) { sites }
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

    private var sites: some View {
        ForEach(WebsiteLatency.Site.allCases, id: \.self) { site in
            LatencySiteView(site: site, samples: history[site] ?? [], historyLimit: Self.historyLimit)
        }
    }

    private func measureWhileVisible() async {
        guard !Task.isCancelled else { return }
        isMeasuring = false

        let isManualRefresh = refreshRequest != lastRefreshRequest
        lastRefreshRequest = refreshRequest

        if let previous = lastObservedConnected, !previous && isConnected {
            pendingPostConnectDelay = true
        } else if !isConnected {
            pendingPostConnectDelay = false
        }
        lastObservedConnected = isConnected

        guard canMeasure else { return }

        let shouldDelay = pendingPostConnectDelay && !isManualRefresh
        pendingPostConnectDelay = false
        if shouldDelay {
            // Give the newly activated utun interface a moment to settle
            // before launching four concurrent HTTPS latency probes.
            do {
                try await Task.sleep(for: Self.postConnectProbeDelay)
            } catch {
                return
            }
        }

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
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    siteLabel
                    regionBadge
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 4) {
                    siteLabel
                    regionBadge
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    latestValue(alignment: .trailing)
                    historyDots
                }
                VStack(alignment: .leading, spacing: 4) {
                    latestValue(alignment: .topLeading)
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

    private func latestValue(alignment: Alignment) -> some View {
        ZStack(alignment: alignment) {
            // Reserve room for four-digit results and the unavailable label so the dots stay aligned.
            Text("\(4_999) ms")
                .lineLimit(1)
                .hidden()
            Text("Unavailable")
                .hidden()

            switch samples.last {
            case .milliseconds(let milliseconds):
                Text("\(milliseconds) ms")
                    .lineLimit(1)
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
        HStack(spacing: 2) {
            ForEach(0..<historyLimit, id: \.self) { index in
                let sampleIndex = index - (historyLimit - samples.count)
                let sample = sampleIndex >= 0 ? samples[sampleIndex] : nil
                Circle()
                    .fill(sampleColor(sample))
                    .frame(width: 4, height: 4)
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
