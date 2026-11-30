import SwiftUI

/// Standard Cancel / Save trailing toolbar shared by the sheet-based
/// editors. Keeps the "spinner replaces the Save button while working"
/// and "Cancel is disabled during a save" rules in one place.
struct FormSaveToolbar: ToolbarContent {
    var isWorking: Bool
    var canSave: Bool
    var saveSystemImage: String = "checkmark.circle"
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .proxyCatLeading) {
            Button("Cancel", action: onCancel)
                .disabled(isWorking)
        }
        #if os(macOS)
        ToolbarItem(placement: .confirmationAction) {
            saveControl
        }
        #else
        ToolbarItem(placement: .proxyCatTrailing) {
            saveControl
        }
        #endif
    }

    @ViewBuilder
    private var saveControl: some View {
        if isWorking {
            ProgressView()
        } else {
            Button(action: onSave) {
                Label("Save", systemImage: saveSystemImage)
            }
            .disabled(!canSave)
            #if os(macOS)
            .keyboardShortcut("s")
            #endif
        }
    }
}
