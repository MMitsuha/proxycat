import CoreTransferable
import SwiftUI

enum ProxyNodeFieldPolicy {
    private static let sensitiveKeywords = [
        "password", "secret", "private-key", "pre-shared-key", "preshared-key",
        "token", "uuid", "authorization", "psk", "cookie",
    ]
    private static let multilineKeys: Set<String> = [
        "certificate", "private-key", "config", "ca", "cert", "key",
    ]

    static func isSensitive(_ key: String) -> Bool {
        let lowercased = key.lowercased()
        return sensitiveKeywords.contains { lowercased.contains($0) }
    }

    static func isMultiline(_ key: String, value: String?) -> Bool {
        multilineKeys.contains(key) || value?.contains("\n") == true
    }
}

struct NodeShareLink: Transferable {
    let rawValue: String

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: { (text: String) in Self(rawValue: text) })
        ProxyRepresentation(importing: { (url: URL) in Self(rawValue: url.absoluteString) })
    }
}

struct ProxyOptionRow<Content: View>: View {
    let key: String
    let remove: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        HStack(spacing: 12) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            Button(role: .destructive, action: remove) {
                Image(systemName: "minus.circle")
                    .proxyNodeIconTarget()
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Remove \(key)"))
            .accessibilityIdentifier("node.remove.\(key)")
        }
    }
}

extension View {
    @ViewBuilder
    func proxyNodeRowInsets() -> some View {
        #if os(iOS)
        listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
        #else
        self
        #endif
    }

    func proxyNodeIconTarget() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44)
            .contentShape(.interaction, Rectangle())
        #else
        contentShape(.interaction, Rectangle())
        #endif
    }
}
