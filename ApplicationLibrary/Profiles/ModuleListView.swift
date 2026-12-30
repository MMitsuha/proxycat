import Library
import SwiftUI
import UniformTypeIdentifiers

struct ModuleCount: View {
    var body: some View {
        let modules = ModuleStore.shared.modules
        if !modules.isEmpty {
            Text(verbatim: "\(modules.lazy.filter(\.enabled).count) / \(modules.count)").monospacedDigit()
        }
    }
}

struct ModuleListView: View {
    private struct Editor: Identifiable {
        let module: SurgeModule
        var remote = false
        var id: UUID { module.id }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(ProfileStore.self) private var profiles
    private let store = ModuleStore.shared
    var profile: Profile?
    @State private var editor: Editor?
    @State private var showImporter = false
    @State private var deletion: SurgeModule?
    @State private var revokeHTTPS = false
    @State private var change: ModuleChange?
    @State private var applyChange: (() async throws -> Void)?
    @State private var failure: String?

    var body: some View {
        List {
            if let error = store.loadError {
                ProxyCatInlineErrorBanner(message: error)
            } else {
                if let profile {
                    section(profile.id, title: Text(verbatim: profile.name))
                } else {
                    section(nil, title: Text("All Profiles"))
                    ForEach(profiles.profiles) { entry in
                        if store.modules.contains(where: { $0.profileID == entry.id }) {
                            section(entry.id, title: Text(verbatim: entry.name))
                        }
                    }
                    ForEach(
                        store.modules.filter { module in
                            module.profileID != nil && !profiles.profiles.contains { $0.id == module.profileID }
                        }
                    ) { module in
                        moduleRow(module)
                    }
                }
                if !store.modules.contains(where: { $0.profileID == profile?.id }) {
                    Section("Add Module") { addActions }
                }
            }
            Section {
                ProxyCatNavigationRow(
                    title: "Module Permissions & Impact", systemImage: "hand.raised.fill",
                    tint: .orange, accessibilityID: "modules.impact"
                ) {
                    ModuleImpactView(profileID: profile?.id)
                }
                ProxyCatNavigationRow(title: "MITM Certificate", systemImage: "checkmark.seal", tint: .green) {
                    MitmCertificateSettingsView()
                }
                if store.modules.contains(where: { $0.enabled && $0.allowHTTPS }) {
                    Button("Disable All HTTPS Modules", role: .destructive) { revokeHTTPS = true }
                        .accessibilityIdentifier("modules.revokeHTTPS")
                }
            } footer: {
                Text("Global modules run first, followed by this profile’s modules. The subscription stays unchanged.")
            }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle("Surge Modules")
        .toolbar {
            if profile != nil {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
            ToolbarItem(placement: .proxyCatTrailing) {
                Menu {
                    addActions
                } label: {
                    Label("Add Module", systemImage: "plus")
                }
                .accessibilityIdentifier("modules.add")
                .disabled(store.loadError != nil)
            }
        }
        .sheet(item: $editor) { item in
            NavigationStack { ModuleEditorView(module: item.module, remote: item.remote) }
                .proxyCatSheetFrame(minWidth: 580, idealWidth: 680, minHeight: 460, idealHeight: 620)
        }
        .sheet(item: $change, onDismiss: { applyChange = nil }) { change in
            ModuleReviewSheet(change: change) { try await applyChange?() }
        }
        .alert("Disable HTTPS Modules on All Profiles?", isPresented: $revokeHTTPS) {
            Button("Disable", role: .destructive) {
                Task { do { try await store.disableHTTPSModules() } catch { failure = error.localizedDescription } }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Disables HTTPS modules across all profiles, including their routing rules. Other modules stay enabled."
            )
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            Task {
                do {
                    let url = try result.get()
                    let source = try await Task.detached { try SurgeModule.readSource(from: url) }.value
                    open(source: source)
                } catch { failure = error.localizedDescription }
            }
        }
        .alert("Delete Module?", isPresented: .isPresent($deletion), presenting: deletion) { module in
            Button("Delete", role: .destructive) {
                perform(store.modules.filter { $0.id != module.id }) { try await store.remove(id: module.id) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { module in
            Text(verbatim: module.name)
        }
        .errorAlert($failure, title: "Action failed", hapticFeedback: true)
    }

    private func section(_ id: UUID?, title: Text) -> some View {
        let entries = store.modules.filter { $0.profileID == id }
        return Section {
            ForEach(entries) { module in
                moduleRow(module)
                    .contextMenu { actions(module, entries) }
                    .swipeActions(allowsFullSwipe: false) { delete(module) }
            }
        } header: {
            title
        }
    }

    private func moduleRow(_ module: SurgeModule) -> some View {
        let update = store.pendingReviews[module.id]
        return HStack(spacing: 12) {
            Button {
                let candidate = update ?? module
                editor = Editor(module: candidate, remote: !candidate.url.isEmpty)
            } label: {
                HStack(spacing: 12) {
                    ProxyCatIconTile(
                        systemImage: module.url.isEmpty ? "puzzlepiece.extension" : "cloud",
                        tint: module.enabled ? .teal : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: module.name).lineLimit(2)
                        if update != nil {
                            Text("Review Update").foregroundStyle(.orange).font(.caption)
                        } else if let reason = store.refreshErrors[module.id] {
                            Text(verbatim: reason).font(.caption).foregroundStyle(.orange).lineLimit(2)
                        } else {
                            Text(verbatim: URL(string: module.url)?.host() ?? ".sgmodule")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("modules.row.\(module.id.uuidString)")
            Toggle(
                isOn: Binding(
                    get: { module.enabled },
                    set: { enabled in
                        if enabled {
                            var draft = module
                            draft.enabled = true
                            editor = Editor(module: draft, remote: !draft.url.isEmpty)
                        } else {
                            var candidate = store.modules
                            guard let index = candidate.firstIndex(where: { $0.id == module.id }) else { return }
                            candidate[index].enabled = false
                            perform(candidate) { try await store.setEnabled(false, id: module.id) }
                        }
                    })
            ) { Text("Enabled") }
            .labelsHidden()
            .toggleStyle(.switch)
            .accessibilityIdentifier("modules.enabled.\(module.id.uuidString)")
            Menu {
                actions(module, store.modules.filter { $0.profileID == module.profileID })
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .fixedSize()
            .accessibilityIdentifier("modules.menu.\(module.id.uuidString)")
        }
    }

    @ViewBuilder private func actions(_ module: SurgeModule, _ entries: [SurgeModule]) -> some View {
        Button("Edit") { editor = Editor(module: module, remote: !module.url.isEmpty) }
        if let index = entries.firstIndex(where: { $0.id == module.id }) {
            if index > 0 { Button("Move Up") { move(module, to: entries[index - 1]) } }
            if index + 1 < entries.count { Button("Move Down") { move(module, to: entries[index + 1]) } }
        }
        delete(module)
    }

    private func move(_ module: SurgeModule, to neighbour: SurgeModule) {
        guard let start = store.modules.firstIndex(where: { $0.id == module.id }),
            let end = store.modules.firstIndex(where: { $0.id == neighbour.id })
        else { return }
        let offset = end > start ? end + 1 : end
        let indices = IndexSet(integer: start)
        var candidate = store.modules
        candidate.move(fromOffsets: indices, toOffset: offset)
        perform(candidate) { try await store.move(fromOffsets: indices, toOffset: offset) }
    }

    private func delete(_ module: SurgeModule) -> some View {
        Button(role: .destructive) {
            deletion = module
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder private var addActions: some View {
        Button {
            open(remote: true)
        } label: {
            Label("Download from URL", systemImage: "arrow.down.circle")
        }
        Button {
            showImporter = true
        } label: {
            Label("Import File", systemImage: "doc")
        }
        Button {
            open()
        } label: {
            Label("New / Paste Module", systemImage: "doc.on.clipboard")
        }
        Button {
            open(source: Self.example)
        } label: {
            Label("Surge Example", systemImage: "doc.text")
        }
    }

    private func open(source: String = "", remote: Bool = false) {
        var module = SurgeModule(profileID: profile?.id)
        module.source = source
        editor = Editor(module: module, remote: remote)
    }

    private func perform(_ candidate: [SurgeModule], action: @escaping () async throws -> Void) {
        let proposed = ModuleChange(before: store.modules, after: candidate)
        if proposed.needsReview {
            applyChange = action
            change = proposed
            return
        }
        Task {
            do {
                guard proposed.before == store.modules else { throw CocoaError(.fileWriteFileExists) }
                try await action()
            } catch { failure = error.localizedDescription }
        }
    }

    static let example = #"""
        #!name=Example
        #!arguments=site:api.example.test
        [MITM]
        hostname = %APPEND% {{{site}}}
        [Header Rewrite]
        http-request ^https://api\.example\.test/probe$ header-add X-Preview on
        """#
}
