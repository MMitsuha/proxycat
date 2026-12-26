import Library
import SwiftUI

// Compiler warnings carry a source line. Translate the reason separately so
// the same catalog entry works at every location, including cached warnings.
func localizedModuleDiagnostic(_ message: String, bundle: Bundle = .main) -> String {
    guard message.hasPrefix("Line "), let separator = message.range(of: ": "),
          let line = Int(message.dropFirst(5).prefix(upTo: separator.lowerBound)) else {
        return bundle.localizedString(forKey: message, value: message, table: nil)
    }
    let reason = String(message[separator.upperBound...])
    let translated = bundle.localizedString(forKey: reason, value: reason, table: nil)
    guard translated != reason else { return message }
    return String(localized: "Line \(line)", bundle: bundle) + " · " + translated
}

struct ModuleDebugResultsView: View {
    let result: ModuleDebugResult
    @State private var formatJSON = true

    var body: some View {
        Form {
            summary
            if !result.matches.isEmpty {
                Section("Matched Rules") {
                    ForEach(Array(result.matches.enumerated()), id: \.offset) { _, match in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(verbatim: "#\(match.index)  \(match.action)")
                                    .font(.callout.monospaced().weight(.medium))
                                Spacer()
                                duration(match.elapsedMS)
                            }
                            Text(verbatim: match.pattern)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                            HStack {
                                if match.phase == "request" { Text("HTTP Request") }
                                else { Text("HTTP Response") }
                                if match.changed {
                                    Label("Changed", systemImage: "pencil").foregroundStyle(.teal)
                                } else {
                                    Text("Unchanged")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if !result.logs.isEmpty {
                Section("Script Logs") {
                    Text(verbatim: result.logs.joined(separator: "\n"))
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("moduleDebug.logs")
                }
            }
            if let before = result.before, let after = result.after {
                Section {
                    Toggle("Format JSON", isOn: $formatJSON)
                        .accessibilityIdentifier("moduleDebug.format")
                }
                ModuleDebugComparison(title: "HTTP Request", before: before.request, after: after.request, formatJSON: formatJSON)
                ModuleDebugComparison(title: "HTTP Response", before: before.response, after: after.response, formatJSON: formatJSON)
            }
        }
        .proxyCatForm()
        .navigationTitle("Test Results")
        .proxyCatInlineTitle()
        .accessibilityIdentifier("moduleDebug.results")
    }

    private var summary: some View {
        Section {
            if !result.error.isEmpty {
                ProxyCatInlineErrorBanner(message: localizedModuleDiagnostic(result.error)).textSelection(.enabled)
            } else if result.localReply {
                Label("Local Response", systemImage: "arrow.uturn.backward.circle.fill").foregroundStyle(.teal)
            } else if !result.inScope {
                Label("Host or port outside module scope", systemImage: "scope").foregroundStyle(.secondary)
            } else if result.matches.isEmpty {
                Label("No matching rules", systemImage: "magnifyingglass").foregroundStyle(.secondary)
            } else {
                Label("Test completed", systemImage: "checkmark.circle.fill").foregroundStyle(.teal)
            }
            if let matched = result.patternMatched {
                LabeledContent("URL Regex") {
                    if matched { Text("Matched") }
                    else { Text("No match") }
                }
            }
            if result.checked > 0 {
                LabeledContent("Rules checked", value: result.checked.formatted())
            }
            if result.conditionsMissed > 0 {
                LabeledContent("URL matched but conditions failed", value: result.conditionsMissed.formatted())
            }
            LabeledContent("Duration") { duration(result.elapsedMS) }
            ForEach(Array(result.warnings.enumerated()), id: \.offset) { _, warning in
                Label(localizedModuleDiagnostic(warning), systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
            }
        }
    }

    private func duration(_ ms: Double) -> some View {
        Text(verbatim: ms.formatted(.number.precision(.fractionLength(0...3))) + " ms")
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
    }
}

private struct ModuleDebugComparison: View {
    enum Tab { case before, after, changes }
    let title: LocalizedStringKey
    let before, after: ModuleDebugResult.Message
    let formatJSON: Bool
    @State private var tab = Tab.changes
    @State private var text = ""

    var body: some View {
        Section {
            Picker(title, selection: $tab) {
                Text("Before").tag(Tab.before)
                Text("After").tag(Tab.after)
                Text("Changes").tag(Tab.changes)
            }
            .pickerStyle(.segmented)
            if text.isEmpty {
                Text("Unchanged").foregroundStyle(.secondary)
            } else {
                Text(verbatim: text)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, .leftToRight)
            }
        } header: {
            Text(title)
        }
        .task(id: RenderKey(tab: tab, formatJSON: formatJSON)) {
            let tab = tab, format = formatJSON, before = before, after = after
            let output = await Task.detached(priority: .userInitiated) {
                switch tab {
                case .before: return before.rendered(formatJSON: format)
                case .after: return after.rendered(formatJSON: format)
                case .changes:
                    return ModuleDebugResult.changes(from: before.rendered(formatJSON: format),
                                                     to: after.rendered(formatJSON: format))
                }
            }.value
            if !Task.isCancelled { text = output }
        }
    }

    private struct RenderKey: Equatable {
        let tab: Tab
        let formatJSON: Bool
    }
}
