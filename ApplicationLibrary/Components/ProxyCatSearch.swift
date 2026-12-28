import SwiftUI
#if os(macOS)
import AppKit
#endif

extension View {
    @ViewBuilder
    func proxyCatSearchable(
        text: Binding<String>,
        prompt: LocalizedStringResource? = nil,
        alwaysVisible: Bool = false
    ) -> some View {
        #if os(macOS)
        // NSSearchToolbarItem animates its width during updateConstraints
        // on sidebar changes, re-entering layout on macOS. A regular toolbar
        // item keeps the native field without that expanding container.
        toolbar {
            ToolbarItem {
                ToolbarSearchField(text: text, prompt: prompt)
                    .frame(width: 180)
            }
        }
        #else
        searchable(
            text: text,
            placement: alwaysVisible ? .navigationBarDrawer(displayMode: .always) : .automatic,
            prompt: prompt.map { Text($0) }
        )
        #endif
    }
}

#if os(macOS)
private struct ToolbarSearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: LocalizedStringResource?

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.search(_:))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if let prompt {
            let label = String(localized: prompt)
            if field.placeholderString != label {
                field.placeholderString = label
                field.setAccessibilityLabel(label)
            }
        }
        // Replacing the editor contents while typing drops marked IME text.
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var text: Binding<String>

        init(text: Binding<String>) { self.text = text }

        @objc func search(_ sender: NSSearchField) {
            if text.wrappedValue != sender.stringValue { text.wrappedValue = sender.stringValue }
        }
    }
}
#endif
