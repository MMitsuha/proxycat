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
        case .responseHeader: return "Response Header"
        case .responseBody: return "Response Body"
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
        case .reject, .reject200, .rejectImg, .rejectDict, .rejectArray:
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
            }
            Spacer()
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
    private struct Patterns: Equatable, Sendable {
        let url: String
        let old: String
    }

    private struct Validation: Sendable {
        let patterns: Patterns
        let urlError: String?
        let oldError: String?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var rule: MitmRewriteRule
    @State private var validation: Validation?
    let onSave: (MitmRewriteRule) -> Void

    init(rule: MitmRewriteRule, onSave: @escaping (MitmRewriteRule) -> Void) {
        _rule = State(initialValue: rule)
        self.onSave = onSave
    }

    var body: some View {
        Form {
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

            if rule.action.requiresNewValue {
                Section {
                    field(rule.action.newFieldTitle, text: $rule.new, id: "new", error: replacementError)
                } header: {
                    Text(rule.action.newFieldTitle)
                }
            }
        }
        .proxyCatForm()
        .navigationTitle("Rewrite Rule")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            FormSaveToolbar(
                isWorking: false,
                canSave: currentValidation != nil && urlError == nil
                    && currentValidation?.oldError == nil && replacementError == nil,
                onCancel: { dismiss() },
                onSave: {
                    onSave(rule)
                    dismiss()
                }
            )
        }
        .task(id: patterns) {
            let inputs = patterns
            do {
                try await Task.sleep(for: .milliseconds(150))
            } catch { return }
            let result = await Task.detached(priority: .userInitiated) {
                Validation(
                    patterns: inputs,
                    urlError: Self.patternError(inputs.url),
                    oldError: Self.patternError(inputs.old)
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
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("mitm.rule.\(id)")
        if let error {
            MitmFieldError(message: error)
                .accessibilityIdentifier("mitm.rule.\(id).error")
        }
    }

    private var patterns: Patterns {
        Patterns(
            url: rule.url.trimmingCharacters(in: .whitespacesAndNewlines),
            old: rule.action.usesPatternReplacement ? rule.old : ""
        )
    }

    private var currentValidation: Validation? {
        validation?.patterns == patterns ? validation : nil
    }

    private var urlError: String? {
        if patterns.url.isEmpty { return String(localized: "URL pattern cannot be empty.") }
        return currentValidation?.urlError
    }

    private var replacementError: String? {
        guard rule.action.requiresNewValue,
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
}
