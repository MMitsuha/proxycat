import Library
import SwiftUI

struct ModulePermissionSections: View {
    let review: SurgeReview

    var body: some View {
        if !review.hosts.isEmpty {
            Section {
                lines(review.hosts)
            } header: { Text(verbatim: "[MITM]") }
            footer: {
                Text("The first matching hostname wins. A leading minus excludes a host. The default port is 443.")
            }
        }
        if !review.headers.isEmpty {
            Section {
                lines(review.headers)
            } header: { Text(verbatim: "[Header Rewrite]") }
            footer: {
                Text("Header rules can affect every hostname selected by the combined HTTPS policy.")
            }
        }
        if !review.rules.isEmpty {
            Section { lines(review.rules) } header: { Text(verbatim: "[Rule]") }
        }
    }

    private func lines(_ values: [String]) -> some View {
        ForEach(values.indices, id: \.self) { index in
            Text(verbatim: values[index]).font(.caption.monospaced()).textSelection(.enabled)
        }
    }
}

// Order matters. Even deleting a module can remove an exclusion protecting
// a host in a different module. Always show the resulting, combined policy.
struct ModuleChange: Identifiable {
    let id = UUID()
    let before: [SurgeModule]
    let after: [SurgeModule]

    private func active(_ modules: [SurgeModule], for scope: UUID?) -> [SurgeModule] {
        modules.filter { $0.enabled && $0.profileID == scope }
    }

    func affects(_ scope: UUID?) -> Bool {
        active(before, for: scope) != active(after, for: scope)
    }

    var needsReview: Bool {
        after.contains(where: \.enabled) && (affects(nil) || Set((before + after).compactMap(\.profileID)).contains { affects($0) })
    }
}

struct ModuleReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ProfileStore.self) private var profiles
    private let store = ModuleStore.shared
    let change: ModuleChange
    let apply: () throws -> Void

    private struct Scope: Identifiable {
        var id: UUID?
        var name: String?
        let review: SurgeReview
    }
    @State private var results: [Scope] = []
    @State private var failure: String?
    @State private var ready = false

    var body: some View {
        NavigationStack {
            Form {
                if let failure {
                    ProxyCatInlineErrorBanner(message: failure)
                } else if !ready {
                    ProgressView()
                }
                ForEach(results) { scope in
                    Section {
                        if let name = scope.name { Text(verbatim: name).bold() }
                        else { Text("All Profiles").bold() }
                        if scope.review.needsHTTPS && scope.review.hosts.isEmpty {
                            Text("No effective HTTPS hostnames. Header rules need a hostname from another enabled module.")
                        } else if scope.review.needsHTTPS && scope.review.headers.isEmpty {
                            Text("Hostnames alone allow HTTPS inspection and manual capture. No header changes are configured.")
                        } else if scope.review.rules.isEmpty && !scope.review.needsHTTPS {
                            Text("No enabled modules").foregroundStyle(.secondary)
                        }
                    }
                    ModulePermissionSections(review: scope.review)
                }
            }
            .proxyCatForm()
            .navigationTitle("Review Effective Rules")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        do {
                            guard change.before == store.modules else { throw CocoaError(.fileWriteFileExists) }
                            try apply()
                            dismiss()
                        } catch { failure = error.localizedDescription }
                    }
                    .disabled(!ready || failure != nil || change.before != store.modules)
                    .accessibilityIdentifier("module.apply")
                }
            }
        }
        .proxyCatSheetFrame(minWidth: 480, minHeight: 360)
        .task {
            do {
                let global = change.affects(nil)
                var scopes: [Scope] = []
                if global {
                    let review = try store.review(change.after, profileID: nil)
                    scopes.append(Scope(review: review))
                }
                let scoped = Set(change.after.filter(\.enabled).compactMap(\.profileID))
                for profile in profiles.profiles where change.affects(profile.id) || (global && scoped.contains(profile.id)) {
                    try Task.checkCancellation()
                    let review = try store.review(change.after, profileID: profile.id)
                    scopes.append(Scope(id: profile.id, name: profile.name, review: review))
                }
                // Orphaned scopes have no running profile. Keep removal possible.
                results = scopes
                ready = true
            } catch { failure = error.localizedDescription }
        }
    }
}
