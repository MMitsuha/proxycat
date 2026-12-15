import SwiftUI
import UserNotifications

struct ScriptNotificationPermissionRow: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var authorization: UNAuthorizationStatus?
    @State private var requesting = false
    @State private var requestError: String?

    var body: some View {
        Group {
            switch authorization {
            case nil:
                ProgressView()
            case .notDetermined:
                Button("Allow Script Notifications") {
                    Task { await requestPermission() }
                }
                .disabled(requesting)
            case .denied:
                Text("To allow script notifications, enable notifications for ProxyCat in system settings.")
            default:
                Label("Script notifications are allowed.", systemImage: "bell")
            }
            if let requestError {
                Text(verbatim: requestError)
                    .foregroundStyle(.red)
            }
        }
        .task(id: scenePhase) {
            await refreshAuthorization()
        }
    }

    private func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func requestPermission() async {
        guard !requesting else { return }
        requesting = true
        defer { requesting = false }
        requestError = nil
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            requestError = error.localizedDescription
        }
        await refreshAuthorization()
    }
}
