import ApplicationLibrary
import Library
import SwiftUI
import UserNotifications
#if os(macOS)
import AppKit
#endif
#if os(iOS)
import AppIntents
import NetworkExtension

// iOS 18–25 routing equivalent (deprecated but functional on 26+).
@available(iOS 18.0, *)
extension ProxyCatToggleVPNIntent: ForegroundContinuableIntent {}

// NetworkExtension preferences belong to the containing app. Run the intent
// there in the background, including when it needs a cold launch.
@available(iOS 18.0, *)
extension SetVPNConnectionIntent: ForegroundContinuableIntent {}
#endif

@main
struct ProxyCatApp: App {
    @Environment(\.scenePhase) private var scenePhase

    #if os(macOS)
    static let mainWindowID = "main"
    @State private var environment = ExtensionEnvironment()
    @State private var menuHistory = VPNMenuHistory()
    #endif

    init() {
        UNUserNotificationCenter.current().delegate = ForegroundNotificationDelegate.shared
        #if os(iOS)
        // Both the ControlWidget toggle (SetVPNConnectionIntent) and the
        // Home Screen widget button (ProxyCatToggleVPNIntent) resolve this
        // dependency in the app process. Run the toggle there because
        // NetworkExtension preferences belong to the containing app.
        let action: ProxyCatToggleVPNIntent.Action = { enabled in
            do {
                try await ExtensionProfile.shared.setControlEnabled(enabled) { status in
                    WidgetStateCoordinator.publishInterim(state: WidgetVPNState(status))
                }
            } catch is CancellationError {
                return
            }
        }
        AppDependencyManager.shared.add(key: "setVPNConnection", dependency: action)
        #endif
    }

    var body: some Scene {
        mainWindow
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                StorageMaintenance.pruneSavedLogs(policy: HostSettingsStore.shared.logRetention)
            }

        #if os(macOS)
        Settings {
            NavigationStack {
                SettingsView()
            }
            .modifier(ProxyCatEnvironment(environment: environment))
            .frame(width: 580, height: 540)
            .background(SettingsWindowToolbar())
        }

        MenuBarExtra {
            VPNMenu(environment: environment, history: menuHistory)
        } label: {
            VPNMenuBarLabel(environment: environment)
        }
        .menuBarExtraStyle(.window)
        #endif
    }

    private var mainWindow: some Scene {
        #if os(macOS)
        Window("ProxyCat", id: Self.mainWindowID) {
            MainView(environment: environment)
                .frame(minWidth: 720, minHeight: 480)
        }
        .defaultSize(width: 940, height: 640)
        #else
        WindowGroup {
            MainView()
        }
        #endif
    }
}

private final class ForegroundNotificationDelegate: NSObject, UNUserNotificationCenterDelegate, Sendable {
    static let shared = ForegroundNotificationDelegate()

    func userNotificationCenter(
        _: UNUserNotificationCenter,
        willPresent _: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let tap = ScriptNotificationTap(response.notification.request.content) else { return }
        await ScriptNotificationInbox.shared.receive(tap)
    }
}

#if os(macOS)
/// Settings defaults to a centered preferences toolbar, even for navigation controls.
private struct SettingsWindowToolbar: NSViewRepresentable {
    final class ToolbarView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.toolbarStyle = .unified
        }
    }

    func makeNSView(context: Context) -> ToolbarView { ToolbarView() }
    func updateNSView(_ nsView: ToolbarView, context: Context) {}
}
#endif
