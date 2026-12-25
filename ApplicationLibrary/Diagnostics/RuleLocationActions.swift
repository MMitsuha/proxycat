import Library
import SwiftUI

struct RuleLocationActions: View {
    let profile: Profile
    let rule: RuleTestResult.Location
    let test: RuleTestCase

    @Environment(ProfileStore.self) private var store
    @State private var pending: Action?
    @State private var sheet: Editor?
    @State private var loading = false
    @State private var error: String?

    private enum Action { case yaml, policy }
    private struct Editor: Identifiable {
        let id = UUID()
        let action: Action
        let draft: RuleLocationDraft
    }

    var body: some View {
        if !rule.module && rule.line > 0 {
            HStack(spacing: 14) {
                Button { request(.yaml) } label: {
                    Text("YAML · Line \(rule.line)")
                }
                .accessibilityIdentifier("ruleTest.openYAML")
                if !rule.text.uppercased().hasPrefix("SUB-RULE,") {
                    Button("Change Policy") { request(.policy) }
                        .accessibilityIdentifier("ruleTest.changePolicy")
                }
                if loading { ProgressView().controlSize(.small) }
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .disabled(loading)
            .alert("Edit Remote Profile?", isPresented: Binding(
                get: { pending != nil },
                set: { if !$0 { pending = nil } }
            ), presenting: pending) { action in
                Button("Cancel", role: .cancel) {}
                Button("Continue Editing") { open(action) }
            } message: { _ in
                Text("The next update will overwrite your local changes to this profile.")
            }
            .errorAlert($error, title: "Action failed", hapticFeedback: true)
            .sheet(item: $sheet) { editor in
                NavigationStack {
                    switch editor.action {
                    case .yaml:
                        ProfileEditorView(draft: editor.draft)
                    case .policy:
                        RulePolicyEditor(draft: editor.draft, test: test)
                    }
                }
                #if os(macOS)
                .frame(minWidth: 640, idealWidth: 720, minHeight: 460, idealHeight: 530)
                #endif
            }
        }
    }

    private func request(_ action: Action) {
        if profile.remoteURL != nil { pending = action } else { open(action) }
    }

    private func open(_ action: Action) {
        loading = true
        Task {
            defer { loading = false }
            do {
                let draft = try await store.ruleDraft(for: profile, rule: rule)
                if action == .policy && draft.policy.isEmpty {
                    error = String(localized: "This rule cannot be changed safely. Edit it in YAML.")
                    return
                }
                sheet = Editor(action: action, draft: draft)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct RulePolicyEditor: View {
    let draft: RuleLocationDraft
    let test: RuleTestCase
    @Environment(ProfileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var target: String
    @State private var saving = false
    @State private var error: String?
    @State private var preview: (before: RuleTestResult, after: RuleTestResult)?
    @State private var previewFailed = false

    init(draft: RuleLocationDraft, test: RuleTestCase) {
        self.draft = draft
        self.test = test
        _target = State(initialValue: draft.policy)
    }

    var body: some View {
        Form {
            Section("YAML · Line \(draft.rule.line)") {
                Text(verbatim: draft.rule.text)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
            }
            Picker("Policy", selection: $target) {
                if !draft.choices.contains(draft.policy) {
                    Text(verbatim: draft.policy).tag(draft.policy)
                }
                ForEach(draft.choices, id: \.self) { name in
                    Text(verbatim: name).tag(name)
                }
            }
            .disabled(saving)
            .accessibilityIdentifier("ruleTest.target")
            if target != draft.policy {
                Section("Offline Preview") {
                    if let preview {
                        outcome("Before change", preview.before)
                        outcome("After change", preview.after)
                    } else if previewFailed {
                        Text("Comparison unavailable").foregroundStyle(.secondary)
                    } else {
                        ProgressView()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Change Policy")
        .task(id: target) {
            preview = nil
            previewFailed = false
            guard target != draft.policy else { return }
            do {
                try await Task.sleep(for: .milliseconds(150))
                let pair = try await draft.preview(target: target, test: test)
                try Task.checkCancellation()
                preview = pair
            } catch {
                if !Task.isCancelled { previewFailed = true }
            }
        }
        .interactiveDismissDisabled(saving)
        .toolbar {
            FormSaveToolbar(isWorking: saving, canSave: !saving && target != draft.policy,
                            onCancel: { dismiss() }, onSave: save)
        }
        .errorAlert($error, title: "Save failed", hapticFeedback: true)
    }

    private func outcome(_ label: LocalizedStringKey, _ result: RuleTestResult) -> some View {
        LabeledContent(label) {
            HStack(spacing: 6) {
                if !result.isConclusive { Text("Inconclusive").foregroundStyle(.orange) }
                Text(verbatim: result.policy)
                if let position = result.match?.position { Text(verbatim: "#\(position)") }
            }
        }
    }

    private func save() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await store.saveRulePolicy(target, in: draft)
                HapticFeedback.success.play()
                dismiss()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
