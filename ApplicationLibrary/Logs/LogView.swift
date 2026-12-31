import Library
import SwiftUI

/// Streaming meow-rs log viewer. The high-frequency visible list is kept
/// on a child observable so live log frames do not rebuild the navigation
/// toolbar while the stream is busy.
struct LogView: View {
    @Environment(ExtensionEnvironment.self) private var environment
    @Environment(\.timeZone) private var timeZone
    @State private var model = LogViewModel()
    @State private var showMitmLogs = false
    @State private var shareItem: ShareFileItem?
    @State private var shareError: String?

    var body: some View {
        @Bindable var model = model
        return VStack(spacing: 0) {
            // The chips toggle display of entries the kernel already
            // records. At the silent threshold nothing can be shown, so
            // the bar would be dead UI — hide it entirely.
            if model.selectedLevel != .silent {
                LogLevelFilterBar(
                    visibleLevels: $model.visibleLevels,
                    recordingCutoff: model.selectedLevel
                )
                Divider()
            }
            LogStreamList(
                stream: model.stream,
                query: model.searchText,
                isPaused: model.isPaused,
                selectedLevel: model.selectedLevel,
                visibleLevels: model.visibleLevels,
                isConnected: model.isConnected,
                onResetLevels: model.showAllLevels
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle("Logs")
        .onAppear { model.bind(to: environment) }
        .onDisappear { model.detach() }
        .toolbar {
            ToolbarItemGroup(placement: .proxyCatTrailing) {
                Button {
                    showMitmLogs = true
                } label: {
                    Image(systemName: "arrow.left.arrow.right")
                        .accessibilityLabel("MITM Logs")
                        .accessibilityIdentifier("logs.mitm")
                }
                SavedLogsLink()
                LogPauseButton(isPaused: $model.isPaused)
                LogLevelMenu(selectedLevel: $model.selectedLevel)
                LogActionsMenu(
                    stream: model.stream,
                    onCopy: { model.copyAllVisible(timeZone: timeZone) },
                    onShare: shareVisibleLogs,
                    onClear: { model.clear() }
                )
            }
        }
        .navigationDestination(isPresented: $showMitmLogs) {
            MitmLogsView()
        }
        .proxyCatSearchable(text: $model.searchText, prompt: "Search logs")
        .sheet(item: $shareItem) { item in
            ShareSheet(url: item.url)
        }
        .errorAlert($shareError, title: "Share failed")
        .alert("Copied", isPresented: $model.justCopied) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("\(model.lastCopyCount) lines copied to clipboard.")
        }
    }

    /// Exports the visible lines at tap time — the toolbar itself never
    /// rebuilds on high-frequency stream updates, so the share action has
    /// to read the list when it runs, not when it is drawn.
    private func shareVisibleLogs() {
        do {
            if let url = try model.writeExportFile(timeZone: timeZone) {
                shareItem = ShareFileItem(url: url)
            }
        } catch {
            shareError = error.localizedDescription
        }
    }
}

// MARK: - Toolbar

private struct SavedLogsLink: View {
    var body: some View {
        NavigationLink {
            SavedLogsView()
        } label: {
            Image(systemName: "archivebox")
                .accessibilityLabel("Saved Logs")
                .accessibilityIdentifier("logs.saved")
        }
    }
}

private struct LogPauseButton: View {
    @Binding var isPaused: Bool

    var body: some View {
        Button {
            isPaused.toggle()
        } label: {
            Image(systemName: isPaused ? "play.circle" : "pause.circle")
                .accessibilityLabel(isPaused ? "Resume" : "Pause")
                .accessibilityIdentifier("logs.pause")
        }
    }
}

private struct LogLevelMenu: View {
    @Binding var selectedLevel: LogLevel

    var body: some View {
        Menu {
            Picker("Minimum Recording Level", selection: $selectedLevel) {
                ForEach(LogLevel.allCases) { lvl in
                    Label(lvl.displayName, systemImage: lvl.symbolName)
                        .tag(lvl)
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease.circle")
                .accessibilityLabel("Minimum Recording Level")
                .accessibilityValue(selectedLevel.displayName)
                .accessibilityIdentifier("logs.level")
        }
    }
}

private struct LogActionsMenu: View {
    let stream: LogStreamData
    var onCopy: () -> Void
    var onShare: () -> Void
    var onClear: () -> Void

    var body: some View {
        Menu {
            Button(action: onCopy) {
                Label("Copy All", systemImage: "doc.on.clipboard")
            }
            .disabled(stream.visible.isEmpty)
            Button(action: onShare) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            .disabled(stream.visible.isEmpty)
            Button(role: .destructive, action: onClear) {
                Label("Clear", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .accessibilityLabel("Actions")
                .accessibilityIdentifier("logs.actions")
        }
    }
}

// MARK: - Level filter chips

/// Horizontally scrollable row of per-level display toggles. Complements
/// the recording-threshold menu: the menu decides what the kernel logs,
/// these chips decide which of the recorded entries the list shows.
private struct LogLevelFilterBar: View {
    @Binding var visibleLevels: Set<LogLevel>
    let recordingCutoff: LogLevel

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(LogLevel.filterableCases) { level in
                    levelChip(level)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private func levelChip(_ level: LogLevel) -> some View {
        let isOn = visibleLevels.contains(level)
        // A level below the recording cutoff can never produce entries,
        // so its chip is disabled instead of being a no-op toggle.
        let isRecorded = level.rawValue >= recordingCutoff.rawValue
        let tint = level.tint
        let isActive = isOn && isRecorded
        return Button {
            if isOn {
                visibleLevels.remove(level)
            } else {
                visibleLevels.insert(level)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: level.symbolName)
                Text(level.displayName)
            }
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .foregroundStyle(isActive ? tint : .secondary)
            .background(Capsule().fill(isActive ? tint.opacity(0.18) : Color.clear))
            .overlay(
                Capsule().strokeBorder(
                    isActive ? tint.opacity(0.45) : Color.secondary.opacity(0.3),
                    lineWidth: 1
                )
            )
            .opacity(isRecorded ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!isRecorded)
        .accessibilityLabel(level.displayName)
        .accessibilityValue(isOn ? "Shown" : "Hidden")
        .accessibilityIdentifier("logs.chip.\(level.id)")
    }
}

extension LogLevel {
    /// Shared severity palette for the row badges and the filter chips.
    var tint: Color {
        switch self {
        case .debug: return .gray
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        case .silent: return .secondary
        }
    }
}
