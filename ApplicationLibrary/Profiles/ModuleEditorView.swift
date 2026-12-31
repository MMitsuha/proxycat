import Library
import SwiftUI

struct ModuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ProfileStore.self) private var profiles
    private let store = ModuleStore.shared
    private let remote: Bool
    @State private var draft: SurgeModule
    @State private var preview: SurgeReview?
    @State private var validatedSource: String?
    @State private var parameterError: String?
    @State private var change: ModuleChange?
    @State private var preparing = false
    @State private var validating = false
    @State private var error: String?
    @State private var downloading = false
    @State private var address: String

    init(module: SurgeModule, remote: Bool) {
        self.remote = remote
        _draft = State(initialValue: module)
        _address = State(initialValue: module.url)
    }

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $draft.name).accessibilityIdentifier("module.name")
                Picker("Profile", selection: $draft.profileID) {
                    Text("All Profiles").tag(nil as UUID?)
                    ForEach(profiles.profiles) { profile in
                        Text(verbatim: profile.name).tag(Optional(profile.id))
                    }
                }
                Toggle("Enabled", isOn: $draft.enabled).accessibilityIdentifier("module.enabled")
            }
            if remote {
                Section("URL") {
                    TextField("URL", text: $address, axis: .vertical)
                        .proxyCatKeyboard(.url)
                        .proxyCatUncapitalizedInput()
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("module.url")
                    Button {
                        downloading = true
                    } label: {
                        if downloading { ProgressView() } else { Label("Download", systemImage: "arrow.down.circle") }
                    }
                    .disabled(downloading || address.isEmpty)
                    .accessibilityIdentifier("module.download")
                    Toggle("Automatic Updates", isOn: $draft.automaticallyUpdates)
                }
            }
            Section {
                TextEditor(text: $draft.source)
                    .font(.body.monospaced())
                    .autocorrectionDisabled()
                    .proxyCatUncapitalizedInput()
                    .frame(minHeight: 178)
                    .accessibilityLabel("Source")
                    .accessibilityIdentifier("module.source")
                Button {
                    validating = true
                } label: {
                    Label("Validate", systemImage: preview == nil ? "checkmark.circle" : "checkmark.circle.fill")
                }
                .disabled(draft.source.isEmpty)
                .accessibilityIdentifier("module.validate")
            } header: {
                Text(verbatim: "Surge · .sgmodule")
            } footer: {
                Text("Supports [Rule], [MITM] and [Header Rewrite]. Scripts and unsupported sections are rejected.")
            }
            if let preview {
                if !preview.description.isEmpty { Text(verbatim: preview.description).foregroundStyle(.secondary) }
                if !preview.arguments.isEmpty {
                    Section("Module Parameters") {
                        ForEach(preview.arguments.keys.sorted(), id: \.self) { name in
                            TextField(
                                name,
                                text: Binding(
                                    get: { draft.values[name] ?? preview.arguments[name] ?? "" },
                                    set: { draft.values[name] = $0 })
                            )
                            .proxyCatUncapitalizedInput()
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("module.parameter.\(name)")
                        }
                    }
                }
                if let parameterError {
                    ProxyCatInlineErrorBanner(message: parameterError)
                } else {
                    permissions(preview)
                    ModulePermissionSections(review: preview)
                }
            }
        }
        .proxyCatForm()
        .disabled(preparing || downloading || validating)
        .navigationTitle("Surge Module")
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { preparing = true }
                    .disabled(
                        preparing || downloading || validating || draft.source.isEmpty
                            || (remote && address != draft.url)
                    )
                    .accessibilityIdentifier("module.save")
            }
        }
        .onChange(of: draft.source) {
            guard validatedSource != draft.source else { return }
            preview = nil
            parameterError = nil
            draft.values.removeAll()
        }
        .task(id: draft.values) {
            guard !draft.source.isEmpty else { return }
            do {
                if preview != nil { try await Task.sleep(for: .milliseconds(180)) }
                _ = try await inspect()
            } catch {
                if !Task.isCancelled && preview != nil { parameterError = error.localizedDescription }
            }
        }
        .task(id: validating) {
            guard validating else { return }
            defer { validating = false }
            do { _ = try await inspect() } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .task(id: downloading) {
            guard downloading else { return }
            defer { downloading = false }
            do {
                var candidate = draft
                candidate.url = address.trimmingCharacters(in: .whitespacesAndNewlines)
                candidate = try await store.download(candidate)
                try Task.checkCancellation()
                draft = candidate
                address = candidate.url
                _ = try await inspect()
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .task(id: preparing) {
            guard preparing else { return }
            defer { preparing = false }
            await prepareSave()
        }
        .sheet(item: $change) { change in
            ModuleReviewSheet(change: change) {
                try await store.save(draft)
                dismiss()
            }
        }
        .errorAlert($error, title: "Action failed")
    }

    @ViewBuilder private func permissions(_ info: SurgeReview) -> some View {
        Section("Permissions") {
            if !info.rules.isEmpty {
                Toggle("Allow Routing Rules", isOn: $draft.allowPolicy).accessibilityIdentifier("module.allowPolicy")
            }
            if info.needsHTTPS {
                Toggle("Allow HTTPS Rewriting", isOn: $draft.allowHTTPS).accessibilityIdentifier("module.allowHTTPS")
                NavigationLink("MITM Certificate") { MitmCertificateSettingsView() }
            }
        }
    }

    private func inspect() async throws -> SurgeReview {
        let snapshot = draft
        let result = try await store.previewAsync(snapshot)
        guard snapshot.source.utf8.elementsEqual(draft.source.utf8),
            SurgeModule.sameValues(snapshot.values, draft.values)
        else { throw CancellationError() }
        parameterError = nil
        validatedSource = draft.source
        preview = result
        if draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.name = result.name.isEmpty ? "Surge" : result.name
        }
        return result
    }

    private func prepareSave() async {
        do {
            let info = try await inspect()
            if draft.enabled {
                if info.needsHTTPS {
                    guard draft.allowHTTPS else { throw ApprovalError.https }
                    let status = try await Task.detached(priority: .userInitiated) {
                        try SurgeCertificate.status(createIfNeeded: false)
                    }.value
                    try Task.checkCancellation()
                    guard status.trusted else { throw ApprovalError.certificate }
                    draft.caFingerprint = status.fingerprint
                } else {
                    draft.allowHTTPS = false
                    draft.caFingerprint = ""
                }
                if info.rules.isEmpty {
                    draft.allowPolicy = false
                } else if !draft.allowPolicy {
                    throw ApprovalError.routing
                }
            } else {
                draft.clearGrants()
            }
            var modules = store.modules
            if let index = modules.firstIndex(where: { $0.id == draft.id }) {
                modules[index] = draft
            } else {
                modules.append(draft)
            }
            let candidate = ModuleChange(before: store.modules, after: modules)
            if candidate.needsReview { change = candidate } else { await commit() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func commit() async {
        do {
            try await store.save(draft)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private enum ApprovalError: LocalizedError {
    case https, routing, certificate
    var errorDescription: String? {
        switch self {
        case .https: String(localized: "Approve HTTPS rewriting before enabling this module.")
        case .routing: String(localized: "Approve routing rules before enabling this module.")
        case .certificate: String(localized: "Install and trust the local MITM certificate first.")
        }
    }
}
