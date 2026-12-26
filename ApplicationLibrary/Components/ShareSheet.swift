import SwiftUI

/// Identifiable wrapper so any exported or temporary file URL can drive `.sheet(item:)`.
struct ShareFileItem: Identifiable, Sendable {
    let id = UUID()
    let url: URL
}
#if os(macOS)
struct ShareSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(url.lastPathComponent, systemImage: "doc")
            HStack {
                ShareLink(item: url)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 320)
    }
}

#else
import UIKit

// MARK: - Share sheet bridge

struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
