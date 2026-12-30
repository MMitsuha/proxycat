import Library
import SwiftUI

struct ProfileMergeView: View {
    @Environment(ProfileStore.self) private var store
    let profiles: [Profile]
    var onFinish: () -> Void = {}

    @State private var name = String(localized: "Merged")

    var body: some View {
        ProfileImportForm(
            name: name, saveSystemImage: "arrow.triangle.merge",
            save: { try await store.importMerged(profiles, name: $0) },
            onFinish: onFinish
        ) {
            Section {
                ForEach(profiles) { profile in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                            if let host = profile.remoteURL?.host() {
                                Text(verbatim: host)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    } icon: {
                        ProxyCatIconTile(
                            systemImage: profile.remoteURL == nil ? "doc.text" : "cloud",
                            tint: .secondary
                        )
                    }
                }
            } header: {
                Text("Selected Profiles")
            }

            Section {
                TextField("Profile name", text: $name)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("profile.merge.name")
            } footer: {
                Text("Combine proxies, groups, providers and routing rules into a new local profile. The first definition of each name wins. Profile-specific modules stay with their original profiles.")
            }
        }
        .navigationTitle("Merge Profiles")
    }
}
