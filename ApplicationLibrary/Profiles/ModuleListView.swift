import Library
import SwiftUI
import UniformTypeIdentifiers

struct ModuleCount: View {
    var body: some View {
        let modules = ModuleStore.shared.modules
        if !modules.isEmpty {
            Text(verbatim: "\(modules.lazy.filter(\.enabled).count) / \(modules.count)")
                .monospacedDigit()
        }
    }
}

struct ModuleListView: View {
    private struct Editor: Identifiable {
        var module = MitmModule()
        var remote = false
        var id: UUID { module.id }
    }

    private struct DebugTarget: Identifiable {
        let id = UUID()
        var moduleID: UUID?
    }

    private let store = ModuleStore.shared
    @State private var editor: Editor?
    @State private var debugTarget: DebugTarget?
    @State private var showImporter = false
    @State private var deletion: MitmModule?
    @State private var actionError: String?
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif

    var body: some View {
        List {
            ModulePanels(modules: store.modules, active: editor == nil && debugTarget == nil && !showImporter)
            if let error = store.loadError {
                ProxyCatInlineErrorBanner(message: error)
            } else if store.modules.isEmpty {
                Section("Add Module") { addActions }
            } else {
                Section("All Profiles") {
                    ForEach(store.modules) { module in
                        moduleRow(module)
                            .contextMenu { actions(for: module) }
                            .swipeActions(allowsFullSwipe: false) { deleteButton(module) }
                    }
                    .onMove { offsets, destination in
                        run { try store.move(fromOffsets: offsets, toOffset: destination) }
                    }
                }
            }
            Section {
                Button {
                    debugTarget = DebugTarget()
                } label: {
                    HStack(spacing: 12) {
                        ProxyCatIconTile(systemImage: "ladybug", tint: .teal)
                        Text("Module Debug Workbench")
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("modules.debug")
                ProxyCatNavigationRow(title: "Module Permissions & Impact", systemImage: "hand.raised.fill",
                                      tint: .orange, accessibilityID: "modules.impact") {
                    ModuleImpactView()
                }
                ProxyCatNavigationRow(title: "Script Jobs", systemImage: "terminal", tint: .indigo,
                                      accessibilityID: "modules.jobs") {
                    ScriptJobsView()
                }
                ProxyCatNavigationRow(title: "MITM Certificate", systemImage: "checkmark.seal", tint: .green) {
                    MitmCertificateSettingsView()
                }
            }
        }
        .listStyle(.proxyCatGrouped)
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .navigationTitle("Modules")
        .toolbar {
            #if os(iOS)
            if store.modules.count > 1 {
                ToolbarItem(placement: .proxyCatTrailing) {
                    Button {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    } label: {
                        if editMode.isEditing {
                            Text("Done")
                        } else {
                            Label("Reorder", systemImage: "arrow.up.arrow.down")
                        }
                    }
                    .accessibilityIdentifier("modules.reorder")
                }
            }
            #endif
            ToolbarItem(placement: .proxyCatTrailing) {
                Menu {
                    addActions
                } label: {
                    Label("Add Module", systemImage: "plus")
                }
                .help("Add Module")
                .accessibilityIdentifier("modules.add")
                .disabled(store.loadError != nil)
            }
        }
        .sheet(item: $editor) { editor in
            NavigationStack {
                ModuleEditorView(module: editor.module, remote: editor.remote)
            }
            #if os(macOS)
            .frame(minWidth: 580, idealWidth: 680, minHeight: 460, idealHeight: 580)
            #endif
        }
        .sheet(item: $debugTarget) { target in
            NavigationStack {
                ModuleDebugView(modules: store.modules, initialID: target.moduleID)
            }
            #if os(macOS)
            .frame(minWidth: 580, idealWidth: 720, minHeight: 500, idealHeight: 720)
            #endif
        }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.data]) { result in
            Task {
                do {
                    let url = try result.get()
                    let source = try await Task.detached { try MitmModule.readSource(from: url) }.value
                    open(source)
                } catch {
                    actionError = error.localizedDescription
                }
            }
        }
        .alert("Delete Module?", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { module in
            Button("Delete", role: .destructive) {
                run { try store.remove(id: module.id) }
                #if os(iOS)
                if store.modules.count < 2 { editMode = .inactive }
                #endif
            }
            Button("Cancel", role: .cancel) {}
        } message: { module in
            Text(verbatim: module.name)
        }
        .errorAlert($actionError, title: "Action failed", hapticFeedback: true)
    }

    private func moduleRow(_ module: MitmModule) -> some View {
        HStack(spacing: 12) {
            Button {
                editor = Editor(module: module, remote: !module.url.isEmpty)
            } label: {
                HStack(spacing: 12) {
                    ProxyCatIconTile(systemImage: module.url.isEmpty ? "puzzlepiece.extension" : "cloud",
                                     tint: module.enabled ? .teal : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: module.name).lineLimit(2)
                        HStack(spacing: 6) {
                            Text(verbatim: module.format)
                            if let host = URL(string: module.url)?.host() {
                                Text(verbatim: host).lineLimit(1)
                            }
                            if !module.warnings.isEmpty || store.refreshErrors[module.id] != nil {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .accessibilityLabel("Warnings")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("modules.row.\(module.id.uuidString)")
            Toggle(isOn: Binding(
                get: { module.enabled },
                set: { enabled in run { try store.setEnabled(enabled, id: module.id) } }
            )) {
                Text(verbatim: module.name)
            }
            .labelsHidden()
            .toggleStyle(.switch)
            .accessibilityIdentifier("modules.enabled.\(module.id.uuidString)")
            #if os(macOS)
            Menu {
                actions(for: module)
            } label: {
                Label("Edit", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Edit")
            #endif
        }
    }

    @ViewBuilder
    private func actions(for module: MitmModule) -> some View {
        Button {
            editor = Editor(module: module, remote: !module.url.isEmpty)
        } label: {
            Label("Edit", systemImage: "pencil")
        }
        Button {
            debugTarget = DebugTarget(moduleID: module.id)
        } label: {
            Label("Module Debug Workbench", systemImage: "ladybug")
        }
        .accessibilityIdentifier("modules.debug.\(module.id.uuidString)")
        if let index = store.modules.firstIndex(where: { $0.id == module.id }), store.modules.count > 1 {
            Button {
                run { try store.move(fromOffsets: IndexSet(integer: index), toOffset: index - 1) }
            } label: {
                Label("Move Up", systemImage: "arrow.up")
            }
            .disabled(index == 0)
            Button {
                run { try store.move(fromOffsets: IndexSet(integer: index), toOffset: index + 2) }
            } label: {
                Label("Move Down", systemImage: "arrow.down")
            }
            .disabled(index == store.modules.count - 1)
        }
        Divider()
        deleteButton(module)
    }

    private func deleteButton(_ module: MitmModule) -> some View {
        Button(role: .destructive) {
            deletion = module
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ViewBuilder
    private var addActions: some View {
        Button { editor = Editor(remote: true) } label: {
            Label("Download from URL", systemImage: "arrow.down.circle")
        }
        Button { showImporter = true } label: {
            Label("Import File", systemImage: "doc")
        }
        Button { editor = Editor() } label: {
            Label("New / Paste Module", systemImage: "doc.on.clipboard")
        }
        Button { open(Self.rewriteTemplate) } label: {
            Label("Local Response", systemImage: "arrow.uturn.backward.circle")
        }
        Button { open(Self.jobTemplate) } label: {
            Label("New Script Job", systemImage: "terminal")
        }
    }

    private func open(_ source: String) {
        var module = MitmModule()
        module.source = source
        editor = Editor(module: module)
    }

    private func run(_ action: () throws -> Void) {
        do { try action() } catch { actionError = error.localizedDescription }
    }

    private static let rewriteTemplate = """
    name: Local response
    parameters:
      - key: message
        title: Message
        kind: text
        default: Hello
    mitm:
      enable: true
      domain: [example.com]
      ports: [443]
      rules:
        - url: '^https://example[.]com/demo$'
          action: local-response
          status: 200
          new: '{{message}}'
    """

    private static let jobTemplate = """
    name: Echo
    mitm:
      enable: true
      jobs:
        - name: Echo
          script: |
            function run(event) {
              return event.input || event.trigger
            }
    """
}
