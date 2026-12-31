import Library
import SwiftUI

/// Each sheet owns one value until Apply, including nested edits to list and map items.
struct ProxyOptionValueEditor: View {
    let option: ProxyNodeOption
    let onApply: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var object: [String: Any]
    @State private var array: [ArrayEntry]
    @State private var text: String
    private let rawInput: Bool
    @State private var reveal = false
    @State private var newKey = ""
    @State private var addingField = false
    @State private var selection: Child?

    init(option: ProxyNodeOption, initialValue: String?, onApply: @escaping (String) -> Void) {
        self.option = option
        self.onApply = onApply
        let value = initialValue.flatMap(Self.decode)
        _object = State(initialValue: value as? [String: Any] ?? [:])
        _array = State(initialValue: (value as? [Any] ?? []).map { ArrayEntry(value: $0) })
        // A field can change shape between core versions. Keep its current value editable.
        let unexpectedShape = initialValue != nil && (
            (option.kind == .object && !(value is [String: Any])) ||
            (option.kind == .array && !(value is [Any])) ||
            (option.kind == .string && !(value is String))
        )
        rawInput = option.kind == .any || unexpectedShape
        let string = value as? String ?? option.choices.first ?? ""
        _text = State(initialValue: !rawInput && option.kind == .string ? string : initialValue ?? "")
    }

    var body: some View {
        Form {
            if rawInput {
                Section("JSON value") {
                    TextEditor(text: $text)
                        .font(.body.monospaced())
                        .frame(minHeight: 130)
                    if !text.isEmpty && Self.decode(text) == nil {
                        Text("Enter valid JSON.").foregroundStyle(.red)
                    }
                }
            } else {
                switch option.kind {
                case .object: objectFields
                case .array: arrayItems
                case .bool:
                    Toggle(isOn: Binding(get: { text == "true" }, set: { text = String($0) })) {
                        Text(verbatim: option.key)
                    }
                case .string, .integer, .number:
                    scalarField
                        .accessibilityIdentifier("node.option.input.\(option.key)")
                case .any: EmptyView()
                }
            }
        }
        .environment(\.defaultMinListRowHeight, 44)
        .proxyCatForm()
        .proxyCatUncapitalizedInput()
        .autocorrectionDisabled()
        .navigationTitle(Text(verbatim: option.key))
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Apply") { apply() }.disabled(!canApply)
            }
        }
        .sheet(item: $selection) { child in
            NavigationStack {
                ProxyOptionValueEditor(option: child.option, initialValue: child.value) { json in
                    guard let result = Self.decode(json) else { return }
                    switch child.location {
                    case let .field(key):
                        object[key] = result
                    case let .item(id):
                        if let index = array.firstIndex(where: { $0.id == id }) {
                            array[index].value = result
                        }
                    case .append:
                        array.append(ArrayEntry(value: result))
                    }
                }
            }
            .proxyCatSheetFrame(minWidth: 400, minHeight: 300)
        }
    }

    @ViewBuilder
    private var scalarField: some View {
        if !option.choices.isEmpty {
            Picker(selection: $text) {
                ForEach(option.choices.contains(text) ? option.choices : [text] + option.choices, id: \.self) {
                    Text(verbatim: $0).tag($0)
                }
            } label: { Text(verbatim: option.key) }
        } else if Self.isSensitive(option.key) {
            HStack {
                if reveal {
                    TextField(text: $text, axis: .vertical) { Text(verbatim: option.key) }
                        .lineLimit(1...8)
                } else {
                    SecureField(text: $text) { Text(verbatim: option.key) }
                }
                Button { reveal.toggle() } label: {
                    Label(reveal ? "Hide value" : "Show value", systemImage: reveal ? "eye.slash" : "eye")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        } else {
            TextField(text: $text, axis: .vertical) { Text(verbatim: option.key) }
                .lineLimit(1...8)
        }
    }

    @ViewBuilder
    private var objectFields: some View {
        Section {
            ForEach(object.keys.sorted(), id: \.self) { key in
                let field = childOption(for: key)
                row(title: key, option: field, value: object[key]) {
                    select(field, at: .field(key), value: object[key])
                } remove: {
                    object.removeValue(forKey: key)
                }
            }
        }
        Section {
            let missing = option.children.filter { object[$0.key] == nil }
            if !missing.isEmpty {
                Button {
                    addingField.toggle()
                } label: {
                    HStack {
                        Label("Add Option", systemImage: "plus.circle")
                        Spacer()
                        Image(systemName: addingField ? "chevron.up" : "chevron.down")
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("node.option.addChild")
                if addingField {
                    ForEach(missing, id: \.key) { field in
                        Button {
                            addingField = false
                            select(field, at: .field(field.key), value: nil)
                        } label: {
                            Text(verbatim: field.key)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("node.child.\(field.key)")
                    }
                }
            }
            HStack {
                TextField("Custom key", text: $newKey)
                Button {
                    let key = newKey
                    select(childOption(for: key), at: .field(key), value: nil)
                    newKey = ""
                } label: {
                    Label("Add", systemImage: "plus").labelStyle(.iconOnly)
                }
                .disabled(newKey.isEmpty || object[newKey] != nil)
            }
        }
    }

    @ViewBuilder
    private var arrayItems: some View {
        Section {
            ForEach(array) { entry in
                let index = array.firstIndex(where: { $0.id == entry.id })
                let title = index.map { "[\($0)]" } ?? ""
                let element = itemOption(title: title)
                row(title: title, option: element, value: entry.value) {
                    guard let current = array.firstIndex(where: { $0.id == entry.id }) else { return }
                    let currentTitle = "[\(current)]"
                    select(itemOption(title: currentTitle), at: .item(entry.id), value: array[current].value)
                } remove: {
                    if let current = array.firstIndex(where: { $0.id == entry.id }) {
                        array.remove(at: current)
                    }
                }
                .contextMenu {
                    Button("Move Up") {
                        if let current = array.firstIndex(where: { $0.id == entry.id }), current > 0 {
                            array.swapAt(current, current - 1)
                        }
                    }
                    .disabled((index ?? 0) == 0)
                    Button("Move Down") {
                        if let current = array.firstIndex(where: { $0.id == entry.id }), current + 1 < array.count {
                            array.swapAt(current, current + 1)
                        }
                    }
                    .disabled(index.map { $0 + 1 >= array.count } ?? true)
                }
            }
            .onMove { array.move(fromOffsets: $0, toOffset: $1) }
            Button {
                select(itemOption(title: "[\(array.count)]"), at: .append, value: nil)
            } label: { Label("Add Item", systemImage: "plus") }
        }
    }

    private func row(
        title: String, option: ProxyNodeOption, value: Any?, edit: @escaping () -> Void, remove: @escaping () -> Void
    ) -> some View {
        let summary: String
        if !Self.isSensitive(title), let value, !(value is [String: Any]) && !(value is [Any]) {
            summary = (value as? String) ?? Self.encode(value) ?? ""
        } else {
            summary = ""
        }
        return ProxyOptionRow(key: option.key, remove: remove) {
            HStack {
                Text(verbatim: title).accessibilityHidden(true)
                Spacer(minLength: 8)
                Button(action: edit) {
                    HStack {
                        if !summary.isEmpty {
                            Text(verbatim: summary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.forward").foregroundStyle(.tertiary)
                    }
                    .proxyNodeIconTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(Text(verbatim: summary))
                .accessibilityIdentifier("node.option.\(option.key)")
            }
        }
        .proxyNodeRowInsets()
    }

    private func itemOption(title: String) -> ProxyNodeOption {
        ProxyNodeOption(key: title, kind: option.itemKind ?? .any, children: option.children, choices: option.choices)
    }

    private func childOption(for key: String) -> ProxyNodeOption {
        option.children.first(where: { $0.key == key }) ?? ProxyNodeOption(key: key, kind: option.itemKind ?? .any)
    }

    private func select(_ field: ProxyNodeOption, at location: Child.Location, value: Any?) {
        selection = Child(option: field, location: location, value: value.flatMap(Self.encode))
    }

    private var canApply: Bool {
        if rawInput { return Self.decode(text) != nil }
        switch option.kind {
        case .integer: return Int64(text) != nil || UInt64(text) != nil
        case .number: return Double(text)?.isFinite == true
        default: return true
        }
    }

    private func apply() {
        let json: String?
        if rawInput {
            json = Self.decode(text).flatMap(Self.encode)
        } else {
            switch option.kind {
            case .object: json = Self.encode(object)
            case .array: json = Self.encode(array.map(\.value))
            case .string: json = Self.encode(text)
            case .integer: json = Int64(text).map(String.init) ?? UInt64(text).map(String.init)
            case .number: json = Double(text).flatMap(Self.encode)
            case .bool: json = text == "true" ? "true" : "false"
            case .any: json = nil
            }
        }
        guard let json else { return }
        onApply(json)
        dismiss()
    }

    private static func decode(_ fragment: String) -> Any? {
        try? JSONSerialization.jsonObject(with: Data(fragment.utf8), options: .fragmentsAllowed)
    }

    private static func encode(_ value: Any) -> String? {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes])
        return data.flatMap { String(data: $0, encoding: .utf8) }
    }

    private static func isSensitive(_ key: String) -> Bool {
        let key = key.lowercased()
        return ["password", "secret", "private-key", "pre-shared-key", "preshared-key", "token", "uuid", "authorization", "psk", "cookie"].contains { key.contains($0) }
    }

    private struct ArrayEntry: Identifiable {
        let id = UUID()
        var value: Any
    }

    private struct Child: Identifiable {
        enum Location {
            case field(String)
            case item(UUID)
            case append
        }
        let id = UUID()
        let option: ProxyNodeOption
        let location: Location
        let value: String?
    }
}

struct ProxyOptionRow<Content: View>: View {
    let key: String
    let remove: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            Button(role: .destructive, action: remove) {
                Image(systemName: "minus.circle")
                    .proxyNodeIconTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Remove \(key)"))
            .accessibilityIdentifier("node.remove.\(key)")
        }
    }
}

extension View {
    @ViewBuilder
    func proxyNodeRowInsets() -> some View {
        #if os(iOS)
        listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        #else
        self
        #endif
    }

    func proxyNodeIconTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44)
            .contentShape(.interaction, Rectangle())
        #else
        contentShape(.interaction, Rectangle())
        #endif
    }
}
