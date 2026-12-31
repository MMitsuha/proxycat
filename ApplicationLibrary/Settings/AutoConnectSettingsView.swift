import Library
import SwiftUI

/// Settings sub view for the Auto Connect feature. The master toggle
/// drives `AutoConnectConfig.enabled`; the rest of the sections (SSID
/// rules, cellular, default) only render when enabled is true so the
/// user has a clear visual signal that nothing is in effect.
public struct AutoConnectSettingsView: View {
    @Environment(HostSettingsStore.self) private var store
    @Environment(ProfileStore.self) private var profileStore
    @Environment(ExtensionEnvironment.self) private var environment

    @State private var newSSIDText = ""
    @State private var showAddSSID = false
    @State private var addSSIDError: String?
    @State private var saveErrorMessage: String?

    public init() {}

    public var body: some View {
        Form {
            masterSection
            if store.autoConnect.enabled {
                ssidSection
                #if os(iOS)
                cellularSection
                #endif
                fallbackSection
            }
            footerSection
        }
        .proxyCatForm()
        .navigationTitle("Auto Connect")
        .alert("Add SSID", isPresented: $showAddSSID) {
            TextField("Network name", text: $newSSIDText)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
            Button("Add") { commitNewSSID() }
            Button("Cancel", role: .cancel) { resetSSIDInput() }
        } message: {
            if let addSSIDError {
                Text(addSSIDError)
            } else {
                #if os(macOS)
                Text("Enter the exact Wi-Fi name. SSIDs are case-sensitive.")
                #else
                Text("Enter the exact Wi-Fi name. iOS matches case-sensitively.")
                #endif
            }
        }
        .errorAlert(saveErrorMessage, title: "Could not save") {
            saveErrorMessage = nil
            // Clear the upstream error too so the alert doesn't
            // immediately re-fire on the next observation.
            environment.autoConnectError = nil
        }
        .onChange(of: environment.autoConnectError, initial: true) { _, newValue in
            // Defer the save-error alert if the Add-SSID alert is still
            // up so the user's in-progress input is not stomped. The
            // upstream value persists, so onChange(of: showAddSSID)
            // below replays it once the alert closes.
            guard let message = newValue, !showAddSSID else { return }
            saveErrorMessage = message
        }
        .onChange(of: showAddSSID) { _, isShowing in
            // Replay a save error that arrived (and was deferred) while
            // the Add-SSID alert was up. onChange(of: autoConnectError)
            // would not fire again here since the upstream value did
            // not change at dismissal time.
            guard !isShowing,
                  saveErrorMessage == nil,
                  let message = environment.autoConnectError
            else { return }
            saveErrorMessage = message
        }
    }

    // MARK: - Sections

    private var masterSection: some View {
        @Bindable var store = store
        return Section {
            // Only block *enabling* when no profile is loaded. If the
            // user previously turned this on and then deleted every
            // profile, they still need a way to turn it off — otherwise
            // iOS keeps applying on-demand rules to a tunnel with no
            // usable config.
            Toggle("Auto Connect", isOn: $store.autoConnect.enabled)
                .disabled(profileStore.active == nil && !store.autoConnect.enabled)
        } footer: {
            if profileStore.active == nil {
                Text("Pick a profile first.")
            } else {
                Text("When on, ProxyCat connects or disconnects automatically based on the rules below. When off, use the Dashboard to control the tunnel manually.")
            }
        }
    }

    private var ssidSection: some View {
        @Bindable var store = store
        return Section {
            ForEach($store.autoConnect.ssidRules) { $rule in
                let ruleID = rule.id
                ssidRow($rule)
                    .contextMenu {
                        Button(role: .destructive) {
                            removeSSID(id: ruleID)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
            }
            .onDelete { offsets in
                store.autoConnect.ssidRules.remove(atOffsets: offsets)
            }
            Button {
                resetSSIDInput()
                addSSIDError = nil
                showAddSSID = true
            } label: {
                Label("Add SSID", systemImage: "plus.circle.fill")
            }
        } header: {
            Text("Wi-Fi SSIDs")
        } footer: {
            #if os(macOS)
            Text("The first matching Wi-Fi rule wins. Other networks use the Default action below.")
            #else
            Text("iOS evaluates SSIDs case-sensitively. The first matching rule wins; networks not listed fall through to the Default action below.")
            #endif
        }
    }

    @ViewBuilder
    private func ssidRow(_ rule: Binding<SSIDRule>) -> some View {
        let ssid = rule.wrappedValue.ssid
        let ruleID = rule.wrappedValue.id
        #if os(macOS)
        HStack(spacing: 8) {
            Text(ssid)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            actionPicker(selection: rule.action) {
                Text(ssid)
            }
            .labelsHidden()
            .fixedSize()
            Button(role: .destructive) {
                removeSSID(id: ruleID)
            } label: {
                Image(systemName: "minus.circle")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Delete"))
            .help("Delete")
        }
        #else
        actionPicker(selection: rule.action) {
            Text(ssid)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        #endif
    }

    private func removeSSID(id: UUID) {
        store.autoConnect.ssidRules.removeAll { $0.id == id }
    }

    private var cellularSection: some View {
        @Bindable var store = store
        return Section {
            actionPicker(selection: $store.autoConnect.cellular) {
                Text("Cellular")
            }
        }
    }

    private var fallbackSection: some View {
        @Bindable var store = store
        return Section {
            actionPicker(selection: $store.autoConnect.fallback) {
                Text("Default")
            }
        } footer: {
            Text("Used for any network not matched above.")
        }
    }

    private var footerSection: some View {
        Section {
            EmptyView()
        } footer: {
            #if os(macOS)
            Text("Click Connect on the Dashboard once to install the VPN configuration before using Auto Connect.")
            #else
            Text("iOS only auto-connects after you have tapped Connect on the Dashboard at least once on this device.")
            #endif
        }
    }

    // MARK: - Helpers

    /// A Form-native label + menu Picker. Uses Picker's own label
    /// parameter rather than a manual HStack so each row matches the
    /// system's standard Form row height (the manual layout was
    /// noticeably taller).
    @ViewBuilder
    private func actionPicker<Label: View>(
        selection: Binding<AutoConnectAction>,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Picker(selection: selection) {
            Text("Connect").tag(AutoConnectAction.connect)
            Text("Disconnect").tag(AutoConnectAction.disconnect)
            Text("Ignore").tag(AutoConnectAction.ignore)
        } label: {
            label()
        }
        .pickerStyle(.menu)
    }

    private func commitNewSSID() {
        let trimmed = newSSIDText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            scheduleAddSSIDError(String(localized: "Network name cannot be empty."))
            return
        }
        if store.autoConnect.ssidRules.contains(where: { $0.ssid == trimmed }) {
            scheduleAddSSIDError(String(localized: "Already in the list."))
            return
        }
        store.autoConnect.ssidRules.append(
            SSIDRule(ssid: trimmed, action: .connect)
        )
        resetSSIDInput()
    }

    /// Re-presents the Add-SSID alert on the next runloop turn. Direct
    /// assignment from a Button action is racy: SwiftUI dismisses the
    /// alert after the action runs and calls the binding's setter,
    /// which would clear our mutation. Deferring lets the dismissal
    /// settle first.
    private func scheduleAddSSIDError(_ message: String) {
        Task { @MainActor in
            addSSIDError = message
            showAddSSID = true
        }
    }

    private func resetSSIDInput() {
        newSSIDText = ""
    }
}
