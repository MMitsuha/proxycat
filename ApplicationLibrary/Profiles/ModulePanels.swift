import Library
import SwiftUI

struct ModulePanels: View {
    let modules: [MitmModule]
    let active: Bool

    var body: some View {
        let visible = modules.filter { $0.enabled && !$0.panels.isEmpty }
        if !visible.isEmpty {
            Section("Panels") {
                ForEach(visible) { module in
                    ForEach(module.panels) { panel in
                        ModulePanelRow(moduleID: module.id, moduleName: module.name, panel: panel, active: active)
                    }
                }
            }
        }
    }
}

private struct ModulePanelRow: View {
    private struct Output: Decodable {
        var title, content, icon, iconColor: String?

        enum CodingKeys: String, CodingKey {
            case title, content, icon
            case iconColor = "icon-color"
        }
    }

    @Environment(CommandClient.self) private var client
    @Environment(\.scenePhase) private var scenePhase
    let moduleID: UUID
    let moduleName: String
    let panel: ModulePanel
    let active: Bool
    @State private var output: Output?
    @State private var error: String?
    @State private var running = false
    @State private var lastStart: Date?
    @State private var manual = false

    private var canRun: Bool {
        active && !panel.job.isEmpty && scenePhase == .active && client.isConnected
    }

    var body: some View {
        let title = output?.title ?? panel.title
        let content = output?.content ?? panel.content
        let icon = output?.icon ?? panel.icon
        HStack(spacing: 12) {
            ProxyCatIconTile(systemImage: icon.isEmpty ? "rectangle.grid.2x2" : icon, tint: tint)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: moduleName).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: title.isEmpty ? panel.name : title).font(.headline)
                if !content.isEmpty {
                    Text(verbatim: content).font(.subheadline).textSelection(.enabled)
                }
                if let error {
                    Text(verbatim: error).font(.caption).foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            if !panel.job.isEmpty {
                Button { manual = true } label: {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                }
                .buttonStyle(.borderless)
                .help("Refresh")
                .disabled(!canRun || running)
            }
        }
        .accessibilityIdentifier("modules.panel.\(moduleID).\(panel.name)")
        .task(id: canRun && panel.interval > 0 ? panel : nil) {
            guard canRun, panel.interval > 0 else { return }
            // Never run faster than once a minute, including on fast reappearance.
            let interval = TimeInterval(max(60, panel.interval))
            while !Task.isCancelled {
                let delay = lastStart.map { interval + $0.timeIntervalSinceNow } ?? 0
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(min(delay, 86_400))) } catch { return }
                } else if !running {
                    await refresh(trigger: "auto-interval")
                } else {
                    return
                }
            }
        }
        .task(id: manual) {
            guard manual else { return }
            defer { manual = false }
            await refresh(trigger: "button")
        }
        .onChange(of: panel) {
            output = nil
            lastStart = nil
            error = nil
        }
    }

    private var tint: Color {
        let hex = (output?.iconColor ?? panel.iconColor).trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard hex.count == 6, let rgb = UInt32(hex, radix: 16) else { return .teal }
        return Color(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                     blue: Double(rgb & 255) / 255)
    }

    private func refresh(trigger: String) async {
        guard canRun, !running, !Task.isCancelled else { return }
        lastStart = Date()
        running = true
        defer { running = false }
        do {
            let jobs = try await client.listScriptJobs()
            guard !Task.isCancelled, canRun else { return }
            guard let job = jobs.first(where: {
                $0.kind == "panel" && $0.rawName == panel.job && $0.moduleID?.lowercased() == moduleID.uuidString.lowercased()
            }) else {
                error = String(localized: "This script job is no longer available. Go back and refresh the job list.")
                return
            }
            let result = try await client.runScriptJob(job, input: trigger)
            guard !Task.isCancelled else { return }
            output = (try? JSONDecoder().decode(Output.self, from: Data(result.utf8))) ?? Output(content: result)
            error = nil
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
