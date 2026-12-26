#if os(macOS)
import AppKit
import Library
import NetworkExtension
import SwiftUI

struct VPNMenu: View {
    let environment: ExtensionEnvironment
    let history: VPNMenuHistory

    private var profile: ExtensionProfile { environment.profile }
    private var profiles: ProfileStore { .shared }
    private var isLive: Bool { profile.isConnected && environment.commandClient.isConnected }

    @Environment(\.openWindow) private var openWindow
    @AppStorage(VPNMenuBarLabel.showRatesKey) private var showRates = false
    @State private var isStarting = false
    @State private var isUpdating = false
    @State private var isFlushing = false
    @State private var pendingRevision: Int?
    @State private var reloadFailed = false
    @State private var feedback: String?

    private var isApplying: Bool { isLive && pendingRevision == environment.configurationRevision }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                header
                VPNMenuTraffic(environment: environment)
                Toggle("Show rates in menu bar", isOn: $showRates)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("vpnMenu.showRates")
                if !AppConfiguration.supportsVPN {
                    Text("VPN requires a signed build with Network Extension provisioning.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if profile.isConnected {
                    Divider()
                    proxyControls
                }
                quickActions
                if let feedback {
                    HStack {
                        Text(feedback)
                            .font(.callout)
                            .lineLimit(3)
                            .help(feedback)
                        Spacer(minLength: 0)
                        Button("Close", systemImage: "xmark.circle.fill") { self.feedback = nil }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()
            HStack(spacing: 8) {
                connectionButton
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                    .accessibilityIdentifier("vpnMenu.connect")
                Button(action: showMainWindow) {
                    Label("Show ProxyCat", systemImage: "macwindow")
                        .frame(minWidth: 18, minHeight: 18)
                }
                .keyboardShortcut("1")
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
        .frame(width: 366)
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.activeContentDidChange)) { _ in
            if profile.isConnected {
                pendingRevision = environment.configurationRevision
                reloadFailed = false
                if !isUpdating { feedback = nil }
            }
        }
        .onChange(of: environment.reloadError) { _, error in
            if error != nil, isApplying { reloadFailed = true }
        }
        .onChange(of: environment.configurationRevision) { _, _ in
            if pendingRevision != nil {
                pendingRevision = nil
                if !isUpdating && feedback == nil {
                    feedback = String(localized: "Profile applied to the running VPN.")
                }
            }
        }
        .onChange(of: profile.isConnected) { _, _ in
            pendingRevision = nil
            feedback = nil
        }
        .onDisappear {
            // The main window can consume a reload error while the menu is closed.
            // On the next open compare the actual tunnel profile with the selection.
            pendingRevision = nil
            feedback = nil
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .frame(width: 42, height: 42)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Menu {
                    ForEach(profiles.profiles) { item in
                        Button {
                            do { try profiles.setActive(item) }
                            catch { feedback = error.localizedDescription }
                        } label: {
                            if item.id == profiles.activeProfileID {
                                Label(item.name.vpnMenuTitle, systemImage: "checkmark")
                            } else {
                                Text(item.name.vpnMenuTitle)
                            }
                        }
                    }
                } label: {
                    Text(profiles.active?.name ?? String(localized: "No profile"))
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .menuStyle(.borderlessButton)
                .disabled(profiles.profiles.isEmpty || (isApplying && !reloadFailed))
                .help("Active Profile")
                .accessibilityIdentifier("vpnMenu.profile")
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

    @ViewBuilder
    private var proxyControls: some View {
        if isApplying && reloadFailed {
            Text("Profile selected, but the tunnel could not reload. Reapply or reconnect the VPN.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if !isLive || isApplying {
            HStack {
                ProgressView().controlSize(.small)
                Text(isApplying ? "Profile selected. Tunnel reload pending." : "Waiting for the VPN…")
                    .foregroundStyle(.secondary)
            }
        } else if let applied = environment.appliedProfileID, applied != profiles.activeProfileID {
            Text("The VPN is using a different profile. Reload or reconnect to apply your selection.")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            VPNMenuProxies(environment: environment, history: history)
        }
    }

    private var quickActions: some View {
        HStack(spacing: 8) {
            quickActionButton(
                title: "Reload", systemImage: "arrow.clockwise",
                help: "Reload profile", isBusy: false,
                disabled: !isLive || profiles.active == nil || (isApplying && !reloadFailed),
                accessibilityID: "vpnMenu.reload",
                labelFromHelp: false
            ) {
                pendingRevision = environment.configurationRevision
                reloadFailed = false
                feedback = nil
                Task { await environment.reloadSelection() }
            }
            .keyboardShortcut("r")
            quickActionButton(
                title: "Update all", systemImage: "arrow.down.circle",
                help: "Refresh Remote Profiles", isBusy: isUpdating,
                disabled: isUpdating || !profiles.profiles.contains { $0.remoteURL != nil },
                accessibilityID: "vpnMenu.update"
            ) {
                Task { await updateSubscriptions() }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            quickActionButton(
                title: "Flush DNS", systemImage: "wind",
                help: "Flush DNS cache", isBusy: isFlushing,
                disabled: !isLive || isFlushing,
                accessibilityID: "vpnMenu.dns"
            ) {
                Task { await flushDNS() }
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.8)
        .controlSize(.small)
    }

    private func quickActionButton(
        title: LocalizedStringKey,
        systemImage: String,
        help: LocalizedStringKey,
        isBusy: Bool,
        disabled: Bool,
        accessibilityID: String,
        labelFromHelp: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            if isBusy {
                ProgressView().controlSize(.mini).frame(maxWidth: .infinity)
            } else {
                Label(title, systemImage: systemImage).frame(maxWidth: .infinity)
            }
        }
        .help(help)
        .accessibilityLabel(Text(labelFromHelp ? help : title))
        .disabled(disabled)
        .accessibilityIdentifier(accessibilityID)
    }

    private func updateSubscriptions() async {
        guard !isUpdating else { return }
        isUpdating = true
        defer { isUpdating = false }
        var failed = false
        for item in profiles.profiles where item.remoteURL != nil {
            guard !Task.isCancelled else { return }
            guard profiles.profiles.contains(item) else {
                failed = true
                continue
            }
            do { try await profiles.refreshRemote(item) }
            catch { failed = true }
        }
        // Network errors can contain subscription URLs and credentials.
        feedback = failed ? String(localized: "Some subscriptions could not be updated.")
                          : String(localized: "Subscriptions updated.")
    }

    private func flushDNS() async {
        guard isLive, !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }
        do {
            try await MihomoController(transport: environment.commandClient).flushDNSCache()
            feedback = String(localized: "DNS cache cleared.")
        } catch {
            feedback = String(localized: "Could not clear the DNS cache.")
        }
    }

    private var statusColor: Color {
        switch profile.status {
        case .connected: .green
        case .connecting, .reasserting, .disconnecting: .orange
        default: .gray
        }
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
            .disabled(!AppConfiguration.supportsVPN || isStarting || profiles.active == nil)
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

// Keep per-second observations confined to this small part of the panel.
private struct VPNMenuTraffic: View {
    let environment: ExtensionEnvironment

    var body: some View {
        let connected = environment.profile.isConnected
        let traffic = connected && environment.commandClient.isConnected ? environment.commandClient.traffic : nil
        HStack(spacing: 12) {
            rate("Download", icon: "arrow.down", color: .blue, bytes: traffic?.down)
            rate("Upload", icon: "arrow.up", color: .orange, bytes: traffic?.up)
        }
        HStack(spacing: 12) {
            detail("Virtual IPv4 address", icon: "globe", value: connected ? AppConfiguration.tunnelIPv4CIDR : "—")
            detail("Active connections", icon: "point.3.connected.trianglepath.dotted", value: traffic?.connections.formatted() ?? "—")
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
}

extension String {
    var vpnMenuTitle: String {
        count <= 30 ? self : String(prefix(15)) + "…" + String(suffix(14))
    }
}
#endif
