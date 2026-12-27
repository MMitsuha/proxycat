import SwiftUI

/// Standard Cancel / Save trailing toolbar shared by the sheet-based
/// editors. Keeps the "spinner replaces the Save button while working"
/// and "Cancel is disabled during a save" rules in one place.
struct FormSaveToolbar: ToolbarContent {
    var isWorking: Bool
    var canSave: Bool
    var saveSystemImage: String = "checkmark.circle"
    var saveIdentifier: String? = nil
    let onCancel: () -> Void
    let onSave: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .proxyCatLeading) {
            Button("Cancel", action: onCancel)
                .disabled(isWorking)
        }
        ToolbarItem(placement: Self.savePlacement) {
            saveControl
        }
    }

    private static var savePlacement: ToolbarItemPlacement {
        #if os(macOS)
        .confirmationAction
        #else
        .proxyCatTrailing
        #endif
    }

    @ViewBuilder
    private var saveControl: some View {
        if isWorking {
            ProgressView()
        } else {
            let button = Button(action: onSave) {
                Label("Save", systemImage: saveSystemImage)
            }
            .disabled(!canSave)
            #if os(macOS)
            .keyboardShortcut("s")
            #endif
            if let saveIdentifier {
                button.accessibilityIdentifier(saveIdentifier)
            } else {
                button
            }
        }
    }
}
