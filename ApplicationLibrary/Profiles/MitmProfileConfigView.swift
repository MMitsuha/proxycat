import Library
import SwiftUI

struct MitmProfileConfigView: View {
    private enum Editor: Identifiable {
        case domains
        case ports
        case rule(MitmRewriteRule)

        var id: String {
            switch self {
            case .domains: "domains"
            case .ports: "ports"
            case let .rule(rule): rule.id.uuidString
            }
        }
    }

    @Environment(ProfileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let profile: Profile

    @State private var draft = MitmProfileConfig()
    @State private var originalConfig: MitmProfileConfig?
    @State private var originalYAML: String?
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var isSaving = false
    #if os(iOS)
    @State private var editMode: EditMode = .inactive
    #endif
    @State private var editor: Editor?
    @State private var certificateStatus: MitmCertificateStatus?
    @State private var certificateError: String?

    var body: some View {
        Form {
            if originalConfig != nil {
                Group {
                    profileSection
                    scopeSection
                    rulesSection
                }
                .disabled(isSaving)
            } else if let loadError {
                Section {
                    ProxyCatInlineErrorBanner(message: loadError)
                    Button("Retry") { Task { await loadInitial() } }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        #if os(iOS)
        .environment(\.editMode, $editMode)
        #endif
        .interactiveDismissDisabled(isSaving)
        .proxyCatForm()
        .navigationTitle("MITM Config")
        .proxyCatInlineTitle()
        .toolbar {
            FormSaveToolbar(
                isWorking: isSaving,
                canSave: canSave,
                onCancel: { dismiss() },
                onSave: { Task { await save() } }
            )
        }
        .task { await loadInitial() }
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            await refreshCertificateStatus()
        }
        .sheet(item: $editor) { editor in
            NavigationStack {
                switch editor {
                case .domains:
                    MitmScopeEditor(field: .domains, config: $draft)
                case .ports:
                    MitmScopeEditor(field: .ports, config: $draft)
                case let .rule(rule):
                    MitmRewriteRuleEditor(rule: rule) { updated in
                        if let index = draft.rules.firstIndex(where: { $0.id == updated.id }) {
                            draft.rules[index] = updated
                        } else {
                            draft.rules.append(updated)
                        }
                    }
                }
            }
        }
        .errorAlert($saveError, title: "MITM config failed", hapticFeedback: true)
    }

    private var profileSection: some View {
        Section {
            LabeledContent {
                VStack(alignment: .trailing) {
                    Text(profile.name)
                    if let host = profile.remoteURL?.host() {
                        Text(host).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } label: {
                Label("Profile", systemImage: "doc.text")
            }
            Toggle("Enable MITM", isOn: $draft.isEnabled)
                .accessibilityIdentifier("mitm.enabled")
            NavigationLink {
                MitmCertificateSettingsView()
            } label: {
                HStack {
                    Text("MITM Certificate")
                    Spacer(minLength: 8)
                    if let certificateStatus {
                        HStack(spacing: 4) {
                            Image(systemName: certificateStatus.systemImage)
                                .accessibilityHidden(true)
                            Text(certificateStatus.title)
                        }
                        .foregroundStyle(certificateStatus.tint)
                    } else if certificateError != nil {
                        Text("Unavailable").foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small).fixedSize()
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityIdentifier("mitm.certificate")
        } footer: {
            if let certificateError {
                Text(certificateError)
            }
        }
    }

    private var scopeSection: some View {
        Section {
            scopeRow("Domain Filter", action: .domains) {
                if draft.domains.isEmpty {
                    Text("All domains")
                } else {
                    Text(draft.domains.joined(separator: ", "))
                }
            }
            .accessibilityIdentifier("mitm.domains")
            scopeRow("Ports", action: .ports) {
                if draft.ports.isEmpty {
                    Text("No ports")
                } else {
                    Text(MitmProfileConfigYAML.formatPorts(draft.ports))
                }
            }
            .accessibilityIdentifier("mitm.ports")
            if missingEnabledPort {
                MitmFieldError(message: MitmProfileConfigError.missingEnabledPort.localizedDescription)
            }
            Picker("Encrypted SNI", selection: $draft.encryptedSNIPolicy) {
                ForEach(MitmProfileConfig.EncryptedSNIPolicy.allCases) { policy in
                    Text(policy.title).tag(policy)
                }
            }
        } header: {
            Text("Traffic Scope")
        } footer: {
            Text("Encrypted SNI controls connections where the TLS ClientHello hides the hostname.")
        }
    }

    private func scopeRow<Value: View>(
        _ title: LocalizedStringKey,
        action: Editor,
        @ViewBuilder value: () -> Value
    ) -> some View {
        Button { editor = action } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                value()
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var rulesReadOnly: Bool {
        draft.unrepresentedRules > 0 || draft.rulesReadOnlyReason != nil
    }

    private var isReordering: Bool {
        #if os(iOS)
        editMode.isEditing
        #else
        false
        #endif
    }

    private var rulesSection: some View {
        Section {
            ForEach(Array(draft.rules.enumerated()), id: \.element.id) { index, rule in
                Button {
                    if !isReordering { editor = .rule(rule) }
                } label: {
                    MitmRewriteRuleRow(position: index + 1, rule: rule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("mitm.rule.\(index + 1)")
                .disabled(rulesReadOnly)
                #if os(macOS)
                .contextMenu {
                    Button("Move Up") {
                        moveRules(from: IndexSet(integer: index), to: index - 1)
                    }
                    .disabled(index == 0)
                    Button("Move Down") {
                        moveRules(from: IndexSet(integer: index), to: index + 2)
                    }
                    .disabled(index + 1 == draft.rules.count)
                    Button("Delete", role: .destructive) {
                        deleteRules(at: IndexSet(integer: index))
                    }
                }
                #else
                .moveDisabled(rulesReadOnly)
                .deleteDisabled(rulesReadOnly)
                #endif
            }
            #if os(iOS)
            .onMove(perform: moveRules)
            .onDelete(perform: deleteRules)
            #endif

            if !rulesReadOnly, !isReordering {
                Button {
                    editor = .rule(MitmRewriteRule())
                } label: {
                    Label("Add Rule", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("mitm.addRule")
            }
        } header: {
            HStack {
                Text("Rewrite Rules")
                Spacer()
                #if os(iOS)
                if draft.rules.count > 1, !rulesReadOnly {
                    Button {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    } label: {
                        if editMode.isEditing { Text("Done") } else { Text("Reorder") }
                    }
                    .textCase(nil)
                    .accessibilityIdentifier("mitm.reorder")
                }
                #endif
            }
        } footer: {
            if rulesReadOnly {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Edit this profile’s rules in the YAML editor.")
                    if let reason = draft.rulesReadOnlyReason {
                        Text(verbatim: reason)
                    }
                }
            } else {
                Text("Rules run in the listed order within each request or response phase.")
            }
        }
    }

    private func moveRules(from offsets: IndexSet, to destination: Int) {
        draft.rules.move(fromOffsets: offsets, toOffset: destination)
    }

    private func deleteRules(at offsets: IndexSet) {
        draft.rules.remove(atOffsets: offsets)
        #if os(iOS)
        if draft.rules.count < 2 { editMode = .inactive }
        #endif
    }

    private var missingEnabledPort: Bool { draft.isEnabled && draft.ports.isEmpty }

    private var canSave: Bool {
        guard let originalConfig else { return false }
        return !isSaving && !missingEnabledPort && draft != originalConfig
    }

    private func refreshCertificateStatus() async {
        do {
            let status = try await Task.detached(priority: .utility) {
                try MitmCertificateInspector.status(createIfNeeded: false)
            }.value
            guard !Task.isCancelled else { return }
            certificateStatus = status
            certificateError = nil
        } catch {
            guard !Task.isCancelled else { return }
            certificateStatus = nil
            certificateError = error.localizedDescription
        }
    }

    private func loadInitial() async {
        guard originalConfig == nil else { return }
        loadError = nil
        do {
            let yaml = try await ProfileStore.readYAML(of: profile)
            let config = try await Task.detached(priority: .userInitiated) {
                try MitmProfileConfigYAML.editableConfig(from: yaml)
            }.value
            guard !Task.isCancelled else { return }
            draft = config
            originalConfig = config
            originalYAML = yaml
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func save() async {
        guard canSave, let originalYAML else { return }
        isSaving = true
        defer { isSaving = false }

        do {
            let latestYAML = try await ProfileStore.readYAML(of: profile)
            let config = draft
            let updated = try await Task.detached(priority: .userInitiated) {
                try MitmProfileConfigYAML.replacingConfig(in: latestYAML, with: config, originalYAML: originalYAML)
            }.value
            try await store.updateContent(of: profile, yaml: updated, expectedYAML: latestYAML)
            HapticFeedback.success.play()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

private struct MitmScopeEditor: View {
    enum Field {
        case domains, ports

        var title: LocalizedStringKey {
            switch self {
            case .domains: "Domain Filter"
            case .ports: "Ports"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    let field: Field
    @Binding var config: MitmProfileConfig
    @State private var input: String

    init(field: Field, config: Binding<MitmProfileConfig>) {
        self.field = field
        _config = config
        switch field {
        case .domains: _input = State(initialValue: MitmProfileConfigYAML.formatDomains(config.wrappedValue.domains))
        case .ports: _input = State(initialValue: MitmProfileConfigYAML.formatPorts(config.wrappedValue.ports))
        }
    }

    var body: some View {
        // Keep invalid text in the sheet until the user fixes it or cancels.
        let ports = Result { try MitmProfileConfigYAML.parsePortsText(field == .ports ? input : "") }
        let error = validationError(for: ports)
        Form {
            Section {
                TextEditor(text: $input)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .proxyCatUncapitalizedInput()
                    .frame(minHeight: 120)
                    .accessibilityLabel(Text(field.title))
                    .accessibilityIdentifier("mitm.scope.input")
                if let error {
                    MitmFieldError(message: error)
                        .accessibilityIdentifier("mitm.scope.error")
                }
            } footer: {
                switch field {
                case .domains:
                    Text("Enter one domain expression per line. Use +.example.com to include subdomains. Leave empty to match all domains.")
                case .ports:
                    Text("Enter TCP ports from 1 to 65535, separated by commas, spaces or new lines.")
                }
            }
        }
        .proxyCatForm()
        .navigationTitle(field.title)
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    switch field {
                    case .domains:
                        config.domains = MitmProfileConfigYAML.parseDomainsText(input)
                    case .ports:
                        guard case let .success(values) = ports else { return }
                        config.ports = values
                    }
                    dismiss()
                }
                .disabled(error != nil)
            }
        }
    }

    private func validationError(for ports: Result<[UInt16], Error>) -> String? {
        guard field == .ports else { return nil }
        switch ports {
        case let .success(values):
            return config.isEnabled && values.isEmpty ? MitmProfileConfigError.missingEnabledPort.localizedDescription : nil
        case let .failure(error):
            return error.localizedDescription
        }
    }
}
