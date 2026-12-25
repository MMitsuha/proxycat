import Library
import SwiftUI
#if os(macOS)
import AppKit

struct YAMLCodeEditor: NSViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var initialLine: Int? = nil

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        guard let textView = scrollView.documentView as? NSTextView else { return scrollView }
        textView.delegate = context.coordinator
        textView.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.textContainerInset = NSSize(width: 9, height: 8)
        textView.textContainer?.lineFragmentPadding = 0
        textView.string = text
        textView.isEditable = isEditable
        if let initialLine, let range = YAMLLine.range(initialLine, in: text) {
            DispatchQueue.main.async { [weak textView] in
                guard let textView, NSMaxRange(range) <= textView.string.utf16.count else { return }
                textView.setSelectedRange(range)
                textView.scrollRangeToVisible(range)
                textView.showFindIndicator(for: range)
            }
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            let length = text.utf16.count
            let location = min(selection.location, length)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
        }
        textView.isEditable = isEditable
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            text.wrappedValue = textView.string
        }
    }
}

#else
import UIKit

/// UIKit-backed monospaced text editor for YAML input. SwiftUI's
/// `TextEditor` rebuilds its underlying `UITextView` aggressively and
/// loses its scroll offset whenever the parent re-renders — which
/// happens on every keystroke in `ProfileEditorView` because the header
/// shows live char/line counts. Wrapping `UITextView` directly avoids
/// the scroll jump.
struct YAMLCodeEditor: UIViewRepresentable {
    @Binding var text: String
    var isEditable: Bool
    var initialLine: Int? = nil

    func makeUIView(context: Context) -> UITextView {
        let textView = YAMLTextView()
        textView.delegate = context.coordinator
        textView.font = UIFont.monospacedSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize,
            weight: .regular
        )
        textView.adjustsFontForContentSizeCategory = true
        textView.autocorrectionType = .no
        textView.autocapitalizationType = .none
        textView.smartDashesType = .no
        textView.smartQuotesType = .no
        textView.smartInsertDeleteType = .no
        textView.spellCheckingType = .no
        textView.keyboardType = .asciiCapable
        textView.backgroundColor = .clear
        textView.textColor = .label
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 9, bottom: 8, right: 9)
        textView.textContainer.lineFragmentPadding = 0
        textView.alwaysBounceVertical = true
        textView.text = text
        textView.isEditable = isEditable
        if let initialLine {
            textView.pendingSelection = YAMLLine.range(initialLine, in: text)
        }
        return textView
    }

    func updateUIView(_ textView: UITextView, context _: Context) {
        // Only assign when the external binding genuinely diverges — e.g.,
        // async YAML load on appear. Skipping equal assignments keeps the
        // cursor and scroll offset stable while the user is typing.
        if textView.text != text {
            let selection = textView.selectedRange
            textView.text = text
            let length = textView.text.utf16.count
            let safeLocation = min(selection.location, length)
            let safeLength = min(selection.location + selection.length, length) - safeLocation
            textView.selectedRange = NSRange(location: safeLocation, length: safeLength)
        }
        if textView.isEditable != isEditable {
            textView.isEditable = isEditable
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    final class Coordinator: NSObject, UITextViewDelegate {
        @Binding var text: String

        init(text: Binding<String>) {
            _text = text
        }

        func textViewDidChange(_ textView: UITextView) {
            (textView as? YAMLTextView)?.clearHighlight()
            text = textView.text
        }
    }
}

// Wait for the sheet to have a viewport, then reveal the match once.
// A selection alone is invisible while the software keyboard is hidden.
private final class YAMLTextView: UITextView {
    var pendingSelection: NSRange?
    private var highlighting = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard window != nil, !bounds.isEmpty, let range = pendingSelection else { return }
        pendingSelection = nil
        guard NSMaxRange(range) <= textStorage.length else { return }
        highlighting = true
        textStorage.addAttribute(.backgroundColor, value: UIColor.systemYellow.withAlphaComponent(0.32), range: range)
        selectedRange = range
        scrollRangeToVisible(range)
    }

    func clearHighlight() {
        guard highlighting else { return }
        highlighting = false
        textStorage.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: textStorage.length))
        typingAttributes.removeValue(forKey: .backgroundColor)
    }
}
#endif
