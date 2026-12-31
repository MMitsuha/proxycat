import Library
import SwiftUI

struct MitmLogsView: View {
    @Environment(CommandClient.self) private var client
    @Environment(\.scenePhase) private var scene
    @State private var events: [HTTPSDiagnostic] = []
    @State private var saved: [SavedCapture] = []
    @State private var current: CaptureSession?
    @State private var host = ""
    @State private var error: String?
    @State private var revision = 0
    @State private var busy = false
    @State private var confirmStart = false
    private var store: MitmCaptureStore { .init(transport: client) }

    var body: some View {
        Group {
            if client.isConnected {
                List {
                    recording
                    if !saved.isEmpty {
                        Section("Saved Captures") {
                            ForEach(saved) { item in
                                NavigationLink {
                                    ArchivedSession(id: item.id, store: store)
                                } label: {
                                    LabeledContent(item.date.formatted(), value: ByteFormatter.fileSize(item.bytes))
                                }
                                .swipeActions {
                                    Button("Delete", role: .destructive) {
                                        run { try await store.clear(item.id, saved: true) }
                                    }
                                }
                                .contextMenu {
                                    Button("Delete", role: .destructive) {
                                        run { try await store.clear(item.id, saved: true) }
                                    }
                                }
                            }
                        }
                    }
                    Section("MITM Logs") {
                        if events.isEmpty { Text("No MITM logs yet").foregroundStyle(.secondary) }
                        ForEach(events.reversed()) { event in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: event.host).font(.headline)
                                Text(verbatim: "\(event.phase) · \(event.result) · \(event.durationUs) μs")
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                Text(event.date, style: .time).font(.caption2)
                            }
                            .textSelection(.enabled)
                        }
                    }
                }
                .listStyle(.proxyCatGrouped)
            } else {
                ProxyCatEmptyState(title: "Connect the VPN to view HTTPS activity.", systemImage: "network.slash")
                    .accessibilityIdentifier("mitmLogs.disconnected")
            }
        }
        .navigationTitle("MITM Logs")
        .proxyCatInlineTitle()
        .task(id: client.isConnected && scene == .active && !busy ? revision : -1) {
            guard client.isConnected, scene == .active, !busy else {
                if !client.isConnected {
                    events = []
                    current = nil
                    saved = []
                }
                return
            }
            do {
                let archive = try await store.saved()
                try Task.checkCancellation()
                saved = archive
                while !Task.isCancelled {
                    let logs = try await store.events()
                    let session = try await store.current()
                    try Task.checkCancellation()
                    events = logs
                    current = session
                    try await Task.sleep(for: .seconds(2))
                }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .confirmationDialog("Start HTTP Capture?", isPresented: $confirmStart) {
            Button("Start Capture") {
                run { try await store.start(host: host.trimmingCharacters(in: .whitespacesAndNewlines)) }
            }
        } message: {
            Text(
                "Headers and bodies can contain personal data. A new capture replaces the current session. Only saved captures remain after disconnecting."
            )
        }
        .errorAlert(error, title: "Capture failed") {
            error = nil
            revision &+= 1
        }
    }

    @ViewBuilder private var recording: some View {
        Section {
            if let current, current.stopped == nil {
                Button("Stop Capture") { run { try await store.stop(current.id) } }
            } else {
                TextField("Host (optional)", text: $host)
                    .proxyCatUncapitalizedInput()
                    .autocorrectionDisabled()
                Button("Start Capture") { confirmStart = true }
            }
            if let current {
                if current.stopped != nil && !saved.contains(where: { $0.id == current.id }) {
                    Button("Save Capture") { run { try await store.save(current.id) } }
                }
                Button("Clear", role: .destructive) { run { try await store.clear(current.id, saved: false) } }
            }
        } header: {
            Text("HTTP Capture")
        } footer: {
            Text(
                "HTTPS capture requires an approved Surge hostname. Captures stop after 3 minutes or 100 requests. The last five saved sessions stay on this device."
            )
        }
        .disabled(busy)
        if let current { CaptureRows(session: current, saved: false, store: store) }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer {
                busy = false
                revision &+= 1
            }
            do { try await operation() } catch { self.error = error.localizedDescription }
        }
    }
}

private struct ArchivedSession: View {
    let id: UUID
    let store: MitmCaptureStore
    @State private var data: CaptureSession?
    @State private var failure: String?

    var body: some View {
        List {
            if let data {
                CaptureRows(session: data, saved: true, store: store)
            } else if let failure {
                Text(verbatim: failure)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Saved Captures")
        .task {
            do { data = try await store.archived(id) } catch { failure = error.localizedDescription }
        }
    }
}

private struct CaptureRows: View {
    let session: CaptureSession
    let saved: Bool
    let store: MitmCaptureStore
    var body: some View {
        Section {
            ForEach(session.entries.reversed()) { item in
                NavigationLink {
                    CaptureDetails(session: session.id, item: item, saved: saved, store: store)
                } label: {
                    VStack(alignment: .leading) {
                        Text(
                            verbatim: "\(item.method)  \(item.status.map(String.init) ?? "—")  ·  \(item.elapsedMs) ms"
                        )
                        .font(.subheadline.monospaced())
                        Text(verbatim: item.destination).font(.caption).lineLimit(2)
                    }
                }
            }
        } header: {
            Text(verbatim: ByteFormatter.fileSize(session.bytes))
        }
    }
}

private struct CaptureDetails: View {
    let session: UUID
    let item: CaptureSummary
    let saved: Bool
    let store: MitmCaptureStore
    @State private var record: CaptureRecord?
    @State private var failure: String?

    var body: some View {
        List {
            Text(verbatim: item.destination).textSelection(.enabled)
            if let record {
                message("HTTP Request", record.request)
                message("Upstream Request", record.upstreamRequest)
                message("Origin Response", record.originResponse)
                message("HTTP Response", record.response)
            } else if let failure {
                Text(verbatim: failure)
            } else {
                ProgressView()
            }
        }
        .navigationTitle("HTTP Capture")
        .task {
            do { record = try await store.detail(session: session, index: item.index, saved: saved) } catch {
                failure = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func message(_ title: LocalizedStringKey, _ value: CaptureRecord.Message?) -> some View {
        if let value {
            Section {
                Text(verbatim: value.preview).font(.caption.monospaced()).textSelection(.enabled)
            } header: {
                Text(title)
            }
        }
    }
}
