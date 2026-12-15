import Library
import SwiftUI
#if os(iOS)
import UIKit
#endif

public struct MainView: View {
    @State private var environment: ExtensionEnvironment
    @State private var selection: Tab = .dashboard
    @State private var importError: String?
    @State private var isBootstrapped = false
    @Environment(\.scenePhase) private var scenePhase

    public init(environment: ExtensionEnvironment = ExtensionEnvironment()) {
        _environment = State(initialValue: environment)
    }

    public var body: some View {
        @Bindable var bindableEnvironment = environment
        @Bindable var inbox = ScriptNotificationInbox.shared
        let pendingTap = isBootstrapped && environment.commandClient.isConnected ? inbox.pending.first : nil
        return content
            .modifier(ProxyCatEnvironment(environment: environment))
            .sheet(item: $inbox.detail) { ScriptNotificationView(tap: $0) }
            .task(id: pendingTap) {
                guard let pendingTap, inbox.take(pendingTap) else { return }
                try? await environment.commandClient.handleNotificationTap(pendingTap)
            }
            .task {
                environment.commandClient.setAppActive(scenePhase == .active)
                #if os(macOS)
                environment.webConfig.setAppActive(true)
                #else
                environment.webConfig.setAppActive(scenePhase == .active)
                #endif
                await environment.bootstrap()
                ICloudBackupStore.shared.startAutoSync()
                #if os(iOS)
                UIApplication.shared.isIdleTimerDisabled = environment.webConfig.state.isRunning
                #endif
                isBootstrapped = true
            }
            .task(id: shouldAutomaticallyUpdateProfiles) {
                guard shouldAutomaticallyUpdateProfiles else { return }
                await ProfileStore.shared.runAutomaticUpdates()
            }
            .task(id: isBootstrapped && scenePhase == .active) {
                guard isBootstrapped, scenePhase == .active else { return }
                await ModuleStore.shared.refreshDueRemoteModules()
            }
            #if os(iOS)
            .onChange(of: environment.webConfig.state) { _, state in
                UIApplication.shared.isIdleTimerDisabled = state.isRunning
            }
            #endif
            .onOpenURL { url in
                Task { await handleIncomingFile(url) }
            }
            .onChange(of: scenePhase) { _, phase in
                environment.commandClient.setAppActive(phase == .active)
                #if os(iOS)
                environment.webConfig.setAppActive(phase == .active)
                #endif
                if phase == .active {
                    ICloudBackupStore.shared.startAutoSync()
                } else {
                    DailyUsageStore.shared.flushNow()
                }
            }
            .errorAlert($importError, title: "Import failed", hapticFeedback: true)
            .errorAlert($bindableEnvironment.reloadError, title: "Reload failed")
    }

    private var shouldAutomaticallyUpdateProfiles: Bool {
        isBootstrapped && scenePhase == .active && HostSettingsStore.shared.automaticallyUpdatesProfiles
    }

    private var content: some View {
        #if os(macOS)
        NavigationSplitView {
            List(selection: Binding<Tab?>(
                get: { selection },
                set: { if let tab = $0 { selection = tab } }
            )) {
                tabLabel(.dashboard).tag(Tab.dashboard)
                tabLabel(.profiles).tag(Tab.profiles)
                tabLabel(.logs).tag(Tab.logs)
                tabLabel(.statistics).tag(Tab.statistics)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 185, max: 230)
        } detail: {
            NavigationStack {
                switch selection {
                case .dashboard: DashboardView()
                case .profiles: ProfileListView()
                case .logs: LogView()
                case .statistics: StatisticsView()
                }
            }
            .id(selection)
        }
        #else
        TabView(selection: $selection) {
            NavigationStack {
                DashboardView()
            }
            .tabItem { tabLabel(.dashboard) }
            .tag(Tab.dashboard)
            .accessibilityIdentifier("screen.dashboard")

            NavigationStack {
                ProfileListView()
            }
            .tabItem { tabLabel(.profiles) }
            .tag(Tab.profiles)
            .accessibilityIdentifier("screen.profiles")

            NavigationStack {
                LogView()
            }
            .tabItem { tabLabel(.logs) }
            .tag(Tab.logs)
            .accessibilityIdentifier("screen.logs")

            NavigationStack {
                SettingsView()
            }
            .tabItem { tabLabel(.settings) }
            .tag(Tab.settings)
            .accessibilityIdentifier("screen.settings")
        }
        #endif
    }

    /// Imports a YAML file delivered by the system (Share sheet, Open With,
    /// AirDrop, etc.) and switches to the Profiles tab on success. Errors
    /// surface in the alert and leave the current tab untouched so the
    /// user is not yanked away from where they were.
    @MainActor
    private func handleIncomingFile(_ url: URL) async {
        do {
            _ = try await ProfileStore.shared.importYAML(from: url)
            HapticFeedback.success.play()
            selection = .profiles
        } catch {
            importError = error.localizedDescription
        }
    }

    @ViewBuilder
    private func tabLabel(_ tab: Tab) -> some View {
        Label(tab.title, systemImage: tab.systemImage)
            .accessibilityIdentifier(tab.accessibilityID)
    }

    enum Tab: Hashable {
        case dashboard
        case profiles
        case logs
        #if os(macOS)
        case statistics
        #else
        case settings
        #endif

        var title: LocalizedStringKey {
            switch self {
            case .dashboard: return "Dashboard"
            case .profiles: return "Profiles"
            case .logs: return "Logs"
            #if os(macOS)
            case .statistics: return "Statistics"
            #else
            case .settings: return "Settings"
            #endif
            }
        }

        var systemImage: String {
            switch self {
            case .dashboard: return "speedometer"
            case .profiles: return "doc.text"
            case .logs: return "text.alignleft"
            #if os(macOS)
            case .statistics: return "chart.bar.xaxis"
            #else
            case .settings: return "gearshape"
            #endif
            }
        }

        var accessibilityID: String {
            switch self {
            case .dashboard: return "tab.dashboard"
            case .profiles: return "tab.profiles"
            case .logs: return "tab.logs"
            #if os(macOS)
            case .statistics: return "tab.statistics"
            #else
            case .settings: return "tab.settings"
            #endif
            }
        }
    }
}

public struct ProxyCatEnvironment: ViewModifier {
    private let environment: ExtensionEnvironment
    @AppStorage(ThemeColor.storageKey) private var themeColor = ThemeColor.system

    public init(environment: ExtensionEnvironment) {
        self.environment = environment
    }

    public func body(content: Content) -> some View {
        content
            .environment(environment)
            .environment(environment.profile)
            .environment(environment.commandClient)
            .environment(ProfileStore.shared)
            .environment(RuntimeSettings.shared)
            .environment(HostSettingsStore.shared)
            #if os(macOS)
            .environment(LoginItemController.shared)
            #endif
            .environment(DailyUsageStore.shared)
            .environment(ICloudBackupStore.shared)
            // Custom highlights read Color.accentColor, while native controls use tint.
            .accentColor(themeColor.color)
            .tint(themeColor.color)
    }
}
