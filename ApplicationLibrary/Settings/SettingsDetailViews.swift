import Library
import SwiftUI

struct AppearanceSettingsView: View {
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

struct ProfilePreferencesView: View {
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

struct LatencySettingsView: View {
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
