import Library
import SwiftUI

extension MitmProfileConfig.EncryptedSNIPolicy {
    var title: LocalizedStringKey {
        switch self {
        case .skip: return "Skip"
        case .mitm: return "MITM"
        case .reject: return "Reject"
        }
    }
}

extension MitmRewriteRule.Action {
    var title: LocalizedStringKey {
        switch self {
        case .reject: return "Reject 404"
        case .reject200: return "Reject 200"
        case .rejectImg: return "Reject Image"
        case .rejectDict: return "Reject Dict"
        case .rejectArray: return "Reject Array"
        case .redirect302: return "302 Redirect"
        case .redirect307: return "307 Redirect"
        case .requestHeader: return "Request Header"
        case .requestBody: return "Request Body"
        case .requestJS: return "Request JavaScript"
        case .requestJSBinary: return "Binary Request JavaScript"
        case .responseHeader: return "Response Header"
        case .responseBody: return "Response Body"
        case .responseJS: return "Response JavaScript"
        case .responseJSBinary: return "Binary Response JavaScript"
        }
    }

    var newFieldTitle: LocalizedStringKey {
        switch self {
        case .redirect302, .redirect307:
            return "Redirect URL"
        case .requestHeader, .responseHeader:
            return "New Header"
        case .requestBody, .responseBody:
            return "Replacement"
        case .reject, .reject200, .rejectImg, .rejectDict, .rejectArray, .requestJS, .requestJSBinary, .responseJS, .responseJSBinary:
            return "New"
        }
    }
}

struct MitmRewriteRuleRow: View {
    let position: Int
    let rule: MitmRewriteRule

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: String(position))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(rule.action.title)
                Text(verbatim: rule.url)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                if !rule.description.isEmpty {
                    Text(verbatim: rule.description)
                        .font(.subheadline)
                        .lineLimit(2)
                }
                if !rule.author.isEmpty {
                    Text("By \(rule.author)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if !rule.isEnabled {
                Text("Disabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

struct MitmFieldError: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.circle")
            .font(.footnote)
            .foregroundStyle(.red)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct MitmRewriteRuleEditor: View {
    private struct ValidationInputs: Equatable, Sendable {
        let url: String
        let old: String
        let script: String?
    }

    private struct Validation: Sendable {
        let inputs: ValidationInputs
        let urlError: String?
        let oldError: String?
        let scriptError: String?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var rule: MitmRewriteRule
    @State private var networkHostsText: String
    @State private var validation: Validation?
    let onSave: (MitmRewriteRule) -> Void

    init(rule: MitmRewriteRule, onSave: @escaping (MitmRewriteRule) -> Void) {
        _rule = State(initialValue: rule)
        _networkHostsText = State(initialValue: rule.networkHosts.joined(separator: "\n"))
        self.onSave = onSave
    }

    var body: some View {
        Form {
            Section {
                Toggle("Enable Rule", isOn: $rule.isEnabled)
                    .accessibilityIdentifier("mitm.rule.enabled")
                TextField("Author", text: $rule.author)
                    .accessibilityIdentifier("mitm.rule.author")
                TextField("Description", text: $rule.description, axis: .vertical)
                    .lineLimit(1...6)
                    .accessibilityIdentifier("mitm.rule.description")
            }

            Section("URL Regex") {
                field("URL Regex", text: $rule.url, id: "url", error: urlError)
            }

            Section {
                Picker("Action", selection: $rule.action) {
                    ForEach(MitmRewriteRule.Action.allCases) { action in
                        Text(action.title).tag(action)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("mitm.rule.action")
                .onChange(of: rule.action) { oldAction, newAction in
                    if newAction.usesScript && !oldAction.usesScript && rule.script.isEmpty {
                        rule.script = "function rewrite(message) {\n    return message\n}"
                    }
                }
            }

            if rule.action.usesScript {
                Section {
                    YAMLCodeEditor(text: $rule.script, isEditable: true)
                        .frame(minHeight: 160)
                        .accessibilityLabel(Text("JavaScript"))
                        .accessibilityIdentifier("mitm.rule.script")
                    if let error = currentValidation?.scriptError {
                        MitmFieldError(message: error)
                            .accessibilityIdentifier("mitm.rule.script.error")
                    }
                } header: {
                    Text("JavaScript")
                }
                Section("Allowed Network Hosts") {
                    field("One host per line", text: $networkHostsText, id: "networkHosts", error: nil)
                }
            }

            if rule.action.usesPatternReplacement {
                Section {
                    field("Old Pattern", text: $rule.old, id: "old", error: currentValidation?.oldError)
                } header: {
                    Text("Old Pattern")
                } footer: {
                    switch rule.action {
                    case .requestHeader, .responseHeader:
                        Text("Leave empty to match each header line.")
                    default:
                        Text("Leave empty to match the entire body.")
                    }
                }
            }

            if rule.action.usesNewValue {
                Section {
                    field(rule.action.newFieldTitle, text: $rule.new, id: "new", error: replacementError)
                } header: {
                    Text(rule.action.newFieldTitle)
                }
            }
        }
        .proxyCatForm()
        .navigationTitle("Rewrite Rule")
        .proxyCatInlineTitle()
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            FormSaveToolbar(
                isWorking: false,
                canSave: (!rule.isEnabled || currentValidation != nil) && urlError == nil
                    && currentValidation?.oldError == nil && currentValidation?.scriptError == nil
                    && replacementError == nil,
                saveIdentifier: "mitm.rule.save",
                onCancel: { dismiss() },
                onSave: {
                    var saved = rule
                    if saved.action.usesScript {
                        saved.networkHosts = networkHostsText.split { $0.isWhitespace || $0 == "," }.map(String.init)
                    } else {
                        saved.script = ""
                        saved.networkHosts = []
                    }
                    onSave(saved)
                    dismiss()
                }
            )
        }
        .task(id: validationInputs) {
            guard let inputs = validationInputs else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch { return }
            let result = await Task.detached(priority: .userInitiated) {
                Validation(
                    inputs: inputs,
                    urlError: Self.patternError(inputs.url),
                    oldError: Self.patternError(inputs.old),
                    scriptError: inputs.script.flatMap(Self.scriptError)
                )
            }.value
            if !Task.isCancelled { validation = result }
        }
    }

    @ViewBuilder
    private func field(
        _ title: LocalizedStringKey, text: Binding<String>, id: String, error: String?
    ) -> some View {
        TextField(title, text: text, axis: .vertical)
            .font(.body.monospaced())
            .lineLimit(1...6)
            .proxyCatUncapitalizedInput()
            .autocorrectionDisabled()
            .accessibilityIdentifier("mitm.rule.\(id)")
        if let error {
            MitmFieldError(message: error)
                .accessibilityIdentifier("mitm.rule.\(id).error")
        }
    }

    private var urlPattern: String {
        rule.url.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationInputs: ValidationInputs? {
        guard rule.isEnabled else { return nil }
        return ValidationInputs(
            url: urlPattern,
            old: rule.action.usesPatternReplacement ? rule.old : "",
            script: rule.action.usesScript ? rule.script : nil
        )
    }

    private var currentValidation: Validation? {
        validation?.inputs == validationInputs ? validation : nil
    }

    private var urlError: String? {
        if urlPattern.isEmpty { return String(localized: "URL pattern cannot be empty.") }
        return currentValidation?.urlError
    }

    private var replacementError: String? {
        guard rule.isEnabled, rule.action.requiresNewValue,
              rule.new.isEmpty else { return nil }
        return String(localized: "Replacement value cannot be empty.")
    }

    private nonisolated static func patternError(_ pattern: String) -> String? {
        guard !pattern.isEmpty else { return nil }
        do {
            try LibmihomoBridge.validateMitmRulePattern(pattern)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    private nonisolated static func scriptError(_ script: String) -> String? {
        do {
            try LibmihomoBridge.validateMitmRuleScript(script)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}
