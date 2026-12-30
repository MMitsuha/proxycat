import Library
import SwiftUI
#if os(iOS)
import UIKit
#endif

public struct MainView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var environment: ExtensionEnvironment
    @State private var selection: Tab = .dashboard
    @State private var importedModule: SurgeModule?
    @State private var importError: String?
    @State private var isBootstrapped = false

    public init(environment: ExtensionEnvironment = ExtensionEnvironment()) {
        _environment = State(initialValue: environment)
    }

    public var body: some View {
        @Bindable var bindableEnvironment = environment
        return content
            .modifier(ProxyCatEnvironment(environment: environment))
            .task { await bootstrap() }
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
            .sheet(item: $importedModule) { module in
                NavigationStack { ModuleEditorView(module: module, remote: false) }
                    .environment(ProfileStore.shared)
                    .proxyCatSheetFrame(minWidth: 580, idealWidth: 680, minHeight: 460, idealHeight: 620)
            }
            .onOpenURL { url in
                Task { await handleIncomingFile(url) }
            }
            .onChange(of: scenePhase) { _, phase in
                updateActivity(phase)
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
                ForEach(Tab.allCases, id: \.self) { tab in
                    tabLabel(tab).tag(tab)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 160, ideal: 185, max: 230)
        } detail: {
            NavigationStack { destination(selection) }
                .id(selection)
        }
        #else
        TabView(selection: $selection) {
            ForEach(Tab.allCases, id: \.self) { tab in
                NavigationStack { destination(tab) }
                    .tabItem { tabLabel(tab) }
                    .tag(tab)
                    .accessibilityIdentifier("screen.\(tab.rawValue)")
            }
        }
        #endif
    }

    @ViewBuilder
    private func destination(_ tab: Tab) -> some View {
        switch tab {
        case .dashboard: DashboardView()
        case .profiles: ProfileListView()
        case .logs: LogView()
        #if os(macOS)
        case .statistics: StatisticsView()
        case .diagnostics: NetworkDiagnosticsView()
        #else
        case .settings: SettingsView()
        #endif
        }
    }

    private func updateActivity(_ phase: ScenePhase) {
        environment.commandClient.setAppActive(phase == .active)
        #if os(iOS)
        environment.webConfig.setAppActive(phase == .active)
        #endif
    }

    private func bootstrap() async {
        updateActivity(scenePhase)
        #if os(macOS)
        environment.webConfig.setAppActive(true)
        #endif
        await environment.bootstrap()
        ICloudBackupStore.shared.startAutoSync()
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = environment.webConfig.state.isRunning
        #endif
        isBootstrapped = true
    }

    /// Open Surge files as disabled drafts. YAML imports go to Profiles.
    @MainActor
    private func handleIncomingFile(_ url: URL) async {
        do {
            if url.pathExtension.lowercased() == "sgmodule" {
                var module = SurgeModule()
                module.source = try await Task.detached { try SurgeModule.readSource(from: url) }.value
                _ = try await ModuleStore.shared.previewAsync(module)
                importedModule = module
                return
            }
            _ = try await ProfileStore.shared.importYAML(from: url)
            HapticFeedback.success.play()
            selection = .profiles
        } catch {
            importError = error.localizedDescription
        }
    }

    private func tabLabel(_ tab: Tab) -> some View {
        let (title, image) = tab.label
        return Label(title, systemImage: image)
            .accessibilityIdentifier("tab.\(tab.rawValue)")
    }

    private enum Tab: String, CaseIterable {
        case dashboard, profiles, logs
        #if os(macOS)
        case statistics, diagnostics
        #else
        case settings
        #endif

        var label: (LocalizedStringKey, String) {
            switch self {
            case .dashboard: ("Dashboard", "speedometer")
            case .profiles: ("Profiles", "doc.text")
            case .logs: ("Logs", "text.alignleft")
            #if os(macOS)
            case .statistics: ("Statistics", "chart.bar.xaxis")
            case .diagnostics: ("Network Diagnostics", "waveform.path.ecg")
            #else
            case .settings: ("Settings", "gearshape")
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
