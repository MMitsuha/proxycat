import Library
import SwiftUI

/// Confirmation sheet behind the profile list's multi-select "Merge"
/// action. Shows the selected profiles in merge order, lets the user name
/// the result, and runs read → merge → validate → import so the merged
/// YAML only reaches the catalog through `ProfileStore.importYAML`.
struct ProfileMergeView: View {
    let profiles: [Profile]
    var onFinish: () -> Void = {}

    @Environment(ProfileStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var name: String = String(localized: "Merged")
    @State private var isSaving = false
    @State private var saveError: String?

    var body: some View {
        Form {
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
                    .disabled(isSaving)
                    .accessibilityIdentifier("profile.merge.name")
            } footer: {
                Text("Combines proxies, proxy groups, proxy providers, MITM settings and routing rules from the selected profiles into a new local profile. Entries with duplicate names keep the first occurrence; MITM interception stays enabled if any selected profile enables it.")
            }
        }
        .proxyCatForm()
        .navigationTitle("Merge Profiles")
        .proxyCatInlineTitle()
        .toolbar {
            FormSaveToolbar(
                isWorking: isSaving,
                canSave: !trimmedName.isEmpty && !isSaving,
                saveSystemImage: "arrow.triangle.merge",
                onCancel: { dismiss() },
                onSave: { Task { await save() } }
            )
        }
        .errorAlert($saveError, title: "Save failed", hapticFeedback: true)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private func save() async {
        guard !isSaving else { return }
        let finalName = trimmedName
        guard !finalName.isEmpty else {
            saveError = String(localized: "Profile name cannot be empty.")
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            var sources: [String] = []
            for profile in profiles {
                sources.append(try await ProfileStore.readYAML(of: profile))
            }
            let merged = try await Task.detached(priority: .userInitiated) {
                try ProfileMerge.merge(sources: sources)
            }.value
            _ = try await store.importYAML(merged, name: finalName)
            HapticFeedback.success.play()
            dismiss()
            onFinish()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
