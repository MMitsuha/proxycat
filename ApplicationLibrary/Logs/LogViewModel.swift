import Library
import Observation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - View model

/// Carries only the high-frequency `visible` list. Held as a child object
/// of `LogViewModel` so list updates do NOT invalidate the parent
/// `LogView.body` (and therefore do not rebuild the toolbar).
@MainActor @Observable
final class LogStreamData {
    var visible: [LogEntry] = []
}

@MainActor @Observable
final class LogViewModel {
    var searchText: String = ""

    /// The recording threshold also filters entries already in the live buffer.
    var selectedLevel: LogLevel {
        get { settings.logLevel }
        set { settings.logLevel = newValue }
    }

    /// Display-only level filter driven by the chips above the list. Unlike
    /// `selectedLevel` — the recording threshold forwarded to the kernel —
    /// this only hides entries already in the buffer, so "record at debug,
    /// watch errors" works. Levels below the recording cutoff can never
    /// appear and are disabled in the UI.
    var visibleLevels: Set<LogLevel> = Set(LogLevel.filterableCases)

    var isPaused: Bool {
        get { pausedSnapshot != nil }
        set { pausedSnapshot = newValue ? commandClient?.logs ?? [] : nil }
    }
    var isConnected: Bool = false
    var justCopied: Bool = false
    var lastCopyCount: Int = 0

    @ObservationIgnored let stream = LogStreamData()

    @ObservationIgnored static let maxVisible = 800

    @ObservationIgnored private weak var commandClient: CommandClient?
    @ObservationIgnored private var environment: ExtensionEnvironment?
    @ObservationIgnored private let settings = RuntimeSettings.shared
    @ObservationIgnored private var pipelineTasks: [Task<Void, Never>] = []
    private var pausedSnapshot: [LogEntry]?
    /// Most recent share export, deleted before the next one is written.
    @ObservationIgnored private var lastExportFile: URL?

    func bind(to environment: ExtensionEnvironment) {
        // onAppear can fire again when the user swipes back to the Logs
        // tab — guard against double-subscription.
        guard pipelineTasks.isEmpty else { return }
        self.environment = environment
        commandClient = environment.commandClient
        searchText = environment.logSearchText

        guard let client = commandClient else { return }
        // Open the live log stream and the host-side buffer. Both are
        // tied to this view's lifetime: detach() closes the stream and
        // discards the buffer so a backgrounded host never holds a
        // gRPC log subscription against a suspended reader (which
        // would backpressure mihomo's global logger).
        client.enableLogBuffering()

        // While paused, only the snapshot and filters are observed. New log
        // batches keep accumulating in the client without moving the list.
        pipelineTasks.append(Task { @MainActor [weak self, weak client] in
            for await inputs in Observed.values({ [weak self, weak client] () -> RecomputeInputs in
                guard let self, let client else { return .empty }
                return RecomputeInputs(
                    logs: self.pausedSnapshot ?? client.logs,
                    cutoff: self.selectedLevel,
                    levels: self.visibleLevels,
                    query: self.searchText
                )
            }) {
                guard !Task.isCancelled else { break }
                self?.recompute(inputs)
            }
        })

        // client.isConnected → self.isConnected
        pipelineTasks.append(Task { @MainActor [weak self, weak client] in
            guard let client else { return }
            for await connected in Observed.values({ [weak client] in client?.isConnected ?? false }) {
                self?.isConnected = connected
            }
        })
    }

    /// Called from `onDisappear`. Persists the search term, tears down
    /// the observation pipes, and asks CommandClient to drop the log
    /// gRPC subscription + clear its in-memory buffer. Each re-entry
    /// to the Logs tab starts a fresh subscription.
    ///
    /// Pause is reset on the way out too: the underlying `logs` buffer
    /// is cleared on disable, so a stale paused snapshot would show
    /// pre-navigation data on re-entry. Coming back in `live` mode
    /// matches what the empty buffer actually represents.
    func detach() {
        environment?.logSearchText = searchText
        for task in pipelineTasks { task.cancel() }
        pipelineTasks.removeAll()
        commandClient?.disableLogBuffering()
        isPaused = false
        stream.visible.removeAll()
    }

    deinit {
        for task in pipelineTasks { task.cancel() }
        let client = commandClient
        Task { @MainActor in
            client?.disableLogBuffering()
        }
    }

    func clear() {
        commandClient?.clearLogs()
        stream.visible.removeAll()
        if isPaused { pausedSnapshot = [] }
    }

    /// Copy every line currently passing the active level + search filter.
    func copyAllVisible(timeZone: TimeZone) {
        let entries = stream.visible
        guard !entries.isEmpty else { return }
        let text = visibleText(timeZone: timeZone)
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        lastCopyCount = entries.count
        justCopied = true
    }

    /// One line per visible entry: ISO-8601 timestamp, level, message.
    /// Shared by Copy All and the share-sheet export.
    func visibleText(timeZone: TimeZone) -> String {
        let format = Date.ISO8601FormatStyle(
            timeZoneSeparator: .colon,
            includingFractionalSeconds: true,
            timeZone: timeZone
        )
        return stream.visible.map { entry -> String in
            "\(entry.timestamp.formatted(format)) [\(entry.level.displayName)] \(entry.message)"
        }.joined(separator: "\n")
    }

    /// Writes the visible lines to a temp file so the share sheet can hand
    /// them to other apps. The previous export is removed first, so even a
    /// long session that shares repeatedly leaves at most one file behind
    /// in the system temp directory. Returns nil when nothing is visible
    /// (the Share menu item is disabled in that case, this is a guard).
    ///
    /// The formatter is built per call: shares are rare (one alloc is
    /// free) and a stored `DateFormatter` would be a non-Sendable static
    /// under Swift 6 strict concurrency.
    func writeExportFile(timeZone: TimeZone) throws -> URL? {
        guard !stream.visible.isEmpty else { return nil }
        let text = visibleText(timeZone: timeZone)
        if let lastExportFile, FileManager.default.fileExists(atPath: lastExportFile.path) {
            try? FileManager.default.removeItem(at: lastExportFile)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProxyCat-logs-\(formatter.string(from: Date())).log")
        try text.write(to: url, atomically: true, encoding: .utf8)
        lastExportFile = url
        return url
    }

    /// Re-enable every display-filter chip; used by the "Levels hidden"
    /// empty state's Show all action.
    func showAllLevels() {
        visibleLevels = Set(LogLevel.filterableCases)
    }

    private func recompute(_ inputs: RecomputeInputs) {
        guard inputs.cutoff != .silent else {
            stream.visible = []
            return
        }
        var matches: [LogEntry] = []
        matches.reserveCapacity(min(inputs.logs.count, Self.maxVisible))
        for entry in inputs.logs.reversed()
        where entry.level.rawValue >= inputs.cutoff.rawValue && inputs.levels.contains(entry.level) {
            if !inputs.query.isEmpty, entry.message.range(of: inputs.query, options: .caseInsensitive) == nil {
                continue
            }
            matches.append(entry)
            if matches.count == Self.maxVisible { break }
        }
        stream.visible = matches.reversed()
    }
}

private struct RecomputeInputs: Sendable {
    let logs: [LogEntry]
    let cutoff: LogLevel
    let levels: Set<LogLevel>
    let query: String

    static let empty = RecomputeInputs(logs: [], cutoff: .silent, levels: [], query: "")
}
