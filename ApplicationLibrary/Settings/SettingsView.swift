import Library
import SwiftUI

public struct SettingsView: View {
    @Environment(\.self) private var colorEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RuntimeSettings.self) private var settings
    @Environment(HostSettingsStore.self) private var hostSettings
    @AppStorage(ProfileTip.visibilityKey) private var showProfileTips = true
    @AppStorage(ThemeColor.storageKey) private var themeColor = ThemeColor.system
    @AppStorage(DashboardLatencyView.visibilityKey) private var showWebsiteLatency = true
    #if os(macOS)
    @Environment(LoginItemController.self) private var loginItems
    #endif

    public init() {}

    public var body: some View {
        @Bindable var settings = settings
        @Bindable var hostSettings = hostSettings
        return Form {
            Section {
                ProxyCatNavigationRow(
                    title: "Auto Connect",
                    systemImage: "wifi.circle",
                    tint: .blue,
                    accessibilityID: "settings.autoConnect"
                ) {
                    AutoConnectSettingsView()
                }
                Toggle(isOn: $showProfileTips) {
                    settingsRowLabel(
                        title: "Show Profile Tips",
                        systemImage: "lightbulb",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("settings.showProfileTips")
                Toggle(isOn: $settings.enableAutoLatencyTest) {
                    settingsRowLabel(
                        title: "Auto Latency Test",
                        systemImage: "stopwatch",
                        tint: .green
                    )
                }
                .accessibilityIdentifier("settings.autoLatencyTest")
                Toggle(isOn: $showWebsiteLatency) {
                    settingsRowLabel(
                        title: "Website Latency Test",
                        systemImage: "globe",
                        tint: .cyan
                    )
                }
                .accessibilityIdentifier("settings.websiteLatencyTest")
                #if os(macOS)
                Toggle(isOn: launchAtLoginBinding) {
                    settingsRowLabel(
                        title: "Launch at Login",
                        systemImage: "power",
                        tint: .purple
                    )
                }
                .accessibilityIdentifier("settings.launchAtLogin")
                #endif
            } header: {
                Text("General")
            } footer: {
                Text("Auto Latency Test lets mihomo test node latency automatically at startup and on the intervals your profile configures. When off, only manual tests from the Proxies page run, and the choice applies immediately while connected. Website Latency Test shows or hides the latency card at the bottom of the dashboard, which periodically measures website latency. When off, the card is hidden and no measurements run.")
                #if os(macOS)
                Text("Launch at Login registers ProxyCat with the system so it starts when you log in to your Mac. The registration lives in this Mac's login items database and is not synced by iCloud Backup.")
                if loginItems.state == .requiresApproval {
                    Text("macOS is waiting for approval. Open System Settings → General → Login Items and turn ProxyCat on.")
                }
                #endif
            }

            Section("Appearance") {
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

            Section {
                Toggle(isOn: $hostSettings.automaticallyUpdatesProfiles) {
                    settingsRowLabel(
                        title: "Automatic Updates",
                        systemImage: "arrow.clockwise.circle",
                        tint: .blue
                    )
                }
                .accessibilityIdentifier("settings.automaticProfileUpdates")
            } header: {
                Text("Profiles")
            } footer: {
                Text("While ProxyCat is in the foreground, eligible URL profiles update 24 hours or more after they were last saved.")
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

            Section {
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
                Picker(selection: $hostSettings.logRetention) {
                    Text("Forever").tag(LogRetention.keepAll)
                    Text("Keep last 10 sessions").tag(LogRetention.last10)
                    Text("Keep last 50 sessions").tag(LogRetention.last50)
                    Text("Keep last 100 sessions").tag(LogRetention.last100)
                } label: {
                    settingsRowLabel(
                        title: "Retention",
                        systemImage: "archivebox.fill",
                        tint: .teal
                    )
                }
            } header: {
                Text("Data & Storage")
            } footer: {
                Text("Caps how many tunnel sessions are kept under Saved Logs. The current session is always preserved. Older files are removed when this setting changes, when the app foregrounds, and when the Saved Logs list is opened.")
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

            Section {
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
                    title: "Advanced",
                    systemImage: "wrench.and.screwdriver",
                    tint: .gray,
                    accessibilityID: "settings.advanced"
                ) {
                    AdvancedSettingsView()
                }
                #if os(iOS)
                // Developer-facing opt-in; grouped with the other advanced
                // tooling rather than floating as an unnamed section.
                Toggle(isOn: $settings.enableLocalDevVPNLoopback) {
                    settingsRowLabel(
                        title: "LocalDevVPN Loopback",
                        systemImage: "arrow.trianglehead.2.clockwise.rotate.90",
                        tint: .blue
                    )
                }
                .accessibilityIdentifier("settings.localDevVPNLoopback")
                #endif
            } header: {
                Text("Advanced")
            } footer: {
                #if os(iOS)
                Text("Routes 10.7.0.1 to this device for local development tools such as SideStore. Leave this off if your network uses that address. Reconnect the VPN for changes to take effect.")
                #else
                EmptyView()
                #endif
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

    private var selectedColor: Binding<Color> {
        Binding {
            themeColor.color ?? .accentColor
        } set: { color in
            if let selection = ThemeColor(resolved: color.resolve(in: colorEnvironment)) {
                themeColor = selection
            }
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
}

private enum SettingsLinks {
    static let proxyCat = URL(string: "https://github.com/MMitsuha/proxycat")
    static let mihomo = URL(string: "https://github.com/MMitsuha/mihomo")
    static let telegram = URL(string: "https://t.me/+DkPSLsB8l6U0ZTU1")
}
