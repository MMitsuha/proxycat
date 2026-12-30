import Library
import NetworkExtension
import SwiftUI

public struct DashboardView: View {
    @Environment(\.openURL) private var openURL
    @Environment(ExtensionProfile.self) private var profile
    @Environment(CommandClient.self) private var commandClient
    @Environment(ProfileStore.self) private var profileStore
    @Environment(RuntimeSettings.self) private var settings
    @AppStorage(DashboardLatencyView.visibilityKey) private var showWebsiteLatency = true

    @State private var connectError: String?
    @State private var isStarting: Bool = false

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(spacing: ProxyCatUI.pageSpacing) {
                statusCard
                trafficGrid
                bottomCard
                if showWebsiteLatency {
                    DashboardLatencyView(
                        isConnected: profile.isConnected,
                        isNetworkTransitioning: isConnectionBusy
                    )
                }
            }
            .proxyCatPage()
            #if os(macOS)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            #endif
        }
        .background(ProxyCatUI.pageBackground.ignoresSafeArea())
        .navigationTitle("ProxyCat")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .proxyCatTrailing) {
                NavigationLink {
                    NetworkDiagnosticsView()
                } label: {
                    Label("Network Diagnostics", systemImage: "waveform.path.ecg")
                }
                .accessibilityIdentifier("dashboard.diagnostics")
            }
        }
        #endif
        .errorAlert($connectError, title: "Cannot connect", hapticFeedback: true)
    }

    // MARK: - Status

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                StatusDot(color: statusColor, pulsing: profile.status == .connecting)
                Text(profile.statusDescription)
                    .font(.title3.weight(.semibold))
                Spacer()
                profilePill
            }

            Button(action: toggle) {
                HStack(spacing: 6) {
                    if isConnectionBusy {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                    } else {
                        Image(systemName: profile.isConnected ? "stop.fill" : "play.fill")
                    }
                    Text(toggleButtonLabel)
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .tint(profile.isConnected ? .red : .accentColor)
            .disabled(!AppConfiguration.supportsVPN || isConnectionBusy
                || (!profile.isConnected && profileStore.active == nil))
            .accessibilityLabel(Text(toggleButtonLabel))
            .accessibilityIdentifier("dashboard.connect")

            if !AppConfiguration.supportsVPN {
                Text("VPN requires a signed build with Network Extension provisioning.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            webUIRow.accessibilityIdentifier("dashboard.webUI")
            proxiesRow.accessibilityIdentifier("dashboard.proxies")
        }
        .proxyCatCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("dashboard.status")
    }

    @ViewBuilder
    private var webUIRow: some View {
        let enabled = profile.isConnected && commandClient.isConnected && !settings.disableExternalController
        Button {
            Task {
                do {
                    let response = try await commandClient.sendControllerRequest(
                        .init(method: "GET", path: "/proxycat/web-url"), timeout: 3
                    )
                    guard response.isSuccess,
                          let url = try? JSONDecoder().decode(URL.self, from: response.body),
                          url.scheme == "http", url.host == "127.0.0.1",
                          url.port == AppConfiguration.webControllerPort
                    else { throw ControllerIPCError.notConnected }
                    openURL(url)
                } catch {
                    connectError = error.localizedDescription
                }
            }
        } label: {
            ProxyCatActionRow(title: "Open Web UI", systemImage: "safari", trailingImage: "arrow.up.right", isEnabled: enabled)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    @ViewBuilder
    private var proxiesRow: some View {
        let row = ProxyCatActionRow(
            title: "Proxies", systemImage: "globe.asia.australia", isEnabled: profile.isConnected
        )
        if profile.isConnected {
            NavigationLink {
                ProxiesView(transport: commandClient)
            } label: {
                row
            }
            #if os(macOS)
            .buttonStyle(.plain)
            #endif
        } else {
            row
        }
    }

    private var profilePill: some View {
        let active = profileStore.active
        return ProxyCatBadge(
            text: active?.name ?? String(localized: "No profile", bundle: .main),
            tint: active == nil ? .gray : .accentColor,
            systemImage: "doc.text",
            font: .caption.weight(.medium),
            horizontalPadding: 10,
            verticalPadding: 5
        )
        .lineLimit(active == nil ? nil : 1)
    }

    private var statusColor: Color {
        switch profile.status {
        case .connected: return .green
        case .connecting, .reasserting: return .orange
        case .disconnecting: return .yellow
        case .disconnected, .invalid: return .gray
        @unknown default: return .gray
        }
    }

    private var tunnelIsTransitioning: Bool {
        switch profile.status {
        case .connecting, .disconnecting, .reasserting: true
        default: false
        }
    }

    private var isConnectionBusy: Bool { isStarting || tunnelIsTransitioning }

    private var toggleButtonLabel: String {
        if tunnelIsTransitioning { return profile.statusDescription }
        if isStarting { return String(localized: "Connecting") }
        return profile.isConnected ? String(localized: "Disconnect") : String(localized: "Connect")
    }

    // MARK: - Traffic

    private var trafficGrid: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                trafficCards
            }
            VStack(spacing: 12) {
                trafficCards
            }
        }
        .accessibilityIdentifier("dashboard.traffic")
    }

    @ViewBuilder
    private var trafficCards: some View {
        TrafficCard(
            title: "Upload",
            symbol: "arrow.up.circle.fill",
            color: .blue,
            rate: commandClient.traffic.up,
            total: commandClient.traffic.upTotal,
            live: profile.isConnected
        )
        TrafficCard(
            title: "Download",
            symbol: "arrow.down.circle.fill",
            color: .green,
            rate: commandClient.traffic.down,
            total: commandClient.traffic.downTotal,
            live: profile.isConnected
        )
    }

    // MARK: - Memory + connections

    private var bottomCard: some View {
        HStack(spacing: 12) {
            MemoryBar(memory: commandClient.memory, live: profile.isConnected)
            Divider().frame(height: 36)
            connectionsCell.accessibilityIdentifier("dashboard.connections")
        }
        .proxyCatCard()
        .accessibilityIdentifier("dashboard.memory")
    }

    @ViewBuilder
    private var connectionsCell: some View {
        let label = connectionsLabel(isInteractive: profile.isConnected)
        if profile.isConnected {
            NavigationLink {
                ConnectionsView(transport: commandClient)
            } label: {
                label
            }
            .buttonStyle(.plain)
        } else {
            label
        }
    }

    private func connectionsLabel(isInteractive: Bool) -> some View {
        HStack(spacing: 4) {
            VStack(spacing: 2) {
                Text("\(commandClient.traffic.connections)")
                    .font(.title3.monospacedDigit().weight(.semibold))
                    .foregroundStyle(isInteractive ? Color.primary : Color.secondary)
                Text("active")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .opacity(isInteractive ? 1 : 0.35)
        }
        .frame(width: 72)
        .opacity(isInteractive ? 1 : 0.48)
        .contentShape(Rectangle())
    }

    // MARK: - Actions

    private func toggle() {
        if isConnectionBusy { return }
        if profile.isConnected {
            HapticFeedback.impact.play()
            profile.stop()
            return
        }
        guard profileStore.active != nil else {
            connectError = String(localized: "Pick a profile first.")
            return
        }
        isStarting = true
        HapticFeedback.impact.play()
        Task {
            defer { isStarting = false }
            do {
                try await profile.start()
            } catch is CancellationError {
                return
            } catch {
                connectError = error.localizedDescription
            }
        }
    }
}
