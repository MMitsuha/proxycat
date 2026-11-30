import ApplicationLibrary
import Library
import SwiftUI

@main
struct ProxyCatMacApp: App {
    static let mainWindowID = "main"

    @State private var environment = ExtensionEnvironment()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        Window("ProxyCat", id: Self.mainWindowID) {
            MainView(environment: environment)
                .frame(minWidth: 720, minHeight: 480)
        }
        .defaultSize(width: 940, height: 640)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            StorageMaintenance.pruneSavedLogs(policy: HostSettingsStore.shared.logRetention)
        }

        Settings {
            NavigationStack {
                SettingsView()
            }
            .modifier(ProxyCatEnvironment(environment: environment))
            .frame(width: 580, height: 540)
        }

        MenuBarExtra("ProxyCat", systemImage: environment.profile.isConnected ? "shield.fill" : "shield") {
            VPNMenu(profile: environment.profile)
        }
    }
}
