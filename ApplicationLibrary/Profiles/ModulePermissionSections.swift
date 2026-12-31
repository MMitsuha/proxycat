import Library
import SwiftUI

struct ModulePermissionSections: View {
    let review: SurgeReview

    var body: some View {
        if !review.hosts.isEmpty {
            Section {
                lines(review.hosts)
            } header: {
                Text(verbatim: "[MITM]")
            } footer: {
                Text("The first matching hostname wins. A leading minus excludes a host. The default port is 443.")
            }
        }
        if !review.headers.isEmpty {
            Section {
                lines(review.headers)
            } header: {
                Text(verbatim: "[Header Rewrite]")
            } footer: {
                Text("Header rules can affect every hostname selected by the combined HTTPS policy.")
            }
        }
        if !review.rules.isEmpty {
            Section {
                lines(review.rules)
            } header: {
                Text(verbatim: "[Rule]")
            }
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

    private static func sameValues(_ lhs: [String: String], _ rhs: [String: String]) -> Bool {
        lhs.count == rhs.count && lhs.allSatisfy { key, word in
            guard let index = rhs.index(forKey: key) else { return false }
            return rhs[index].key.utf8.elementsEqual(key.utf8)
                && rhs[index].value.utf8.elementsEqual(word.utf8)
        }
    }

    func affects(_ scope: UUID?) -> Bool {
        let previous = active(before, for: scope)
        let next = active(after, for: scope)
        return !previous.elementsEqual(next) { old, new in
            old == new && old.source.utf8.elementsEqual(new.source.utf8)
                && Self.sameValues(old.values, new.values)
        }
    }

    // A stale policy must not prevent someone from revoking a grant.
    func addsRules(to scope: UUID?) -> Bool {
        let previous = active(before, for: scope)
        return active(after, for: scope).contains { item in
            item.allowPolicy
                && !previous.contains { old in
                    old.id == item.id && old.allowPolicy && item.source.utf8.elementsEqual(old.source.utf8)
                        && Self.sameValues(item.values, old.values)
                }
        }
    }

    var needsReview: Bool {
        after.contains(where: \.enabled)
            && (affects(nil) || Set((before + after).compactMap(\.profileID)).contains { affects($0) })
    }
}

struct ModuleReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ProfileStore.self) private var profiles
    private let store = ModuleStore.shared
    let change: ModuleChange
    let apply: () async throws -> Void

    private struct Scope: Identifiable {
        var id: UUID?
        var name: String?
        let review: SurgeReview
    }
    @State private var results: [Scope] = []
    @State private var failure: String?
    @State private var ready = false
    @State private var applying = false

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
                        if let name = scope.name { Text(verbatim: name).bold() } else { Text("All Profiles").bold() }
                        if scope.review.needsHTTPS && scope.review.hosts.isEmpty {
                            Text(
                                "No effective HTTPS hostnames. Header rules need a hostname from another enabled module."
                            )
                        } else if scope.review.needsHTTPS && scope.review.headers.isEmpty {
                            Text(
                                "Hostnames alone allow HTTPS inspection and manual capture. No header changes are configured."
                            )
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
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(applying) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        guard !applying else { return }
                        applying = true
                    }
                    .disabled(applying || !ready || failure != nil || change.before != store.modules)
                    .accessibilityIdentifier("module.apply")
                }
            }
        }
        .proxyCatSheetFrame(minWidth: 480, minHeight: 360)
        .interactiveDismissDisabled(applying)
        .task(id: applying) {
            guard applying else { return }
            defer { applying = false }
            do {
                guard change.before == store.modules else { throw CocoaError(.fileWriteFileExists) }
                try await apply()
                dismiss()
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
        .task(id: profiles.profiles) {
            ready = false
            failure = nil
            results = []
            do {
                let global = change.affects(nil)
                var scopes: [Scope] = []
                if global {
                    let review = try await reviewScope(nil)
                    scopes.append(Scope(review: review))
                }
                let scoped = Set(change.after.filter(\.enabled).compactMap(\.profileID))
                let globalRules = change.addsRules(to: nil)
                for profile in profiles.profiles {
                    let local = change.affects(profile.id) || (global && scoped.contains(profile.id))
                    let validate = globalRules || change.addsRules(to: profile.id)
                    guard local || validate else { continue }
                    let yaml: String?
                    if validate {
                        yaml = try await ProfileStore.readYAML(of: profile)
                    } else {
                        yaml = nil
                    }
                    try Task.checkCancellation()
                    let review = try await reviewScope(profile.id, yaml: yaml)
                    // Avoid repeating an identical global preview for every profile.
                    if local { scopes.append(Scope(id: profile.id, name: profile.name, review: review)) }
                }
                try Task.checkCancellation()
                // Orphaned scopes have no running profile. Keep removal possible.
                results = scopes
                ready = true
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }

    private func reviewScope(_ id: UUID?, yaml: String? = nil) async throws -> SurgeReview {
        let modules = change.after
        return try await Task.detached(priority: .userInitiated) { [store] in
            try store.review(modules, profileID: id, yaml: yaml)
        }.value
    }
}
