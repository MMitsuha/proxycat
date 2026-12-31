import Library
import SwiftUI

struct RuleTestVerdict: View {
    let result: RuleTestResult
    let expected: String

    var body: some View {
        switch result.verdict(expectedPolicy: expected) {
        case .passed:
            Label("Passed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed:
            Label("Failed", systemImage: "xmark.circle.fill").foregroundStyle(.red)
        case .inconclusive:
            Label("Inconclusive", systemImage: "questionmark.circle.fill").foregroundStyle(.orange)
        case .noExpectation:
            Label("Test Result", systemImage: "list.bullet.rectangle")
        }
    }
}

struct RuleTestDetails: View {
    @Environment(ProfileStore.self) private var profiles
    let result: RuleTestResult
    let test: RuleTestCase

    var body: some View {
        if let error = result.error {
            if error == "metadata" {
                Text("Check the IP addresses, ports, UID, DSCP and inbound type in Connection Details.")
                    .foregroundStyle(.red)
            } else if error == "port" {
                Text("Enter a port from 1 to 65535.").foregroundStyle(.red)
            } else {
                Text("Enter a valid URL, domain or IP address without credentials.").foregroundStyle(.red)
            }
        } else {
            LabeledContent("Destination", value: endpoint)
            if let address = result.address, address != result.host {
                LabeledContent("Destination IP", value: address)
            }
            if result.lookupFailed {
                Text("DNS returned no usable address. Showing the offline result.").foregroundStyle(.orange)
            } else if !result.answers.isEmpty {
                DisclosureGroup("Policies by DNS answer") {
                    ForEach(Array(result.answers.enumerated()), id: \.offset) { _, answer in
                        LabeledContent(answer.address) {
                            HStack(spacing: 6) {
                                Text(verbatim: answer.policy)
                                if !answer.conclusive {
                                    Image(systemName: "questionmark.circle").foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Text("The trace uses the first address. Different policies across answers make the verdict inconclusive.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            LabeledContent(result.isConclusive ? LocalizedStringKey("Policy") : "Possible policy", value: result.policy)
            if let rule = result.match {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.isConclusive ? LocalizedStringKey("First matching rule") : "Possible match")
                        .font(.subheadline.weight(.medium))
                    RuleSourceView(profile: profiles.active, rule: rule, test: test)
                }
            } else if result.mode != "rule" {
                Text("The profile uses direct or global mode and bypasses rules.")
            } else {
                Text("If no rule matches, meow-rs uses DIRECT.")
            }
            if result.mode == "rule", let profile = profiles.active {
                NavigationLink {
                    RuleTraceView(result: result, test: test, profile: profile)
                } label: {
                    Label("Rule Trace", systemImage: "list.number")
                }
                .accessibilityIdentifier("ruleTest.trace")
            }
            if result.group {
                if result.selection.isEmpty {
                    Text("No VPN group selection is available.").foregroundStyle(.secondary)
                } else {
                    LabeledContent("VPN selection at test time", value: ([result.policy] + result.selection).joined(separator: " → "))
                }
            }
            if result.uncertainRoute {
                Text("The VPN may skip this policy or match again. Check the selected node and UDP support.")
                    .foregroundStyle(.orange)
            }
            ForEach(Array(result.issues.enumerated()), id: \.offset) { _, issue in
                VStack(alignment: .leading, spacing: 6) {
                    Label(ruleStepReason(issue.reason), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    RuleSourceView(profile: profiles.active, rule: issue.rule, test: test)
                }
            }
        }
    }

    private var endpoint: String {
        formattedRuleEndpoint(host: result.host, port: result.port)
    }
}
