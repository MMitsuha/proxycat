import CoreTransferable
import Library
import SwiftUI

struct ProxyNodeEditorView: View {
    let original: [String: String]?
    let groups: [String]
    let schema: [String: [ProxyNodeOption]]
    let onSave: ([String: String?], String?, String?) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var fields: [String: String]
    @State private var imported: ImportedProxyNode?
    @State private var group: String
    @State private var working = false
    @State private var error: String?
    @State private var sheet: OptionSheet?

    init(original: [String: String]?, groups: [String], schema: [String: [ProxyNodeOption]],
         onSave: @escaping ([String: String?], String?, String?) async throws -> Void) {
        self.original = original
        self.groups = groups
        self.schema = schema
        self.onSave = onSave
        _fields = State(initialValue: original ?? ["type": "ss", "cipher": "aes-128-gcm"])
        _group = State(initialValue: groups.count == 1 ? groups[0] : "")
    }

    var body: some View {
        Form {
            if original == nil {
                Section { importRow }
            }
            Section("Node") {
                scalarInput(.init(key: "name", kind: .string))
                    .proxyNodeRowInsets()
                if original == nil && !groups.isEmpty {
                    Picker("Add to Group", selection: $group) {
                        Text("None").tag("")
                        ForEach(groups.uniquedValues(), id: \.self) { Text(verbatim: $0).tag($0) }
                    }
                    .proxyNodeRowInsets()
                }
            }
            Section("Connection Settings") {
                if original == nil && imported == nil {
                    Picker("Protocol", selection: Binding(get: { kind }, set: { changeProtocol($0) })) {
                        ForEach(schema.keys.sorted(), id: \.self) { key in
                            Text(verbatim: key.uppercased()).tag(key)
                                .accessibilityIdentifier("node.protocol.\(key)")
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("node.protocol")
                    .proxyNodeRowInsets()
                } else {
                    LabeledContent("Protocol", value: kind.uppercased())
                        .proxyNodeRowInsets()
                }
                ForEach(mainOptions) { option in
                    optionInput(option)
                        .proxyNodeRowInsets()
                }
            }
            Section("Options") {
                if !availableOptions.isEmpty {
                    Button {
                        sheet = .add
                    } label: {
                        Label("Add Option", systemImage: "plus.circle")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("node.options.add")
                    .proxyNodeRowInsets()
                }
                ForEach(otherOptions) { option in
                    VStack(alignment: .leading, spacing: 4) {
                        ProxyOptionRow(key: option.key, remove: { fields.removeValue(forKey: option.key) }) {
                            optionInput(option)
                        }
                        if let note = compatibilityNote(for: option.key) {
                            Text(note).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .proxyNodeRowInsets()
                }
            }
        }
        .proxyCatCompactSectionSpacing()
        .environment(\.defaultMinListRowHeight, 44)
        .proxyCatForm()
        .autocorrectionDisabled()
        .proxyCatUncapitalizedInput()
        .disabled(working)
        .interactiveDismissDisabled(working)
        .navigationTitle(original == nil ? Text("Add Node") : Text("Edit Node"))
        .proxyCatInlineTitle()
        .toolbar {
            FormSaveToolbar(isWorking: working, canSave: canSave, onCancel: { dismiss() }, onSave: { Task { await save() } })
        }
        .sheet(item: $sheet) { item in
            NavigationStack {
                switch item {
                case .add:
                    ProxyOptionPicker(options: availableOptions, onSelect: addOption)
                case .edit(let option):
                    ProxyOptionValueEditor(option: option, initialValue: fields[option.key]) { fields[option.key] = $0 }
                }
            }
            .proxyCatSheetFrame(minWidth: 440, minHeight: 380)
        }
        .errorAlert($error, hapticFeedback: true)
    }

    private var importRow: some View {
        LabeledContent {
            PasteButton(payloadType: NodeShareLink.self, onPaste: importLink)
                .buttonBorderShape(.capsule)
                .fixedSize()
                .accessibilityIdentifier("node.link.paste")
        } label: {
            HStack(spacing: 10) {
                ProxyCatIconTile(systemImage: "link")
                Text("Import from Link")
                    .fontWeight(.medium)
            }
        }
        .padding(.vertical, 6)
        .proxyNodeRowInsets()
    }

    private enum OptionSheet: Identifiable {
        case add
        case edit(ProxyNodeOption)
        var id: String {
            switch self {
            case .add: "add"
            case .edit(let option): "edit-" + option.key
            }
        }
    }

    private var kind: String { fields["type"] ?? "" }
    private var options: [ProxyNodeOption] { schema[kind] ?? schema[kind.lowercased()] ?? [] }

    private var mainOptions: [ProxyNodeOption] {
        options.filter { option in
            guard option.key != "name", option.key != "type" else { return false }
            return option.required || ["server", "port"].contains(option.key)
        }
    }

    private var primaryKeys: Set<String> {
        Set(mainOptions.map(\.key) + ["name", "type"])
    }

    private var otherOptions: [ProxyNodeOption] {
        let primary = primaryKeys
        let knownKeys = Set(options.map(\.key))
        let known = options.filter { !primary.contains($0.key) && fields[$0.key] != nil }
        // Keep the two transport switches together. Kernel descriptors
        // group shared UDP options after all protocol-specific fields.
        var ordered = known
        if let udp = ordered.firstIndex(where: { $0.key == "udp" }),
           let tls = ordered.firstIndex(where: { $0.key == "tls" }), udp > tls + 1 {
            let toggle = ordered.remove(at: udp)
            ordered.insert(toggle, at: tls + 1)
        }
        let extra = fields.keys.filter { !primary.contains($0) && !knownKeys.contains($0) }
        return ordered + extra.sorted().map { ProxyNodeOption(key: $0, kind: .any) }
    }

    private var availableOptions: [ProxyNodeOption] {
        let primary = primaryKeys
        return options.filter { !primary.contains($0.key) && fields[$0.key] == nil }
    }

    private var canSave: Bool {
        !working && fields != original &&
            !(fields["name"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func changeProtocol(_ type: String) {
        let normalized = type.lowercased()
        let newKeys = Set((schema[type] ?? schema[normalized] ?? []).map(\.key))
        fields = fields.filter { ["name", "server", "port"].contains($0.key) && newKeys.contains($0.key) }
        fields["type"] = type
        if normalized == "ss" { fields["cipher"] = "aes-128-gcm" }
        if normalized == "vmess" {
            fields["cipher"] = "auto"
            fields["alterId"] = "0"
        }
    }

    private func addOption(_ option: ProxyNodeOption) {
        // Empty maps, empty lists and explicit false are meaningful YAML values.
        switch option.kind {
        case .bool: fields[option.key] = "false"
        case .integer, .number: fields[option.key] = "0"
        case .array: fields[option.key] = "[]"
        case .object: fields[option.key] = "{}"
        case .any: fields[option.key] = "null"
        case .string: fields[option.key] = option.choices.first ?? ""
        }
    }

    @ViewBuilder
    private func optionInput(_ option: ProxyNodeOption) -> some View {
        switch option.kind {
        case .bool:
            optionControlRow(for: option.key) {
                Toggle(isOn: Binding(get: { fields[option.key] == "true" }, set: { fields[option.key] = String($0) })) {
                    optionLabel(option.key)
                }
                .labelsHidden()
                .accessibilityIdentifier("node.field.\(option.key)")
            }
        case .object, .array, .any:
            optionControlRow(for: option.key) {
                Button {
                    sheet = .edit(option)
                } label: {
                    Image(systemName: "chevron.forward")
                        .foregroundStyle(.secondary)
                        .proxyNodeIconTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(optionLabel(option.key))
                .accessibilityIdentifier("node.field.\(option.key)")
            }
        case .string where !option.choices.isEmpty:
            let value = fields[option.key] ?? option.choices[0]
            let values = (option.choices.contains(value) ? option.choices : [value] + option.choices).uniquedValues()
            optionControlRow(for: option.key) {
                Picker(selection: Binding(get: { value }, set: { fields[option.key] = $0 })) {
                    ForEach(values, id: \.self) { Text(verbatim: $0).tag($0) }
                } label: {
                    optionLabel(option.key)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(.secondary)
                .accessibilityIdentifier("node.field.\(option.key)")
            }
        default:
            scalarInput(option)
        }
    }

    private func optionControlRow<Control: View>(
        for key: String,
        @ViewBuilder control: () -> Control
    ) -> some View {
        HStack {
            optionLabel(key).accessibilityHidden(true)
            Spacer(minLength: 8)
            control()
        }
    }

    @ViewBuilder
    private func scalarInput(_ option: ProxyNodeOption) -> some View {
        let key = option.key
        let value = Binding(get: { fields[key] ?? "" }, set: { value in
            // Endpoint fields can be optional, for example with WireGuard peers.
            if value.isEmpty && ["server", "port"].contains(key) { fields.removeValue(forKey: key) }
            else { fields[key] = value }
        })
        let multiline = ["certificate", "private-key", "config", "ca", "cert", "key"].contains(key)
            || fields[key]?.contains("\n") == true
        let sensitive = key.contains("password") || key.contains("token") || key.hasSuffix("-secret")
        let input = Group {
            if key == "uuid" || (sensitive && !multiline) {
                SecureField(key, text: value)
            } else if multiline {
                TextField(key, text: value, axis: .vertical)
                    .lineLimit(1...6)
            } else {
                TextField(key, text: value)
            }
        }
        .privacySensitive()
        .labelsHidden()
        #if os(macOS)
        .textFieldStyle(.roundedBorder)
        #endif
        .multilineTextAlignment(.trailing)
        .accessibilityLabel(optionLabel(key))
        .accessibilityIdentifier("node.field.\(key)")

        if key == "uuid" {
            HStack(spacing: 8) {
                optionLabel(key).fixedSize(horizontal: true, vertical: false)
                input.frame(maxWidth: .infinity)
            }
        } else {
            LabeledContent {
                input
            } label: {
                optionLabel(key)
            }
        }
    }

    private func compatibilityNote(for key: String) -> LocalizedStringKey? {
        switch (kind.lowercased(), key) {
        case ("direct", "udp"): "Direct connections always use UDP when requested."
        case ("snell", "userkey"): "This core does not use the Snell v6 userkey."
        case (_, "routing-mark"): "Apple platforms ignore routing-mark."
        default: nil
        }
    }

    private func optionLabel(_ key: String) -> Text {
        switch key {
        case "name": Text("Name")
        case "server": Text("Server")
        case "port": Text("Port")
        case "password": Text("Password")
        case "username": Text("Username")
        case "cipher": Text("Cipher")
        case "uuid": Text("UUID")
        default: Text(verbatim: key)
        }
    }

    private func importLink(_ links: [NodeShareLink]) {
        let invalidLink = String(localized: "Copy one valid node share link to the clipboard.")
        guard links.count == 1, let link = links.first else {
            error = invalidLink
            return
        }
        do {
            let parsed = try ProxyNodeYAML.parse(link: link.rawValue)
            fields = parsed.fields
            imported = parsed
        } catch {
            self.error = invalidLink
        }
    }

    private func save() async {
        guard canSave else { return }
        working = true
        defer { working = false }
        do {
            let baseline = original ?? imported?.fields ?? [:]
            var changes: [String: String?] = [:]
            for key in Set(baseline.keys).union(fields.keys) where fields[key] != baseline[key] {
                changes.updateValue(fields[key], forKey: key)
            }
            try await onSave(changes, imported?.template, original == nil ? group : nil)
            HapticFeedback.success.play()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct NodeShareLink: Transferable {
    let rawValue: String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (text: String) in Self(rawValue: text) })
        ProxyRepresentation(importing: { (url: URL) in Self(rawValue: url.absoluteString) })
    }
}

private struct ProxyOptionPicker: View {
    let options: [ProxyNodeOption]
    let onSelect: (ProxyNodeOption) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(options.filter { matches($0) }) { option in
            Button {
                onSelect(option)
                dismiss()
            } label: {
                Text(verbatim: option.key)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("node.add.\(option.key)")
        }
        .navigationTitle("Add Option")
        .proxyCatInlineTitle()
        .proxyCatSearchable(text: $search, prompt: "Search options")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }

    private func matches(_ option: ProxyNodeOption) -> Bool {
        search.isEmpty || option.key.localizedCaseInsensitiveContains(search) || option.children.contains { matches($0) }
    }
}
