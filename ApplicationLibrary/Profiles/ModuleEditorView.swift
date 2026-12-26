import Library
import SwiftUI

struct ModuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    private let store = ModuleStore.shared
    private let remote: Bool
    @State private var draft: MitmModule
    @State private var address: String
    @State private var downloading = false
    @State private var showingParameters = false
    @State private var error: String?
    @State private var validatedSource: String?
    @State private var savedImpact: ModuleImpact?
    @State private var preview: ModuleImpact?
    @State private var changes: ModuleAuthorizationChanges?
    @State private var reviewingSave = false

    init(module: MitmModule, remote: Bool) {
        self.remote = remote
        _draft = State(initialValue: module)
        _address = State(initialValue: module.url)
    }

    private var trimmedAddress: String { address.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasSource: Bool {
        !draft.source.isEmpty && (!remote || (!trimmedAddress.isEmpty && draft.url == trimmedAddress))
    }
    private var canEditParameters: Bool { hasSource && draft.source == validatedSource }
    private var hasMetadata: Bool { canEditParameters && preview != nil }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name)
                    .accessibilityIdentifier("module.name")
                Toggle("Enable Module", isOn: $draft.enabled)
                    .accessibilityIdentifier("module.enable")
                if hasMetadata && !draft.format.isEmpty {
                    LabeledContent("Format", value: draft.format)
                }
            } footer: {
                if hasMetadata && !draft.description.isEmpty {
                    Text(verbatim: draft.description)
                }
            }

            if remote { downloadSection }

            Section {
                Button {
                    if hasSource && !canEditParameters { validate() }
                    showingParameters = canEditParameters
                } label: {
                    HStack {
                        Label("Module Parameters", systemImage: "slider.horizontal.3")
                        Spacer()
                        if hasMetadata && !draft.parameters.isEmpty {
                            Text(verbatim: String(draft.parameters.count)).foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.forward")
                            .foregroundStyle(.tertiary)
                            .font(.footnote.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!hasSource)
                .accessibilityIdentifier("module.parameters")
                if hasMetadata, let preview {
                    NavigationLink {
                        Form { ModulePermissionSections(impact: preview) }
                            .proxyCatForm()
                            .navigationTitle("Module Permissions & Impact")
                            .proxyCatInlineTitle()
                    } label: {
                        Label("Module Permissions & Impact", systemImage: "hand.raised")
                    }
                    .accessibilityIdentifier("module.impact")
                    if let changes { ModuleChangesLink(changes: changes) }
                }
            }

            if !remote || hasSource {
                Section("Source") {
                    TextEditor(text: $draft.source)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .proxyCatUncapitalizedInput()
                        .frame(minHeight: 190)
                        .accessibilityLabel("Source")
                        .accessibilityIdentifier("module.source")
                    Button {
                        validate()
                    } label: {
                        Label("Validate", systemImage: hasMetadata ? "checkmark.circle.fill" : "checkmark.circle")
                    }
                    .disabled(!hasSource)
                    .accessibilityIdentifier("module.validate")
                }
            }
            if hasMetadata {
                diagnostics
            }
        }
        .proxyCatForm()
        .navigationDestination(isPresented: $showingParameters) {
            ModuleParametersView(module: $draft)
        }
        .onChange(of: showingParameters) {
            if !showingParameters && hasSource { validate() }
        }
        .onChange(of: draft.automaticallyUpdates) {
            if !showingParameters && hasMetadata { validate() }
        }
        .navigationDestination(isPresented: $reviewingSave) {
            if let changes {
                ModuleChangesView(changes: changes)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save", action: commit)
                                .accessibilityIdentifier("module.impact.confirm")
                        }
                    }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .disabled(downloading)
        .navigationTitle("Module")
        .proxyCatInlineTitle()
        .toolbar {
            FormSaveToolbar(isWorking: downloading, canSave: hasSource, onCancel: { dismiss() }, onSave: save)
        }
        .interactiveDismissDisabled(downloading)
        .task {
            if hasSource && !hasMetadata { validate() }
        }
        .task(id: downloading) {
            guard downloading else { return }
            defer { downloading = false }
            var request = draft
            request.url = trimmedAddress
            do {
                let downloaded = try await store.download(request)
                guard !Task.isCancelled else { return }
                draft = downloaded
                address = downloaded.url
                validate()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .errorAlert($error, title: "Action failed", hapticFeedback: true)
    }

    private var downloadSection: some View {
        Section("URL") {
            TextField("URL", text: $address, axis: .vertical)
                .lineLimit(1...4)
                .proxyCatKeyboard(.url)
                .autocorrectionDisabled()
                .proxyCatUncapitalizedInput()
                .accessibilityIdentifier("module.url")
            Button { downloading = true } label: {
                if hasSource {
                    Label("Refresh", systemImage: "arrow.clockwise")
                } else {
                    Label("Download", systemImage: "arrow.down.circle")
                }
            }
            .disabled(trimmedAddress.isEmpty)
            .accessibilityIdentifier("module.download")
            if hasSource, let date = draft.updatedAt {
                Text(date.formatted()).font(.caption).foregroundStyle(.secondary)
            }
            Toggle("Automatic Updates", isOn: $draft.automaticallyUpdates)
                .disabled(draft.allowPolicy)
                .accessibilityIdentifier("module.automaticUpdates")
            if let message = store.refreshErrors[draft.id],
               draft.updatedAt == savedImpact?.module.updatedAt {
                ProxyCatInlineErrorBanner(message: message)
                if changes == nil, let pending = store.pendingReviews[draft.id] {
                    ModuleChangesLink(changes: pending)
                }
            }
        }
    }

    @ViewBuilder
    private var diagnostics: some View {
        if !draft.scriptURLs.isEmpty {
            Section("Scripts") {
                ForEach(Array(draft.scriptURLs.enumerated()), id: \.offset) { _, url in
                    if let script = draft.scripts[url] {
                        NavigationLink {
                            ScrollView {
                                Text(verbatim: script)
                                    .font(.body.monospaced())
                                    .textSelection(.enabled)
                                    .padding()
                            }
                            .navigationTitle("JavaScript")
                            .proxyCatInlineTitle()
                        } label: {
                            Text(verbatim: url).font(.caption)
                        }
                    } else {
                        Text(verbatim: url).font(.caption).textSelection(.enabled)
                    }
                }
            }
        }
        if !draft.fileURLs.isEmpty {
            Section("Files") {
                ForEach(Array(draft.fileURLs.enumerated()), id: \.offset) { _, url in
                    HStack {
                        Text(verbatim: url).font(.caption).textSelection(.enabled)
                        Spacer()
                        if let data = draft.files[url] {
                            Text(ByteFormatter.fileSize(Int64(data.count)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        if !remote && (!draft.scriptURLs.isEmpty || !draft.fileURLs.isEmpty) {
            Section {
                Button { downloading = true } label: {
                    Label("Download Resources", systemImage: "arrow.down.circle")
                }
            }
        }
        if !draft.warnings.isEmpty {
            Section("Warnings") {
                ForEach(Array(draft.warnings.enumerated()), id: \.offset) { _, warning in
                    Label {
                        Text(verbatim: localizedModuleDiagnostic(warning)).textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    .font(.callout)
                }
            }
        }
    }

    private func validate() {
        do {
            let inspected = try ModuleStore.inspect(draft)
            if savedImpact == nil, let installed = store.modules.first(where: { $0.id == draft.id }) {
                let details = installed == draft ? inspected.details : try? ModuleStore.inspect(installed).details
                savedImpact = ModuleImpact(module: installed, details: details)
            }
            changes = nil
            if let savedImpact, savedImpact.module != inspected.module {
                let delta = ModuleAuthorizationChanges(from: savedImpact, to: inspected)
                changes = delta.isEmpty ? nil : delta
            }
            preview = inspected
            draft = inspected.module
            validatedSource = draft.source
        } catch {
            // Keep previously parsed parameter fields available for correction.
            preview = nil
            changes = nil
            self.error = error.localizedDescription
        }
    }

    private func save() {
        if !hasMetadata || preview?.module != draft { validate() }
        guard hasMetadata else { return }
        if changes != nil { reviewingSave = true } else { commit() }
    }

    private func commit() {
        do {
            try store.save(draft)
            HapticFeedback.success.play()
            dismiss()
        } catch {
            reviewingSave = false
            self.error = error.localizedDescription
        }
    }
}

private struct ModuleParametersView: View {
    @Binding var module: MitmModule
    @State private var hosts: String

    init(module: Binding<MitmModule>) {
        _module = module
        _hosts = State(initialValue: module.wrappedValue.networkHosts.joined(separator: "\n"))
    }

    var body: some View {
        Form {
            if !module.parameters.isEmpty {
                Section {
                    ForEach(module.parameters) { parameter in
                        ModuleParameterField(
                            parameter: parameter,
                            values: $module.values,
                            accessibilityPrefix: "module.parameter",
                            stackedTextLabel: true
                        )
                    }
                    Button("Reset") { module.values.removeAll() }
                        .disabled(module.values.isEmpty)
                }
            }
            Section {
                Toggle("Automatic QUIC Fallback", isOn: $module.autoQUIC)
                    .accessibilityIdentifier("module.autoQUIC")
                Toggle("Allow Routing, Host Changes and Proxy Selection", isOn: $module.allowPolicy)
                    .accessibilityIdentifier("module.policy")
                    .onChange(of: module.allowPolicy) {
                        if module.allowPolicy { module.automaticallyUpdates = false }
                        else { module.allowControl = false }
                    }
                if module.allowPolicy {
                    Toggle("Allow Network Status and Mode Changes", isOn: $module.allowControl)
                        .accessibilityIdentifier("module.control")
                }
            }
            Section("Allowed Network Hosts") {
                TextField("One host per line", text: $hosts, axis: .vertical)
                    .lineLimit(3...10)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("module.hosts")
                    .onChange(of: hosts) {
                        module.networkHosts = hosts.split { $0.isWhitespace || $0 == "," }.map(String.init)
                    }
            }
        }
        .autocorrectionDisabled()
        .proxyCatUncapitalizedInput()
        .proxyCatForm()
        .navigationTitle("Module Parameters")
        .proxyCatInlineTitle()
    }
}

/// Shared parameter control used by both `ModuleParametersView` (persistent edits)
/// and `ModuleDebugView` (ephemeral session overrides).
struct ModuleParameterField: View {
    let parameter: ModuleParameter
    @Binding var values: [String: String]
    let accessibilityPrefix: String
    var stackedTextLabel: Bool = false

    private var title: String {
        parameter.title.isEmpty ? parameter.key : parameter.title
    }

    private var stringBinding: Binding<String> {
        Binding(
            get: { values[parameter.key] ?? parameter.defaultValue },
            set: { values[parameter.key] = $0 }
        )
    }

    var body: some View {
        Group {
            switch parameter.kind {
            case "toggle":
                Toggle(title, isOn: Binding(
                    get: { ["true", "1", "yes", "on"].contains(stringBinding.wrappedValue.lowercased()) },
                    set: { stringBinding.wrappedValue = $0 ? "true" : "false" }
                ))
            case "choice" where !parameter.choices.isEmpty:
                Picker(title, selection: stringBinding) {
                    ForEach(parameter.choices.uniquedValues(), id: \.self) { option in
                        Text(verbatim: option).tag(option)
                    }
                }
            default:
                if stackedTextLabel {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: title).font(.caption).foregroundStyle(.secondary)
                        TextField(title, text: stringBinding)
                            .labelsHidden()
                    }
                } else {
                    LabeledContent(title) {
                        TextField(title, text: stringBinding).labelsHidden()
                    }
                }
            }
        }
        .accessibilityIdentifier("\(accessibilityPrefix).\(parameter.key)")
    }
}
