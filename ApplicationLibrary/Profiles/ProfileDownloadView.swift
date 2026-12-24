import Library
import SwiftUI

/// Downloads, validates, and saves a profile from a user-supplied URL.
/// The view owns only input and progress state; `ProfileStore.importRemote`
/// owns the fetch/validate/write pipeline so the URL path has one save path.
public struct ProfileDownloadView: View {
    @Environment(ProfileStore.self) private var store

    @State private var urlText = ""
    @State private var name = ""
    @State private var nameEdited = false
    @State private var automaticallyUpdates = true
    @State private var subscription = SubscriptionDraft()

    public init() {}

    public var body: some View {
        ProfileImportForm(
            name: name, saveSystemImage: "tray.and.arrow.down",
            canImport: parsedURL != nil && subscription.values != nil, save: download
        ) {
            Section("URL") {
                TextField("https://example.com/sub", text: $urlText)
                    #if os(iOS)
                    .keyboardType(.URL)
                    #endif
                    .autocorrectionDisabled()
                    .proxyCatUncapitalizedInput()
                    .onChange(of: urlText) { _, newValue in
                        if !nameEdited, let derived = Self.deriveName(from: newValue) {
                            name = derived
                        }
                    }
            }

            Section {
                TextField("Profile name", text: editableName)
                    .autocorrectionDisabled()
            } header: {
                Text("Name")
            } footer: {
                Text("Save downloads the profile, validates it with mihomo, then adds it. Nothing is written if validation fails.")
            }

            Section {
                Toggle("Automatic Updates", isOn: $automaticallyUpdates)
                    .accessibilityIdentifier("profile.download.automaticUpdates")
            } footer: {
                Text("Allow this profile to update automatically when enabled in Settings. Updates replace the saved YAML.")
            }

            Section {
                DisclosureGroup("Manual Values") {
                    SubscriptionFields(draft: $subscription)
                }
            } footer: {
                Text("Usage and expiry are read on download. You can fill in missing values here or later in Subscription Details.")
            }
        }
        .navigationTitle("Download Profile")
    }

    // Only manual edits stop the URL field from suggesting a name.
    private var editableName: Binding<String> {
        Binding(get: { name }, set: {
            name = $0
            nameEdited = true
        })
    }

    private func download(name: String) async throws {
        guard let url = parsedURL else { throw ProfileError.invalidURL }
        try await store.importRemote(from: url, name: name, automaticallyUpdates: automaticallyUpdates,
                                     subscriptionDefaults: subscription.values)
    }

    private var parsedURL: URL? {
        guard let url = URL(string: urlText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    private static func deriveName(from text: String) -> String? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host,
              !host.isEmpty
        else { return nil }
        let last = url.deletingPathExtension().lastPathComponent
        if last.isEmpty || last == "/" { return host }
        return last
    }
}
