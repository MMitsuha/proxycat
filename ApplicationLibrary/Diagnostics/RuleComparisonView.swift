import Library
import SwiftUI

public struct RuleComparisonView: View {
    @Environment(ProfileStore.self) private var profiles
    @State private var comparisons = RuleComparisonStore.shared
    @State private var saved = RuleTestCaseStore.shared

    public init() {}

    public var body: some View {
        Form {
            Section {
                Text("Saving a profile or updating a subscription runs all saved tests offline. Only the latest comparison for each of 16 recent profiles is kept on this device.")
                    .foregroundStyle(.secondary)
                ForEach(profiles.profiles) { profile in
                    if comparisons.running.contains(profile.id) {
                        LabeledContent(profile.name) { ProgressView().controlSize(.small) }
                    } else if comparisons.failures.contains(profile.id) {
                        LabeledContent(profile.name) {
                            Text("Offline comparison failed").foregroundStyle(.orange)
                        }
                    }
                }
            }
            ForEach(comparisons.reports) { report in
                if let profile = profiles.profiles.first(where: { $0.id == report.id }) {
                    Section {
                        NavigationLink {
                            RuleComparisonDetails(id: profile.id, comparisons: comparisons)
                                .navigationTitle(profile.name)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: profile.name).font(.headline)
                                HStack {
                                    Text(report.subscription ? LocalizedStringKey("Subscription update") : "Profile save")
                                    Text(report.date, format: .dateTime.month().day().hour().minute())
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                        }
                        LabeledContent("Tests run", value: String(report.total))
                        if report.entries.first?.before != nil {
                            LabeledContent("Changed results", value: String(report.changed))
                        }
                        LabeledContent("Failed", value: String(report.failed))
                        LabeledContent("Inconclusive", value: String(report.inconclusive))
                        if !report.isCurrent(for: saved.cases) {
                            Text("Saved tests have changed since this run.").foregroundStyle(.orange)
                        }
                    }
                }
            }
            if !comparisons.reports.isEmpty || !comparisons.failures.isEmpty || !comparisons.running.isEmpty {
                Button("Clear Comparisons", role: .destructive) { comparisons.clear() }
            } else {
                Text("No comparisons yet").foregroundStyle(.secondary)
            }
        }
        .proxyCatForm()
        .navigationTitle("Rule Comparisons")
        .proxyCatInlineTitle()
    }
}

private struct RuleComparisonDetails: View {
    let id: UUID
    let comparisons: RuleComparisonStore

    var body: some View {
        Form {
            if let report = comparisons.reports.first(where: { $0.id == id }) {
                if report.entries.count < report.total {
                    Text("Showing up to 50 tests, with changed results first.")
                }
                if report.entries.first?.before == nil {
                    Text("Previous profile unavailable. Only current results are shown.")
                }
                ForEach(report.entries) { entry in
                    Section {
                        if let before = entry.before {
                            outcome(before, title: "Before change")
                        }
                        outcome(entry.after, title: "After change")
                    } header: {
                        VStack(alignment: .leading, spacing: 4) {
                            let host = entry.host.contains(":") ? "[\(entry.host)]" : entry.host
                            Text(verbatim: "\(entry.network.rawValue)  \(host):\(entry.port)")
                                .textCase(nil)
                            if entry.ruleChanged {
                                Label("Matching rule changed", systemImage: "arrow.left.arrow.right")
                            } else if entry.changed {
                                Label("Result changed", systemImage: "arrow.left.arrow.right")
                            }
                        }
                    }
                }
            } else {
                Text("Comparison unavailable")
            }
        }
        .proxyCatForm()
        .proxyCatInlineTitle()
    }

    private func outcome(_ result: RuleComparison.Outcome, title: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                switch result.verdict {
                case .passed: Text("Passed").foregroundStyle(.green)
                case .failed: Text("Failed").foregroundStyle(.red)
                case .inconclusive: Text("Inconclusive").foregroundStyle(.orange)
                case .noExpectation: Text("No expectation")
                }
            }
            LabeledContent(result.verdict == .inconclusive ? LocalizedStringKey("Possible policy") : "Policy",
                           value: result.policy)
            if let position = result.position {
                HStack {
                    Text(result.module ? LocalizedStringKey("Module rules") : "Profile rules")
                    Text(verbatim: "#\(position)  \(result.ruleType)")
                }
                .font(.callout.monospaced())
            } else {
                Text("No matching rule").foregroundStyle(.secondary)
            }
        }
    }
}
