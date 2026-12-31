import Library
import SwiftUI

struct ProxyOptionPicker: View {
    let options: [ProxyNodeOption]
    let onSelect: (ProxyNodeOption) -> Void
    @State private var search = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List(options.filter { matches($0) }) { option in
            Button {
                onSelect(option)
                dismiss()
            } label: {
                Text(verbatim: option.key)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("node.add.\(option.key)")
        }
        .navigationTitle("Add Option")
        .proxyCatInlineTitle()
        .proxyCatSearchable(text: $search, prompt: "Search options")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
        }
    }

    private func matches(_ option: ProxyNodeOption) -> Bool {
        search.isEmpty || option.key.localizedCaseInsensitiveContains(search) || option.children.contains { matches($0) }
    }
}
