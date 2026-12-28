import Library
import SwiftUI

struct MitmLogsView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var entries: [MitmCaptureEntry]?
    @State private var query = ""
    @State private var loadError: String?
    @State private var clearError: String?
    @State private var confirmClear = false
    @State private var isClearing = false
    @State private var revision = 0

    var body: some View {
        Group {
            if let loadError {
                ProxyCatLoadFailureView(message: loadError) { revision += 1 }
            } else if let entries {
                captureList(entries)
            } else {
                ProxyCatLoadingView()
            }
        }
        .navigationTitle("MITM Logs")
        .proxyCatInlineTitle()
        .proxyCatSearchable(text: $query, prompt: "Search logs")
        .toolbar {
            ToolbarItem(placement: .proxyCatTrailing) {
                Button {
                    confirmClear = true
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(entries?.isEmpty != false || isClearing)
                .accessibilityIdentifier("mitmLogs.clear")
            }
        }
        .alert("Clear MITM logs?", isPresented: $confirmClear) {
            Button("Clear", role: .destructive) {
                Task { await clear() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .errorAlert($clearError, title: "Clear failed")
        // Restart immediately on foreground, retry, or completion of a clear.
        // SwiftUI cancels the old reader when leaving this screen.
        .task(id: scenePhase == .active && !isClearing ? revision : nil) {
            guard scenePhase == .active, !isClearing else { return }
            let loadingRevision = revision
            while !Task.isCancelled {
                do {
                    let recent = try await MitmCaptureStore.shared.loadRecent()
                    guard !Task.isCancelled, revision == loadingRevision, !isClearing else { return }
                    if entries?.map(\.id) != recent.map(\.id) { entries = recent }
                    loadError = nil
                } catch {
                    guard !Task.isCancelled, revision == loadingRevision, !isClearing else { return }
                    loadError = error.localizedDescription
                    return
                }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    @ViewBuilder
    private func captureList(_ entries: [MitmCaptureEntry]) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = term.isEmpty ? entries : entries.filter { entry in
            [entry.url, entry.rule, entry.action, entry.phase, entry.phaseTitle, entry.outcome, entry.outcomeTitle]
                .contains { $0.localizedCaseInsensitiveContains(term) }
        }
        if entries.isEmpty {
            ProxyCatEmptyState(
                title: "No MITM logs yet", systemImage: "arrow.left.arrow.right",
                description: "Matched rewrite rules appear here."
            )
        } else if matches.isEmpty {
            ProxyCatEmptyState(
                title: "No matching logs", systemImage: "magnifyingglass",
                description: "Try another search term."
            )
        } else {
            List(matches) { entry in
                NavigationLink {
                    MitmCaptureDetail(entry: entry)
                } label: {
                    MitmCaptureRow(entry: entry)
                }
                .accessibilityIdentifier("mitmLogs.row.\(entry.id)")
            }
            .listStyle(.plain)
            .accessibilityIdentifier("mitmLogs.list")
        }
    }

    private func clear() async {
        guard !isClearing else { return }
        isClearing = true
        revision += 1
        defer { isClearing = false }
        do {
            try await MitmCaptureStore.shared.clear()
            entries = []
            loadError = nil
        } catch {
            clearError = error.localizedDescription
        }
    }
}

private extension MitmCaptureEntry {
    var phaseTitle: String {
        switch phase {
        case "request": String(localized: "HTTP Request")
        case "response": String(localized: "HTTP Response")
        default: phase
        }
    }

    var outcomeTitle: String {
        switch outcome {
        case "applied": String(localized: "Applied")
        case "skipped": String(localized: "Skipped")
        case "unchanged": String(localized: "Unchanged")
        case "failed": String(localized: "Failed")
        default: outcome
        }
    }

    var tint: Color {
        switch outcome {
        case "applied": .green
        case "skipped": .orange
        case "failed": .red
        default: .secondary
        }
    }

    var duration: String {
        Measurement(value: durationMs, unit: UnitDuration.milliseconds).formatted(
            .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...2)))
        )
    }
}

private struct MitmCaptureRow: View {
    let entry: MitmCaptureEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { summary }
                VStack(alignment: .leading, spacing: 4) { summary }
            }
            HStack {
                Text(verbatim: entry.phaseTitle)
                Spacer()
                Text(entry.date, format: .dateTime.hour().minute().second())
                    .monospacedDigit()
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Text(verbatim: entry.url)
                .font(.system(.footnote, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.middle)
            LabeledContent("Rule") { Text(verbatim: entry.rule) }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var summary: some View {
        ProxyCatBadge(text: entry.outcomeTitle, tint: entry.tint)
        Text(verbatim: entry.action)
            .font(.subheadline.weight(.semibold))
        Text(verbatim: entry.duration)
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

private struct MitmCaptureDetail: View {
    let entry: MitmCaptureEntry

    var body: some View {
        Form {
            Section {
                LabeledContent("URL") { Text(verbatim: entry.url) }
                LabeledContent("Rule") { Text(verbatim: entry.rule) }
                LabeledContent("Action") { Text(verbatim: entry.action) }
                LabeledContent("Status") {
                    ProxyCatBadge(text: entry.outcomeTitle, tint: entry.tint)
                }
                LabeledContent("Timestamp") {
                    Text(entry.date, format: .dateTime.year().month().day().hour().minute().second())
                }
                LabeledContent("Duration", value: entry.duration)
            }
            Section {
                SnapshotContents(snapshot: entry.before)
            } header: {
                Text("Original").accessibilityIdentifier("mitmLogs.original")
            }
            Section {
                SnapshotContents(snapshot: entry.after)
            } header: {
                Text("Modified").accessibilityIdentifier("mitmLogs.modified")
            }
        }
        .proxyCatForm()
        .textSelection(.enabled)
        .navigationTitle(Text(verbatim: entry.phaseTitle))
        .proxyCatInlineTitle()
    }
}

private struct SnapshotContents: View {
    let snapshot: MitmCaptureEntry.Snapshot

    var body: some View {
        Text(verbatim: snapshot.startLine)
            .font(.system(.subheadline, design: .monospaced).weight(.semibold))
        VStack(alignment: .leading, spacing: 4) {
            Text("Headers").font(.caption).foregroundStyle(.secondary)
            if snapshot.headers.isEmpty {
                Text("No headers").foregroundStyle(.secondary)
            } else {
                Text(verbatim: snapshot.headers)
                    .font(.system(.footnote, design: .monospaced))
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("Body").font(.caption).foregroundStyle(.secondary)
            if !snapshot.body.isEmpty {
                Text(verbatim: snapshot.body)
                    .font(.system(.footnote, design: .monospaced))
            }
            Group {
                switch snapshot.bodyState {
                case "empty": Text("Empty body")
                case "binary":
                    if snapshot.body.isEmpty { Text("Binary body") } else { Text("Hex preview") }
                case "binaryTruncated": Text("Hex preview truncated.")
                case "truncated": Text("Body preview truncated.")
                case "text": EmptyView()
                default: Text("Body was not captured.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
    }
}
