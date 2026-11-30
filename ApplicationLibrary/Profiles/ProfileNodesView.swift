import Library
import SwiftUI

struct ProfileNodesView: View {
    let profile: Profile
    @Environment(ProfileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: ProxyNodeCatalog?
    @State private var schema: [String: [ProxyNodeOption]] = [:]
    @State private var source = ""
    @State private var loadError: String?
    @State private var draft: NodeSelection?

    var body: some View {
        Group {
            if let catalog {
                List {
                    Section {
                        ForEach(catalog.nodes, id: \.["name"]) { node in
                            Button {
                                draft = NodeSelection(fields: node)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: node["name"] ?? "")
                                    Text(verbatim: [node["type"]?.uppercased(), node["server"]]
                                        .compactMap { $0 }.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("profileNode.\(node["name"] ?? "")")
                        }
                    } header: { Text(verbatim: profile.name) }
                }
                .overlay {
                    if catalog.nodes.isEmpty {
                        ContentUnavailableView(localizedTitle: "No local nodes", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                }
            } else if let loadError {
                ProxyCatLoadFailureView(message: loadError) { Task { await load() } }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Manage Nodes")
        .proxyCatInlineTitle()
        .toolbar {
            ToolbarItem(placement: .proxyCatLeading) { Button("Done") { dismiss() } }
            ToolbarItem(placement: .proxyCatTrailing) {
                Button {
                    draft = NodeSelection(fields: nil)
                } label: {
                    Label("Add Node", systemImage: "plus")
                }
                .disabled(catalog == nil)
            }
        }
        .task { await load() }
        .sheet(item: $draft) { selection in
            NavigationStack {
                ProxyNodeEditorView(original: selection.fields, groups: catalog?.groups ?? [], schema: schema) { fields, template, group in
                    let originalName = selection.fields?["name"]
                    let snapshot = source
                    let (yaml, updated) = try await Task.detached(priority: .userInitiated) {
                        let yaml = try ProxyNodeYAML.applying(
                            fields, to: snapshot, originalName: originalName, template: template, group: group
                        )
                        return (yaml, try ProxyNodeYAML.catalog(in: yaml))
                    }.value
                    try await store.updateContent(of: profile, yaml: yaml, expectedYAML: snapshot)
                    source = yaml
                    catalog = updated
                }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 460)
            #endif
        }
    }

    private func load() async {
        loadError = nil
        do {
            let yaml = try await ProfileStore.readYAML(of: profile)
            let (loaded, options) = try await Task.detached(priority: .userInitiated) {
                (try ProxyNodeYAML.catalog(in: yaml), try ProxyNodeYAML.optionSchema())
            }.value
            schema = options
            source = yaml
            catalog = loaded
        } catch {
            loadError = error.localizedDescription
        }
    }

    private struct NodeSelection: Identifiable {
        let id = UUID()
        let fields: [String: String]?
    }
}
