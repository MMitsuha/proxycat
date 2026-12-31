import Library
import SwiftUI

struct LogStreamList: View {
    let stream: LogStreamData
    let query: String
    let isPaused: Bool
    let selectedLevel: LogLevel
    let visibleLevels: Set<LogLevel>
    let isConnected: Bool
    let onResetLevels: () -> Void

    /// ID of the row aligned with the bottom edge of the viewport. Equals
    /// the stream's last ID exactly when the user sits at (or follows)
    /// the bottom.
    @State private var bottomVisibleID: LogEntry.ID?
    @State private var isFollowing = true
    /// Stream tail captured when following disengages. Entries after it
    /// are what the jump badge counts as "new".
    @State private var anchorID: LogEntry.ID?
    /// Guards the startup race where the scroll-position binding reports
    /// the top of a long buffer before the initial scroll-to-bottom
    /// lands: only treat a movement away from the bottom as user-driven
    /// once the list has actually been at the bottom.
    @State private var confirmedAtBottom = false

    var body: some View {
        Group {
            if stream.visible.isEmpty {
                emptyState
            } else {
                logList
            }
        }
        .onChange(of: stream.visible.isEmpty) { _, isEmpty in
            // After Clear (or a filter that empties the list), the next
            // arrival should land like a fresh open: follow the stream
            // again instead of counting everything as "new".
            guard isEmpty else { return }
            bottomVisibleID = nil
            isFollowing = true
            anchorID = nil
            confirmedAtBottom = false
        }
    }

    /// Entries that arrived after the user scrolled away from the bottom.
    private var pendingCount: Int {
        guard !isFollowing, let anchorID else { return 0 }
        guard let idx = stream.visible.firstIndex(where: { $0.id == anchorID }) else {
            // The anchor was trimmed out of the visible window: everything
            // still listed is newer than where the user was reading.
            return stream.visible.count
        }
        return max(stream.visible.count - idx - 1, 0)
    }

    private var logList: some View {
        // A List can queue an index-path scroll after its rows have been
        // trimmed or filtered. Keep the rows and the follow target in the
        // same snapshot and let the scroll view resolve the UUID at layout.
        let entries = stream.visible
        let tail = entries.last?.id
        return ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(entries) { entry in
                    LogRow(entry: entry, query: query)
                        .padding(.vertical, 6)
                        .overlay(alignment: .bottom) { Divider() }
                }
            }
            .scrollTargetLayout()
            .padding(.horizontal, 16)
        }
        .initialLogAnchor(following: isFollowing && !isPaused && query.isEmpty)
        .accessibilityIdentifier("logs.list")
        .scrollPosition(id: $bottomVisibleID, anchor: .bottom)
        .onChange(of: bottomVisibleID) { _, newID in
            guard let newID else { return }
            if newID == tail {
                isFollowing = true
                anchorID = nil
                confirmedAtBottom = true
            } else if isFollowing && confirmedAtBottom && entries.contains(where: { $0.id == newID }) {
                isFollowing = false
                anchorID = tail
            }
        }
        .onChange(of: tail, initial: true) { _, newID in
            guard !isPaused, query.isEmpty, isFollowing else { return }
            bottomVisibleID = newID
        }
        .overlay(alignment: .bottomTrailing) {
            if !isFollowing && pendingCount > 0 {
                jumpToLatestButton
            }
        }
    }

    private var jumpToLatestButton: some View {
        Button {
            isFollowing = true
            anchorID = nil
            bottomVisibleID = stream.visible.last?.id
        } label: {
            Label("\(pendingCount) new logs", systemImage: "arrow.down")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
        }
        .buttonStyle(.plain)
        .padding(.trailing, 16)
        .padding(.bottom, 10)
        .accessibilityIdentifier("logs.jumpToLatest")
    }

    @ViewBuilder
    private var emptyState: some View {
        if !isConnected {
            ProxyCatEmptyState(title: "Service not started", systemImage: "powerplug.portrait")
        } else if selectedLevel == .silent {
            ProxyCatEmptyState(
                title: "Silent",
                systemImage: selectedLevel.symbolName,
                description: "Choose a log level to start recording messages."
            )
        } else if !query.isEmpty {
            ProxyCatEmptyState(
                title: "No matching logs",
                systemImage: "magnifyingglass",
                description: "Try another search term."
            )
        } else if !visibleLevels.contains(where: { $0.rawValue >= selectedLevel.rawValue }) {
            // Every recordable level is hidden: offer a way back instead of a dead
            // end, since the recording threshold may still be producing.
            ContentUnavailableView {
                Label("Levels hidden", systemImage: "line.3.horizontal.decrease.circle")
            } description: {
                Text("All log levels are toggled off.")
            } actions: {
                Button("Show all", action: onResetLevels)
                    .buttonStyle(.bordered)
            }
        } else if isPaused {
            ProxyCatEmptyState(title: "Logs paused", systemImage: "pause.circle")
        } else {
            ProxyCatEmptyState(title: "No logs yet", systemImage: "doc.text")
        }
    }
}

private extension View {
    @ViewBuilder
    func initialLogAnchor(following: Bool) -> some View {
        if #available(iOS 18, macOS 15, *) {
            defaultScrollAnchor(following ? .bottom : nil, for: .initialOffset)
        } else {
            self
        }
    }
}

private struct LogRow: View {
    let entry: LogEntry
    let query: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                ProxyCatBadge(
                    text: entry.level.displayName,
                    tint: entry.level.tint,
                    systemImage: entry.level.symbolName,
                    verticalPadding: 1
                )
                .fixedSize()

                Spacer(minLength: 8)

                Text(entry.timestamp, format: .dateTime.hour().minute().second())
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Group {
                if query.isEmpty {
                    Text(verbatim: entry.message)
                } else {
                    Text(highlighted(entry.message, query: query))
                }
            }
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }

    private func highlighted(_ text: String, query: String) -> AttributedString {
        var attr = AttributedString(text)
        var search = text.startIndex
        while let range = text.range(of: query, options: .caseInsensitive, range: search ..< text.endIndex) {
            if let attrRange = Range<AttributedString.Index>(range, in: attr) {
                attr[attrRange].backgroundColor = .yellow.opacity(0.45)
                attr[attrRange].inlinePresentationIntent = .stronglyEmphasized
            }
            search = range.upperBound
        }
        return attr
    }
}
