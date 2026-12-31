import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Shared visual tokens and view modifiers for every ApplicationLibrary screen.
enum ProxyCatUI {
    static let pageSpacing: CGFloat = 16
    static let pageHorizontalPadding: CGFloat = 16
    static let cardPadding: CGFloat = 16
    static let cardCornerRadius: CGFloat = 14
    fileprivate static let pageTopPadding: CGFloat = 12
    fileprivate static let pageBottomPadding: CGFloat = 24

    @MainActor
    static func copyToClipboard(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    #if os(macOS)
    static let pageBackground = Color(nsColor: .windowBackgroundColor)
    static let cardBackground = Color(nsColor: .controlBackgroundColor)
    static let editorBackground = Color(nsColor: .textBackgroundColor)
    #else
    static let editorBackground = Color(uiColor: .systemBackground)
    static let pageBackground = Color(uiColor: .systemGroupedBackground)
    static let cardBackground = Color(uiColor: .secondarySystemGroupedBackground)
    #endif
}

// MARK: - Page and card containers

struct ProxyCatCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(ProxyCatUI.cardPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: ProxyCatUI.cardCornerRadius, style: .continuous)
                    .fill(ProxyCatUI.cardBackground)
            )
    }
}

extension View {
    func proxyCatCard() -> some View {
        modifier(ProxyCatCard())
    }

    /// Standard padded, grouped page used by card-based screens.
    func proxyCatPage(
        topPadding: CGFloat = ProxyCatUI.pageTopPadding,
        bottomPadding: CGFloat = ProxyCatUI.pageBottomPadding
    ) -> some View {
        padding(.horizontal, ProxyCatUI.pageHorizontalPadding)
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(ProxyCatUI.pageBackground.ignoresSafeArea())
    }

    /// Keep native Forms but match the app's grouped page background.
    func proxyCatForm() -> some View {
        #if os(macOS)
        formStyle(.grouped)
        #else
        scrollContentBackground(.hidden)
            .background(ProxyCatUI.pageBackground.ignoresSafeArea())
        #endif
    }

    @ViewBuilder
    func proxyCatInlineTitle() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    @ViewBuilder
    func proxyCatUncapitalizedInput() -> some View {
        #if os(iOS)
        textInputAutocapitalization(.never)
        #else
        self
        #endif
    }

    @ViewBuilder
    func proxyCatKeyboard(_ kind: ProxyCatKeyboard) -> some View {
        #if os(iOS)
        keyboardType(kind.uiKeyboardType)
        #else
        self
        #endif
    }

    @ViewBuilder
    func proxyCatSheetFrame(
        minWidth: CGFloat,
        idealWidth: CGFloat? = nil,
        minHeight: CGFloat,
        idealHeight: CGFloat? = nil
    ) -> some View {
        #if os(macOS)
        frame(minWidth: minWidth, idealWidth: idealWidth, minHeight: minHeight, idealHeight: idealHeight)
        #else
        self
        #endif
    }

    @ViewBuilder
    func proxyCatSectionSpacing(_ spacing: CGFloat) -> some View {
        #if os(iOS)
        listSectionSpacing(spacing)
        #else
        self
        #endif
    }

    @ViewBuilder
    func proxyCatCompactSectionSpacing() -> some View {
        #if os(iOS)
        listSectionSpacing(.compact)
        #else
        self
        #endif
    }

    /// Confirmation shown before opening an editor on a URL-backed profile
    /// whose local modifications will be overwritten on the next refresh.
    func remoteProfileEditAlert<Item>(
        _ pending: Binding<Item?>,
        onContinue: @escaping (Item) -> Void
    ) -> some View {
        alert(
            "Edit Remote Profile?",
            isPresented: .isPresent(pending),
            presenting: pending.wrappedValue
        ) { item in
            Button("Cancel", role: .cancel) {}
            Button("Continue Editing") { onContinue(item) }
        } message: { _ in
            Text("The next update will overwrite your local changes to this profile.")
        }
    }

    @ViewBuilder
    func accessibilityIdentifier(if identifier: String?) -> some View {
        if let identifier {
            accessibilityIdentifier(identifier)
        } else {
            self
        }
    }
}

enum ProxyCatKeyboard: Sendable {
    case url, numberPad, decimalPad

    #if os(iOS)
    var uiKeyboardType: UIKeyboardType {
        switch self {
        case .url: .URL
        case .numberPad: .numberPad
        case .decimalPad: .decimalPad
        }
    }
    #endif
}

extension Binding where Value == Bool {
    @MainActor
    static func isPresent<T>(_ optional: Binding<T?>) -> Binding<Bool> {
        Binding(
            get: { optional.wrappedValue != nil },
            set: { if !$0 { optional.wrappedValue = nil } }
        )
    }
}

extension Label {
    /// In an iOS Form, the default style reserves a leading icon column
    /// even when the icon disappears against a prominent button's tint.
    func proxyCatFormActionLabel() -> some View {
        self
            #if os(iOS)
            .labelStyle(.titleOnly)
            #endif
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }
}

extension ToolbarItemPlacement {
    static var proxyCatLeading: Self {
        #if os(macOS)
        .cancellationAction
        #else
        .topBarLeading
        #endif
    }

    static var proxyCatTrailing: Self {
        #if os(macOS)
        .primaryAction
        #else
        .topBarTrailing
        #endif
    }
}

#if os(macOS)
extension ListStyle where Self == InsetListStyle {
    static var proxyCatGrouped: Self { .inset }
}
#else
extension ListStyle where Self == InsetGroupedListStyle {
    static var proxyCatGrouped: Self { .insetGrouped }
}
#endif

extension Sequence where Element: Hashable {
    func uniquedValues() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
