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
#endif

@main
struct ProxyCatApp: App {
    @Environment(\.scenePhase) private var scenePhase

    #if os(macOS)
    static let mainWindowID = "main"
    @State private var environment = ExtensionEnvironment()
    #endif

    init() {
        UNUserNotificationCenter.current().delegate = ForegroundNotificationDelegate.shared
        #if os(iOS)
        // Both the ControlWidget toggle (SetVPNConnectionIntent) and the
        // Home Screen widget button (ProxyCatToggleVPNIntent) resolve this
        // dependency in the app process. Run the toggle there because
        // NetworkExtension preferences belong to the containing app.
        let action: ProxyCatToggleVPNIntent.Action = { enabled in
            // Flip the widget to the transitional state immediately: the
            // tunnel status change can lag the tap by seconds while the
            // intent negotiates in the background, and a widget frozen on
            // the previous state reads as an unresponsive button.
            WidgetStateCoordinator.publishInterim(state: enabled ? .connecting : .disconnecting)
            do {
                try await ExtensionProfile.shared.setControlEnabled(enabled)
                // Converge on the real state: when the tap asked for a
                // state the tunnel already held, no status transition
                // fires and the publisher would not overwrite the
                // interim snapshot.
                WidgetStateCoordinator.publishInterim(
                    state: WidgetVPNState(ExtensionProfile.shared.currentStatus)
                )
            } catch {
                // Restore the real state so a failed tap (e.g. first-time
                // VPN setup) does not leave the widget claiming a
                // transition that never happened.
                WidgetStateCoordinator.publishInterim(state: WidgetVPNState(ExtensionProfile.shared.currentStatus))
                throw error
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
        }

        MenuBarExtra {
            VPNMenu(profile: environment.profile, commandClient: environment.commandClient)
        } label: {
            Image(nsImage: menuBarCatImage(connected: environment.profile.isConnected))
                .accessibilityLabel(Text("ProxyCat"))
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
        [.banner, .list]
    }
}

#if os(macOS)
/// Renders the ProxyCatFace symbol for the menu bar. MenuBarExtra pins
/// label images to the NSImage's own size — font, imageScale and frame
/// modifiers on the label are all normalized away — so the point size
/// here decides the rendered icon. 18 pt gives the wide cat glyph a
/// visual weight that balances the 16-17 pt native status items beside
/// it; the weight follows the connection state like the old Label did.
private func menuBarCatImage(connected: Bool) -> NSImage {
    let config = NSImage.SymbolConfiguration(
        pointSize: 18,
        weight: connected ? .black : .regular
    )
    guard let base = NSImage(named: NSImage.Name("ProxyCatFace")) else {
        return NSImage()
    }
    let image = base.withSymbolConfiguration(config) ?? base
    image.isTemplate = true
    return image
}
#endif
