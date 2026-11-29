import AppIntents
import ApplicationLibrary
import Library
import SwiftUI

@main
struct ProxyCatApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        if #available(iOS 18.0, *) {
            let action: SetVPNConnectionIntent.Action = { enabled in
                try await ExtensionProfile.shared.setControlEnabled(enabled)
            }
            AppDependencyManager.shared.add(key: "setVPNConnection", dependency: action)
        }
    }

    var body: some Scene {
        WindowGroup {
            MainView()
        }
        .onChange(of: scenePhase) { _, phase in
            // Foreground enforcement of the user's saved-log retention
            // policy. Cheap (a directory listing + a few unlinks) and
            // idempotent — covers the case where the user never opens
            // Saved Logs but still wants the on-disk count bounded.
            guard phase == .active else { return }
            StorageMaintenance.pruneSavedLogs(
                policy: HostSettingsStore.shared.logRetention
            )
        }
    }
}
