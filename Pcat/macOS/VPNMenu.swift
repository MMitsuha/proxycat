#if os(macOS)
import AppKit
import Library
import NetworkExtension
import SwiftUI

struct VPNMenu: View {
    let profile: ExtensionProfile

    @Environment(\.openWindow) private var openWindow
    @State private var isStarting = false

    var body: some View {
        Button("Show ProxyCat") { showMainWindow() }

        Divider()

        switch profile.status {
        case .connected, .reasserting:
            Button("Disconnect") { profile.stop() }
        case .connecting, .disconnecting:
            Button {} label: {
                if profile.status == .connecting {
                    Text("Connecting")
                } else {
                    Text("Disconnecting")
                }
            }
            .disabled(true)
        default:
            Button("Connect") {
                Task { await connect() }
            }
            .disabled(!AppConfiguration.supportsVPN || isStarting || ProfileStore.shared.active == nil)
        }

        Divider()

        SettingsLink { Text("Settings…") }
        Button("Quit ProxyCat") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func connect() async {
        isStarting = true
        defer { isStarting = false }
        if profile.manager == nil { showMainWindow() }
        do {
            try await profile.start()
        } catch {
            showMainWindow()
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func showMainWindow() {
        openWindow(id: ProxyCatApp.mainWindowID)
        NSApplication.shared.activate()
    }
}
#endif
