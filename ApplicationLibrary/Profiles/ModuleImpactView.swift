import Library
import SwiftUI

struct ModuleImpactView: View {
    @Environment(ProfileStore.self) private var profiles
    private let store = ModuleStore.shared
    var profileID: UUID?
    @State private var selection: UUID?
    @State private var review: SurgeReview?
    @State private var failure: String?

    var body: some View {
        let profile = selection ?? profileID ?? profiles.activeProfileID
        let active = store.modules.filter { $0.enabled && ($0.profileID == nil || $0.profileID == profile) }
        Form {
            if !profiles.profiles.isEmpty {
                Picker("Profile", selection: Binding(get: { profile }, set: { selection = $0 })) {
                    ForEach(profiles.profiles) { item in
                        Text(verbatim: item.name).tag(Optional(item.id))
                    }
                }
            }
            Section("Execution Order") {
                ForEach(active.filter { $0.profileID == nil } + active.filter { $0.profileID != nil }) { module in
                    Label(module.name, systemImage: module.profileID == nil ? "globe" : "doc.text")
                }
                if active.isEmpty { Text("No enabled modules").foregroundStyle(.secondary) }
            }
            if let review { ModulePermissionSections(review: review) }
            if let failure { ProxyCatInlineErrorBanner(message: failure) }
        }
        .proxyCatForm()
        .navigationTitle("Module Permissions & Impact")
        .task(id: active.map(\.revision) + [profile].compactMap { $0 }) {
            do {
                let modules = store.modules
                let result = try await Task.detached(priority: .userInitiated) { [store] in
                    try store.review(modules, profileID: profile)
                }.value
                try Task.checkCancellation()
                review = result
                failure = nil
            } catch {
                guard !Task.isCancelled else { return }
                review = nil
                failure = error.localizedDescription
            }
        }
    }
}
