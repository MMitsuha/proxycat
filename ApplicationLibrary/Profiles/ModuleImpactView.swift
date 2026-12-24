import Library
import SwiftUI

struct ModuleImpactView: View {
    private let store = ModuleStore.shared
    @State private var report: [ModuleImpact] = []
    @State private var catalog: [MitmModule]?
    @State private var query = ""
    @State private var confirmingPause = false
    @State private var error: String?

    var body: some View {
        List {
            if let message = store.loadError {
                ProxyCatInlineErrorBanner(message: message)
            } else if store.modules.isEmpty {
                ProxyCatEmptyState(title: "No Modules", systemImage: "puzzlepiece.extension")
            } else {
                if query.isEmpty { controls }
                if catalog != store.modules { ProgressView() }
                if catalog != nil { results }
            }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle("Module Permissions & Impact")
        .proxyCatInlineTitle()
        .searchable(text: $query, prompt: "Search modules or hosts")
        .task(id: store.modules) { await analyze() }
        .errorAlert($error, title: "Action failed", hapticFeedback: true)
    }

    private var controls: some View {
        let paused = store.pausedModuleIDs
        return Section {
            if store.modules.contains(where: \.enabled) {
                Button { confirmingPause = true } label: {
                    Label("Pause All Modules", systemImage: "pause.circle")
                }
                .accessibilityIdentifier("modules.impact.pauseAll")
                .confirmationDialog("Pause All Modules?", isPresented: $confirmingPause, titleVisibility: .visible) {
                    Button("Pause All Modules") { run(store.pauseEnabledModules) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This disables enabled modules for all profiles. You can resume them here, even after restarting the app.")
                }
            }
            if !paused.isEmpty {
                Button { run(store.resumePausedModules) } label: {
                    LabeledContent {
                        Text(paused.count.formatted())
                    } label: {
                        Label("Resume Paused Modules", systemImage: "play.circle")
                    }
                }
                .accessibilityIdentifier("modules.impact.resume")
            }
            if !report.isEmpty && catalog == store.modules {
                NavigationLink {
                    ModuleResourceRanking(report: report)
                } label: {
                    Label("Source & Cached Resources", systemImage: "externaldrive")
                }
            }
        } footer: {
            if !paused.isEmpty {
                Text("Resuming skips modules you edited or switched manually after pausing.")
            }
        }
    }

    @ViewBuilder private var results: some View {
        let matches = report.filter { impact in
            guard !query.isEmpty else { return true }
            let search = { (value: String) in value.localizedCaseInsensitiveContains(query) }
            return search(impact.module.name) || impact.networkHosts.contains(where: search)
                || impact.downloadHosts.contains(where: search)
                || impact.overlaps.contains(where: search)
                || impact.details?.scopes.contains { $0.domains.contains(where: search) || $0.exclude.contains(where: search) } == true
                || impact.details?.hostOverrides.contains(where: search) == true
                || impact.details?.bypass.contains(where: search) == true
        }
        let enabled = matches.filter { $0.order != nil }
        let disabled = matches.filter { $0.order == nil }
        let paused = store.pausedModuleIDs
        if matches.isEmpty {
            ContentUnavailableView.search(text: query)
        }
        if !enabled.isEmpty {
            Section {
                ForEach(enabled) { impact in row(impact, paused: false) }
            } header: {
                Text("Execution Order")
            } footer: {
                Text("Rewrites run in this order before profile rules. Shared hosts can have different URL patterns or phases.")
            }
        }
        if !disabled.isEmpty {
            Section("Disabled") {
                ForEach(disabled) { impact in row(impact, paused: paused.contains(impact.id)) }
            }
        }
        if query.isEmpty {
            Section("App Notifications") { ScriptNotificationPermissionRow() }
        }
    }

    private func row(_ impact: ModuleImpact, paused: Bool) -> some View {
        NavigationLink {
            Group {
                if catalog != store.modules {
                    ProgressView()
                } else if let current = report.first(where: { $0.id == impact.id }) {
                    ModuleImpactDetail(impact: current)
                } else {
                    Text("Unavailable")
                }
            }
            .task(id: store.modules) { await analyze() }
        } label: {
            HStack(spacing: 12) {
                if let order = impact.order {
                    Text(order.formatted())
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.tint)
                        .frame(minWidth: ProxyCatUI.iconTileSize)
                } else {
                    ProxyCatIconTile(systemImage: paused ? "pause.circle" : "power", tint: .secondary)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: impact.module.name)
                    if paused {
                        Text("Paused").font(.caption).foregroundStyle(.secondary)
                    }
                    if let domain = impact.overlaps.first ?? impact.details?.scopes.first?.domains.first ?? impact.networkHosts.first {
                        Text(verbatim: domain).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                    if !impact.overlaps.isEmpty {
                        Label("Possible Host Overlap", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if impact.details == nil || store.refreshErrors[impact.id] != nil || !impact.module.warnings.isEmpty {
                        Label("Warnings", systemImage: "exclamationmark.circle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
            }
        }
        .accessibilityIdentifier("modules.impact.\(impact.id.uuidString)")
    }

    private func analyze() async {
        let snapshot = store.modules
        guard snapshot != catalog, store.loadError == nil else { return }
        guard let results = try? await ModuleImpact.analyze(snapshot), !Task.isCancelled,
              snapshot == store.modules else { return }
        report = results
        catalog = snapshot
    }

    private func run(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
    }
}

private struct ModuleImpactDetail: View {
    let impact: ModuleImpact
    private let store = ModuleStore.shared
    @Environment(CommandClient.self) private var client
    @State private var editing: MitmModule?
    @State private var jobs: [ScriptJobInfo]?
    @State private var jobError: String?

    var body: some View {
        Form {
            Section {
                if let order = impact.order {
                    LabeledContent("Execution Order", value: order.formatted())
                } else {
                    Text("Disabled").foregroundStyle(.secondary)
                }
                if let message = store.refreshErrors[impact.id] {
                    ProxyCatInlineErrorBanner(message: message)
                }
                if let changes = store.pendingReviews[impact.id] {
                    ModuleChangesLink(changes: changes)
                }
                if !impact.module.warnings.isEmpty {
                    LabeledContent("Warnings", value: impact.module.warnings.count.formatted())
                }
            }
            ModulePermissionSections(impact: impact)
            if client.isConnected {
                Section("Jobs in Connected VPN") {
                    if let jobs {
                        if jobs.isEmpty { Text("None").foregroundStyle(.secondary) }
                        ForEach(jobs) { job in
                            LabeledContent(job.rawName ?? job.name, value: job.cron ?? job.kind ?? "")
                        }
                    } else if let jobError {
                        ProxyCatInlineErrorBanner(message: jobError)
                    } else {
                        ProgressView()
                    }
                }
                .task(id: impact.module) {
                    jobs = nil
                    jobError = nil
                    do {
                        let available = try await client.listScriptJobs()
                        guard !Task.isCancelled else { return }
                        jobs = available.filter { $0.moduleID.flatMap(UUID.init(uuidString:)) == impact.id }
                    } catch {
                        if !Task.isCancelled { jobError = error.localizedDescription }
                    }
                }
            }
        }
        .proxyCatForm()
        .navigationTitle(Text(verbatim: impact.module.name))
        .proxyCatInlineTitle()
        .toolbar {
            Button("Edit") { editing = store.modules.first { $0.id == impact.id } }
                .accessibilityIdentifier("modules.impact.edit")
        }
        .sheet(item: $editing) { module in
            NavigationStack { ModuleEditorView(module: module, remote: !module.url.isEmpty) }
            #if os(macOS)
            .frame(minWidth: 580, idealWidth: 680, minHeight: 460, idealHeight: 580)
            #endif
        }
    }
}

private struct ModuleResourceRanking: View {
    let report: [ModuleImpact]

    var body: some View {
        List {
            Section {
                ForEach(report.sorted { $0.resourceBytes > $1.resourceBytes }) { impact in
                    LabeledContent(impact.module.name, value: ByteFormatter.fileSize(impact.resourceBytes))
                }
            } footer: {
                Text("Includes source, scripts and files before deduplication. Shared resources count toward each module that references them.")
            }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle("Source & Cached Resources")
        .proxyCatInlineTitle()
    }
}
