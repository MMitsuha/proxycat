import Library
import SwiftUI

/// Shared by the saved catalog and the editor's latest validated draft.
struct ModulePermissionSections: View {
    let impact: ModuleImpact

    var body: some View {
        let module = impact.module
        if !impact.overlaps.isEmpty {
            Section {
                ModuleHostRow(title: "Possible Host Overlap", hosts: impact.overlaps)
            } footer: {
                Text("Another enabled module covers these hosts on overlapping ports. A shared host alone does not prove both rules match.")
            }
        }
        Section("Permissions") {
            ModuleHostRow(title: "Allowed Network Hosts", hosts: impact.networkHosts)
            flag("Allow Routing, Host Changes and Proxy Selection", module.allowPolicy)
            flag("Allow Network Status and Mode Changes", module.allowPolicy && module.allowControl)
            flag("Automatic QUIC Fallback", module.autoQUIC)
            if !module.url.isEmpty { flag("Automatic Updates", module.automaticallyUpdates && !module.allowPolicy) }
        }
        if let details = impact.details {
            Section("Traffic Scope") {
                if module.scripts.count < module.scriptURLs.count || module.files.count < module.fileURLs.count {
                    Label("Download missing resources to see the full scope.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ModuleHostRow(title: "Rewrite Hosts & Ports", hosts: details.scopes.flatMap { scope in
                    scope.domains.map(scope.endpoint)
                })
                let exclusions = details.scopes.flatMap { scope in scope.exclude.map(scope.endpoint) }
                if !exclusions.isEmpty {
                    ModuleHostRow(title: "Excluded Hosts", hosts: exclusions)
                }
                if !details.bypass.isEmpty {
                    ModuleHostRow(title: "MITM Bypass", hosts: details.bypass)
                }
                if !details.hostOverrides.isEmpty {
                    ModuleHostRow(title: "Host Overrides", hosts: details.hostOverrides)
                }
            }
            Section("Declared Capabilities") {
                LabeledContent("Rewrite Rules", value: details.ruleCount.formatted())
                LabeledContent("Script Rules", value: details.scriptRuleCount.formatted())
                LabeledContent("Script Jobs", value: details.jobCount.formatted())
                LabeledContent("Routing Rules", value: details.routeCount.formatted())
                LabeledContent("Panels", value: module.panels.count.formatted())
            }
        } else {
            Section("Traffic Scope") {
                Label("Scope unavailable. Validate the module in the editor.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
        }
        Section {
            ModuleHostRow(title: "Download Hosts", hosts: impact.downloadHosts)
            LabeledContent("Scripts", value: "\(module.scripts.count) / \(module.scriptURLs.count)")
            LabeledContent("Files", value: "\(module.files.count) / \(module.fileURLs.count)")
            LabeledContent("Source & Cached Resources", value: ByteFormatter.fileSize(impact.resourceBytes))
        } footer: {
            Text("Counts show cached and referenced resources. Downloading a resource does not grant scripts network access.")
        }
    }

    private func flag(_ label: LocalizedStringKey, _ allowed: Bool) -> some View {
        LabeledContent {
            if allowed { Text("On") } else { Text("Off") }
        } label: {
            Text(label)
        }
    }
}

private struct ModuleHostRow: View {
    let title: LocalizedStringKey
    let hosts: [String]

    var body: some View {
        if hosts.isEmpty {
            LabeledContent { Text("None") } label: { Text(title) }
        } else if hosts.count <= 3 {
            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                Text(verbatim: hosts.joined(separator: "\n"))
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        } else {
            NavigationLink {
                ModuleHostList(title: title, hosts: hosts)
            } label: {
                LabeledContent(title, value: hosts.count.formatted())
            }
        }
    }
}

private struct ModuleHostList: View {
    let title: LocalizedStringKey
    let hosts: [String]
    @State private var query = ""

    var body: some View {
        let matches = query.isEmpty ? hosts : hosts.filter { $0.localizedCaseInsensitiveContains(query) }
        List {
            ForEach(Array(matches.enumerated()), id: \.offset) { _, host in
                Text(verbatim: host).font(.callout.monospaced()).textSelection(.enabled)
            }
            if matches.isEmpty { ContentUnavailableView.search(text: query) }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle(title)
        .proxyCatInlineTitle()
        .proxyCatSearchable(text: $query)
    }
}

struct ModuleChangesLink: View {
    let changes: ModuleAuthorizationChanges

    var body: some View {
        NavigationLink {
            ModuleChangesView(changes: changes)
        } label: {
            Label("Authorization Changes", systemImage: "checkmark.shield")
        }
        .accessibilityIdentifier("module.impact.changes")
    }
}

struct ModuleChangesView: View {
    let changes: ModuleAuthorizationChanges

    var body: some View {
        List {
            if changes.scopeChanged {
                Text("The module’s permissions, traffic scope or triggers changed.")
            }
            if changes.resourcesChanged {
                Text("The module source URL or resource URLs changed. Review the addresses in the editor.")
            }
            if !changes.added.isEmpty {
                Section("Added") {
                    ForEach(changes.added, id: \.self) { item in change(item) }
                }
            }
            if !changes.removed.isEmpty {
                Section("Removed") {
                    ForEach(changes.removed, id: \.self) { item in change(item) }
                }
            }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle("Authorization Changes")
        .proxyCatInlineTitle()
    }

    @ViewBuilder private func change(_ item: ModuleAuthorizationChanges.Item) -> some View {
        switch item {
        case .policy: Text("Allow Routing, Host Changes and Proxy Selection")
        case .control: Text("Allow Network Status and Mode Changes")
        case .quic: Text("Automatic QUIC Fallback")
        case .updates: Text("Automatic Updates")
        case .scriptRules: Text("Script Rules")
        case .jobs: Text("Script Jobs")
        case let .network(host): ModuleHostRow(title: "Allowed Network Hosts", hosts: [host])
        case let .download(host): ModuleHostRow(title: "Download Hosts", hosts: [host])
        case let .traffic(host): ModuleHostRow(title: "Rewrite Hosts & Ports", hosts: [host])
        case let .excluded(host): ModuleHostRow(title: "Excluded Hosts", hosts: [host])
        case let .bypass(host): ModuleHostRow(title: "MITM Bypass", hosts: [host])
        case let .override(host): ModuleHostRow(title: "Host Overrides", hosts: [host])
        }
    }
}
