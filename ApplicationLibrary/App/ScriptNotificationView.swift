import Library
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct ScriptNotificationView: View {
    let tap: ScriptNotificationTap
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(verbatim: tap.title).font(.headline)
                    if !tap.body.isEmpty { Text(verbatim: tap.body).textSelection(.enabled) }
                }
                if let text = tap.text {
                    Section {
                        Text(verbatim: text).textSelection(.enabled)
                        Button {
                            #if os(macOS)
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                            #else
                            UIPasteboard.general.string = text
                            #endif
                            copied = true
                        } label: {
                            Label("Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                    }
                }
                if let link = tap.link {
                    Section {
                        Link(destination: link) {
                            Label {
                                Text(verbatim: link.absoluteString)
                            } icon: {
                                Image(systemName: "arrow.up.right.square")
                            }
                        }
                    }
                }
            }
            .proxyCatForm()
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, idealWidth: 540, minHeight: 320, idealHeight: 430)
        #endif
    }
}
