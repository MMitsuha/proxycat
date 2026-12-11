import Library
import SwiftUI

public struct SettingsView: View {
    @Environment(RuntimeSettings.self) private var settings
    #if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(LoginItemController.self) private var loginItems
    #endif

    public init() {}

    public var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                ProxyCatNavigationRow(
                    title: "Appearance",
                    systemImage: "paintpalette",
                    tint: .accentColor,
                    accessibilityID: "settings.appearance"
                ) {
                    AppearanceSettingsView()
                }
                ProxyCatNavigationRow(
                    title: "Profiles",
                    systemImage: "doc.on.doc",
                    tint: .orange,
                    accessibilityID: "settings.profiles"
                ) {
                    ProfilePreferencesView()
                }
                ProxyCatNavigationRow(
                    title: "Auto Connect",
                    systemImage: "wifi.circle",
                    tint: .blue,
                    accessibilityID: "settings.autoConnect"
                ) {
                    AutoConnectSettingsView()
                }
                ProxyCatNavigationRow(
                    title: "Latency Test",
                    systemImage: "stopwatch",
                    tint: .green,
                    accessibilityID: "settings.latency"
                ) {
                    LatencySettingsView()
                }
                #if os(macOS)
                Toggle(isOn: launchAtLoginBinding) {
                    settingsRowLabel(
                        title: "Launch at Login",
                        systemImage: "power",
                        tint: .purple
                    )
                }
                .help("Launch at Login registers ProxyCat with the system so it starts when you log in to your Mac. The registration lives in this Mac's login items database and is not synced by iCloud Backup.")
                .accessibilityIdentifier("settings.launchAtLogin")
                #endif
            } header: {
                Text("General")
            } footer: {
                #if os(macOS)
                if loginItems.state == .requiresApproval {
                    Text("macOS is waiting for approval. Open System Settings → General → Login Items and turn ProxyCat on.")
                }
                #endif
            }

            Section {
                ProxyCatNavigationRow(
                    title: "Web Editor",
                    systemImage: "network",
                    tint: .cyan,
                    accessibilityID: "settings.webEditor"
                ) {
                    WebEditorSettingsView()
                }
                Toggle(isOn: $settings.disableExternalController) {
                    settingsRowLabel(
                        title: "Disable Web Controller",
                        systemImage: "hand.raised.fill",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("settings.disableExternalController")
            } header: {
                Text("Web UI")
            } footer: {
                Text("Stops mihomo's HTTP controller and bundled Web UI from binding. The host app continues to work via its private connection. Applies immediately while connected.")
            }

            Section("Data & Storage") {
                ProxyCatNavigationRow(
                    title: "iCloud Backup",
                    systemImage: "icloud",
                    tint: .blue,
                    accessibilityID: "settings.iCloud"
                ) {
                    ICloudBackupSettingsView()
                }
                ProxyCatNavigationRow(
                    title: "Storage",
                    systemImage: "internaldrive",
                    tint: .indigo,
                    accessibilityID: "settings.storage"
                ) {
                    StorageSettingsView()
                }
                #if os(iOS)
                ProxyCatNavigationRow(
                    title: "Statistics",
                    systemImage: "chart.bar.xaxis",
                    tint: .blue,
                    accessibilityID: "settings.statistics"
                ) {
                    StatisticsView()
                }
                #endif
            }

            Section("Advanced") {
                ProxyCatNavigationRow(
                    title: "MITM Certificate",
                    systemImage: "shield.lefthalf.filled",
                    tint: .green,
                    accessibilityID: "settings.mitmCertificate"
                ) {
                    MitmCertificateSettingsView()
                }
                ProxyCatNavigationRow(
                    title: "Script Jobs",
                    systemImage: "terminal",
                    tint: .indigo,
                    accessibilityID: "settings.scriptJobs"
                ) {
                    ScriptJobsView()
                }
                ProxyCatNavigationRow(
                    title: "Diagnostics",
                    systemImage: "wrench.and.screwdriver",
                    tint: .gray,
                    accessibilityID: "settings.advanced"
                ) {
                    AdvancedSettingsView()
                }
            }

            Section("About") {
                LabeledContent("App Version") {
                    Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                }
                if let proxyCatURL = SettingsLinks.proxyCat {
                    Link(destination: proxyCatURL) {
                        Label("ProxyCat on GitHub", systemImage: "link")
                    }
                }
                if let mihomoURL = SettingsLinks.mihomo {
                    Link(destination: mihomoURL) {
                        Label("mihomo on GitHub", systemImage: "link")
                    }
                }
                if let telegramURL = SettingsLinks.telegram {
                    Link(destination: telegramURL) {
                        Label("Telegram", systemImage: "link")
                    }
                }
            }
        }
        .proxyCatForm()
        .navigationTitle("Settings")
        .accessibilityIdentifier("screen.settings.root")
        #if os(macOS)
        .onAppear { loginItems.refresh() }
        .onChange(of: scenePhase) { _, phase in
            // The user can flip the login item in System Settings
            // while the Settings window stays open; re-read the
            // registration when the window regains focus.
            guard phase == .active else { return }
            loginItems.refresh()
        }
        .errorAlert(loginItemErrorBinding, title: "Launch at Login")
        #endif
    }

    #if os(macOS)
    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginItems.state != .disabled },
            set: { loginItems.setEnabled($0) }
        )
    }

    private var loginItemErrorBinding: Binding<String?> {
        Binding(
            get: { loginItems.lastError },
            set: { if $0 == nil { loginItems.clearError() } }
        )
    }
    #endif
}

private struct AppearanceSettingsView: View {
    @Environment(\.self) private var colorEnvironment
    @AppStorage(ThemeColor.storageKey) private var themeColor = ThemeColor.system
    #if os(iOS)
    @Environment(RuntimeSettings.self) private var settings
    #endif

    var body: some View {
        #if os(iOS)
        @Bindable var settings = settings
        #endif
        return Form {
            Section {
                ColorPicker(selection: selectedColor, supportsOpacity: false) {
                    settingsRowLabel(title: "Theme Color", systemImage: "paintpalette", tint: .accentColor)
                }
                .accessibilityIdentifier("settings.themeColor")

                Button("Restore Default Color") {
                    themeColor = .system
                }
                .disabled(themeColor.color == nil)
                .accessibilityIdentifier("settings.resetThemeColor")
            }

            #if os(iOS)
            Section {
                Toggle(isOn: $settings.hideVPNIcon) {
                    settingsRowLabel(
                        title: "Hide VPN Icon",
                        systemImage: "eye.slash",
                        tint: .indigo
                    )
                }
                .accessibilityIdentifier("settings.hideVPNIcon")
            } header: {
                Text("Status Bar")
            } footer: {
                Text("Hides the status bar VPN badge by excluding 0.0.0.0/31 and ::/127 from the tunnel; proxying is unaffected. The badge may reappear after an iOS update. Applies after reconnecting.")
            }
            #endif
        }
        .proxyCatForm()
        .navigationTitle("Appearance")
    }

    private var selectedColor: Binding<Color> {
        Binding {
            themeColor.color ?? .accentColor
        } set: { color in
            if let selection = ThemeColor(resolved: color.resolve(in: colorEnvironment)) {
                themeColor = selection
            }
        }
    }
}

private struct ProfilePreferencesView: View {
    @Environment(HostSettingsStore.self) private var hostSettings
    @AppStorage(ProfileTip.visibilityKey) private var showProfileTips = true

    var body: some View {
        @Bindable var hostSettings = hostSettings
        return Form {
            Section {
                Toggle(isOn: $showProfileTips) {
                    settingsRowLabel(
                        title: "Show Profile Tips",
                        systemImage: "lightbulb",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("settings.showProfileTips")
                Toggle(isOn: $hostSettings.automaticallyUpdatesProfiles) {
                    settingsRowLabel(
                        title: "Automatic Updates",
                        systemImage: "arrow.clockwise.circle",
                        tint: .blue
                    )
                }
                .accessibilityIdentifier("settings.automaticProfileUpdates")
            } footer: {
                Text("While ProxyCat is in the foreground, eligible URL profiles update 24 hours or more after they were last saved.")
            }
        }
        .proxyCatForm()
        .navigationTitle("Profiles")
    }
}

private struct LatencySettingsView: View {
    @Environment(RuntimeSettings.self) private var settings
    @AppStorage(DashboardLatencyView.visibilityKey) private var showWebsiteLatency = true

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Toggle(isOn: $settings.enableAutoLatencyTest) {
                    settingsRowLabel(
                        title: "Auto Latency Test",
                        systemImage: "stopwatch",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("settings.autoLatencyTest")
            } footer: {
                Text("Test nodes at startup and at the interval set by the profile. Turn this off for manual testing in Proxies. Changes apply immediately.")
            }

            Section {
                Toggle(isOn: $showWebsiteLatency) {
                    settingsRowLabel(
                        title: "Website Latency Test",
                        systemImage: "globe",
                        tint: .cyan
                    )
                }
                .accessibilityIdentifier("settings.websiteLatencyTest")
            } footer: {
                Text("Show the latency card on the dashboard and periodically test websites while it is visible.")
            }
        }
        .proxyCatForm()
        .navigationTitle("Latency Test")
    }
}

private func settingsRowLabel(
    title: LocalizedStringKey,
    systemImage: String,
    tint: Color
) -> some View {
    HStack(spacing: 12) {
        ProxyCatIconTile(systemImage: systemImage, tint: tint)
        Text(title)
    }
}

private enum SettingsLinks {
    static let proxyCat = URL(string: "https://github.com/MMitsuha/proxycat")
    static let mihomo = URL(string: "https://github.com/MMitsuha/mihomo")
    static let telegram = URL(string: "https://t.me/+DkPSLsB8l6U0ZTU1")
}
