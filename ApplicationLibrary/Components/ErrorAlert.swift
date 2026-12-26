import SwiftUI

/// `.errorAlert($message)` — shows an alert whenever `message` is non-nil
/// and clears it back to nil when dismissed. Replaces the
/// `alert(isPresented: .constant(message != nil))` pattern that several
/// views were duplicating verbatim.
public extension View {
    func errorAlert(
        _ message: Binding<String?>,
        title: LocalizedStringKey = "Error",
        hapticFeedback: Bool = false
    ) -> some View {
        alert(title, isPresented: .isPresent(message)) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
        } message: {
            Text(message.wrappedValue ?? "")
        }
        .onChange(of: message.wrappedValue != nil) { _, isPresented in
            if hapticFeedback && isPresented {
                HapticFeedback.error.play()
            }
        }
    }

    func errorAlert(
        _ message: String?,
        title: LocalizedStringKey = "Error",
        hapticFeedback: Bool = false,
        onDismiss: @escaping () -> Void
    ) -> some View {
        errorAlert(
            Binding(get: { message }, set: { if $0 == nil { onDismiss() } }),
            title: title,
            hapticFeedback: hapticFeedback
        )
    }
}
