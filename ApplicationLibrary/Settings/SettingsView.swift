import Library
import SwiftUI

public struct SettingsView: View {
    @Environment(RuntimeSettings.self) private var settings
    #if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @Environment(LoginItemController.self) private var loginItems
    #endif

    @Environment(HostSettingsStore.self) private var host
    @State private var searchText = ""

    public init() {}

    public var body: some View {
        let sections = SettingsGroup.filtered(by: searchText)
        return Form {
            ForEach(sections) { section in
                Section {
                    ForEach(section.items, id: \.self) { item in
                        row(item)
                            .accessibilityIdentifier("settings.\(item.rawValue)")
                    }
                } header: {
                    Text(section.title)
                } footer: {
                    if section.items.contains(.disableExternalController) {
                        Text("Stops mihomo's HTTP controller and bundled Web UI from binding. The host app continues to work via its private connection. Applies immediately while connected.")
                    }
                    #if os(macOS)
                    if section.items.contains(.launchAtLogin), loginItems.state == .requiresApproval {
                        Text("macOS is waiting for approval. Open System Settings → General → Login Items and turn ProxyCat on.")
                    }
                    #endif
                }
            }
        }
        .proxyCatForm()
        .proxyCatSectionSpacing(14)
        .overlay {
            if sections.isEmpty { ContentUnavailableView.search(text: searchText) }
        }
        .proxyCatSearchable(text: $searchText, prompt: "Search settings")
        .navigationTitle("Settings")
        .accessibilityIdentifier("screen.settings.root")
        #if os(macOS)
        .onAppear { loginItems.refresh() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            loginItems.refresh()
        }
        .errorAlert(loginItems.lastError, title: "Launch at Login") {
            loginItems.clearError()
        }
        #endif
    }

    @ViewBuilder
    private func row(_ item: SettingsItem) -> some View {
        @Bindable var settings = settings
        switch item {
        case .disableExternalController:
            Toggle(isOn: $settings.disableExternalController) { label(item) }
        #if os(macOS)
        case .launchAtLogin:
            Toggle(isOn: launchAtLoginBinding) { label(item) }
                .help("Launch at Login registers ProxyCat with the system so it starts when you log in to your Mac. The registration lives in this Mac's login items database and is not synced by iCloud Backup.")
        #endif
        case .version:
            label(item)
        case .proxyCat, .mihomo, .telegram:
            if let url = item.link {
                Link(destination: url) { label(item) }
            }
        default:
            NavigationLink {
                destination(item)
            } label: {
                label(item)
            }
        }
    }

    @ViewBuilder
    private func destination(_ item: SettingsItem) -> some View {
        switch item {
        case .appearance: AppearanceSettingsView()
        case .profiles: ProfilePreferencesView()
        case .autoConnect: AutoConnectSettingsView()
        case .latency: LatencySettingsView()
        case .modules: ModuleListView()
        case .mitmCertificate: MitmCertificateSettingsView()
        case .scriptJobs: ScriptJobsView()
        case .webEditor: WebEditorSettingsView()
        case .iCloud: ICloudBackupSettingsView()
        case .storage: StorageSettingsView()
        #if os(iOS)
        case .statistics: StatisticsView()
        #endif
        case .advanced: AdvancedSettingsView()
        default: EmptyView()
        }
    }

    private func label(_ item: SettingsItem) -> some View {
        let style = item.style
        return HStack(spacing: 12) {
            ProxyCatIconTile(systemImage: style.image, tint: style.tint)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(style.title).fixedSize()
                    Spacer(minLength: 0)
                    detail(item).fixedSize()
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(style.title)
                    detail(item)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contentShape(Rectangle())
    }

    private func detail(_ item: SettingsItem) -> some View {
        Group {
            switch item {
            case .appearance:
                Circle().fill(Color.accentColor).frame(width: 16, height: 16).accessibilityHidden(true)
            case .profiles:
                Text(host.automaticallyUpdatesProfiles ? LocalizedStringKey("Automatic Updates") : "Manual Updates")
            case .autoConnect:
                Text(host.autoConnect.enabled ? LocalizedStringKey("On") : "Off")
            case .latency:
                Text(settings.enableAutoLatencyTest ? LocalizedStringKey("Automatic") : "Manual")
            case .modules:
                ModuleCount()
            case .webEditor:
                Text(host.webEditor.isEnabled ? LocalizedStringKey("On") : "Off")
            case .version:
                Text(verbatim: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
            case .proxyCat, .mihomo, .telegram:
                Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).accessibilityHidden(true)
            default:
                EmptyView()
            }
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }

    #if os(macOS)
    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { loginItems.state != .disabled },
            set: { loginItems.setEnabled($0) }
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
                    ProxyCatRowLabel(title: "Theme Color", systemImage: "paintpalette", tint: .accentColor)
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
                    ProxyCatRowLabel(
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
                    ProxyCatRowLabel(
                        title: "Show Profile Tips",
                        systemImage: "lightbulb",
                        tint: .orange
                    )
                }
                .accessibilityIdentifier("settings.showProfileTips")
                Toggle(isOn: $hostSettings.automaticallyUpdatesProfiles) {
                    ProxyCatRowLabel(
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
    @AppStorage(DashboardLatencyView.intervalKey) private var interval = WebsiteLatency.Interval.thirtySeconds

    var body: some View {
        @Bindable var settings = settings
        return Form {
            Section {
                Toggle(isOn: $settings.enableAutoLatencyTest) {
                    ProxyCatRowLabel(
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
                    ProxyCatRowLabel(
                        title: "Website Latency Test",
                        systemImage: "globe",
                        tint: .cyan
                    )
                }
                .accessibilityIdentifier("settings.websiteLatencyTest")
                if showWebsiteLatency {
                    Picker("Website test interval", selection: $interval) {
                        ForEach(WebsiteLatency.Interval.allCases, id: \.self) { choice in
                            Text(verbatim: Duration.seconds(choice.rawValue).formatted(
                                .units(allowed: [.minutes, .seconds], width: .wide)
                            ))
                            .tag(choice)
                        }
                    }
                    .accessibilityIdentifier("settings.websiteLatencyInterval")
                }
            } footer: {
                Text("Test websites automatically while the VPN is connected and the dashboard is visible. You can still run a single test when disconnected.")
            }
        }
        .proxyCatForm()
        .navigationTitle("Latency Test")
    }
}

private struct SettingsGroup: Identifiable {
    let id: String
    let title: LocalizedStringResource
    let items: [SettingsItem]

    static func filtered(by text: String) -> [Self] {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var general: [SettingsItem] = [.appearance, .profiles, .autoConnect, .latency]
        var data: [SettingsItem] = [.iCloud, .storage]
        #if os(macOS)
        general.append(.launchAtLogin)
        #else
        data.append(.statistics)
        #endif
        let groups: [Self] = [
            Self(id: "general", title: "General", items: general),
            Self(id: "modules", title: "Modules & Scripts", items: [.modules, .mitmCertificate, .scriptJobs]),
            Self(id: "web", title: "Web UI", items: [.webEditor, .disableExternalController]),
            Self(id: "data", title: "Data & Storage", items: data),
            Self(id: "about", title: "About", items: [.version, .advanced, .proxyCat, .mihomo, .telegram])
        ]
        guard !query.isEmpty else { return groups }
        return groups.compactMap { group in
            if String(localized: group.title).localizedStandardContains(query) { return group }
            let matches = group.items.filter { $0.matches(query) }
            return matches.isEmpty ? nil : Self(id: group.id, title: group.title, items: matches)
        }
    }
}

private enum SettingsItem: String {
    case appearance, profiles, autoConnect, latency, modules, mitmCertificate, scriptJobs
    case webEditor, disableExternalController, iCloud, storage, advanced, version, proxyCat, mihomo, telegram
    #if os(macOS)
    case launchAtLogin
    #else
    case statistics
    #endif

    var style: (title: LocalizedStringResource, image: String, tint: Color) {
        switch self {
        case .appearance: ("Appearance", "paintpalette.fill", .pink)
        case .profiles: ("Profiles", "doc.on.doc.fill", .orange)
        case .autoConnect: ("Auto Connect", "wifi", .blue)
        case .latency: ("Latency Test", "stopwatch.fill", .green)
        case .modules: ("Modules", "puzzlepiece.extension.fill", .teal)
        case .mitmCertificate: ("MITM Certificate", "checkmark.shield.fill", .green)
        case .scriptJobs: ("Script Jobs", "terminal.fill", .indigo)
        case .webEditor: ("Web Editor", "network", .cyan)
        case .disableExternalController: ("Disable Web Controller", "hand.raised.fill", .orange)
        case .iCloud: ("iCloud Backup", "icloud.fill", .blue)
        case .storage: ("Storage", "internaldrive.fill", .indigo)
        case .advanced: ("Diagnostics", "wrench.and.screwdriver.fill", .gray)
        case .version: ("App Version", "info.circle.fill", .accentColor)
        case .proxyCat: ("ProxyCat on GitHub", "chevron.left.forwardslash.chevron.right", .secondary)
        case .mihomo: ("mihomo on GitHub", "cpu", .secondary)
        case .telegram: ("Telegram", "paperplane.fill", .blue)
        #if os(macOS)
        case .launchAtLogin: ("Launch at Login", "power", .purple)
        #else
        case .statistics: ("Statistics", "chart.bar.fill", .teal)
        #endif
        }
    }

    var link: URL? {
        switch self {
        case .proxyCat: URL(string: "https://github.com/MMitsuha/proxycat")
        case .mihomo: URL(string: "https://github.com/MMitsuha/mihomo")
        case .telegram: URL(string: "https://t.me/+DkPSLsB8l6U0ZTU1")
        default: nil
        }
    }

    func matches(_ query: String) -> Bool {
        var titles = [style.title]
        switch self {
        case .appearance:
            titles.append("Theme Color")
            #if os(iOS)
            titles.append("Hide VPN Icon")
            #endif
        case .profiles: titles += ["Show Profile Tips", "Automatic Updates"]
        case .autoConnect: titles.append("SSID")
        case .latency: titles += ["Auto Latency Test", "Website Latency Test", "Website test interval"]
        case .scriptJobs: titles.append("Allow Script Notifications")
        case .webEditor: titles.append("Port")
        default: break
        }
        return titles.contains { String(localized: $0).localizedStandardContains(query) }
    }
}
