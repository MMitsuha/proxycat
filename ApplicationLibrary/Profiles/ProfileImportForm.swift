import SwiftUI

/// Shared name validation and save lifecycle for profile imports.
struct ProfileImportForm<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    let name: String
    let saveSystemImage: String
    var canImport = true
    let save: (String) async throws -> Void
    var onFinish: () -> Void = {}
    @ViewBuilder let content: Content

    @State private var isSaving = false
    @State private var saveError: String?

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        Form { content }
            .disabled(isSaving)
            .interactiveDismissDisabled(isSaving)
            .proxyCatForm()
            .proxyCatInlineTitle()
            .toolbar {
                FormSaveToolbar(
                    isWorking: isSaving,
                    canSave: canImport && !trimmedName.isEmpty,
                    saveSystemImage: saveSystemImage,
                    onCancel: { dismiss() },
                    onSave: { Task { await submit() } }
                )
            }
            .errorAlert($saveError, title: "Save failed", hapticFeedback: true)
    }

    private func submit() async {
        guard !isSaving else { return }
        let name = trimmedName
        guard !name.isEmpty else {
            saveError = String(localized: "Profile name cannot be empty.")
            return
        }
        isSaving = true
        defer { isSaving = false }
        do {
            try await save(name)
            HapticFeedback.success.play()
            dismiss()
            onFinish()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
