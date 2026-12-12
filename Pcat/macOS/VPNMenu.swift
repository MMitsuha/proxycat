#if os(macOS)
import AppKit
import Library
import NetworkExtension
import SwiftUI

struct VPNMenu: View {
    let profile: ExtensionProfile
    let commandClient: CommandClient

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow
    @State private var isStarting = false

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                header
                HStack(spacing: 12) {
                    rate("Download", icon: "arrow.down", color: .cyan, bytes: traffic?.down)
                    rate("Upload", icon: "arrow.up", color: .orange, bytes: traffic?.up)
                }
                HStack(spacing: 12) {
                    detail("Virtual IPv4 address", icon: "globe", value: profile.isConnected ? AppConfiguration.tunnelIPv4CIDR : "—")
                    detail("Active connections", icon: "point.3.connected.trianglepath.dotted", value: traffic?.connections.formatted() ?? "—")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 16)

            Divider()
            HStack(spacing: 8) {
                connectionButton
                Button(action: showMainWindow) {
                    Label("Show ProxyCat", systemImage: "macwindow")
                        .frame(minWidth: 18, minHeight: 18)
                }
                .help("Show ProxyCat")
                Button { NSApplication.shared.terminate(nil) } label: {
                    Label("Quit ProxyCat", systemImage: "power")
                        .frame(minWidth: 18, minHeight: 18)
                }
                .keyboardShortcut("q")
                .help("Quit ProxyCat")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .buttonBorderShape(.roundedRectangle(radius: 7))
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
        }
        .frame(width: 340)
        .background(colorScheme == .dark ? Color(white: 0.19) : Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 42, height: 42)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(ProfileStore.shared.active?.name ?? String(localized: "No profile"))
                    .font(.headline)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(profile.statusDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            SettingsLink { Label("Settings…", systemImage: "gearshape") }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Settings…")
        }
    }

    private var traffic: TrafficSnapshot? {
        profile.isConnected && commandClient.isConnected ? commandClient.traffic : nil
    }

    private var statusColor: Color {
        switch profile.status {
        case .connected: .green
        case .connecting, .reasserting, .disconnecting: .orange
        default: .gray
        }
    }

    private func rate(_ title: LocalizedStringKey, icon: String, color: Color, bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
            Text(bytes.map(ByteFormatter.rate) ?? "—")
                .font(.title3.weight(.semibold).monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func detail(_ title: LocalizedStringKey, icon: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(title, systemImage: icon)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(value).font(.callout.weight(.semibold).monospacedDigit())
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var connectionButton: some View {
        switch profile.status {
        case .connected, .reasserting:
            actionButton("Disconnect", icon: "stop.fill", tint: .pink) { profile.stop() }
        case .connecting, .disconnecting:
            actionButton(profile.status == .connecting ? "Connecting" : "Disconnecting", icon: "ellipsis", tint: .gray) {}
                .disabled(true)
        default:
            actionButton(isStarting ? "Connecting" : "Connect", icon: "play.fill", tint: .accentColor) {
                isStarting = true
                Task { await connect() }
            }
            .disabled(!AppConfiguration.supportsVPN || isStarting || ProfileStore.shared.active == nil)
        }
    }

    private func actionButton(_ title: LocalizedStringKey, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .labelStyle(.titleAndIcon)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 18)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
    }

    private func connect() async {
        defer { isStarting = false }
        if profile.manager == nil { showMainWindow() }
        do {
            try await profile.start()
        } catch is CancellationError {
            return
        } catch {
            showMainWindow()
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func showMainWindow() {
        openWindow(id: ProxyCatApp.mainWindowID)
        NSApplication.shared.activate()
    }
}
#endif
