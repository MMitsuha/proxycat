import Library
import SwiftUI

public struct RuleTestView: View {
    @Environment(ProfileStore.self) private var profiles
    @Environment(ExtensionEnvironment.self) private var environment
    @Environment(CommandClient.self) private var client
    @State private var saved = RuleTestCaseStore.shared
    @State private var draft = RuleTestCase()
    @State private var result: RuleTestResult?
    @State private var batch: [String: RuleTestResult] = [:]
    @State private var action: Action?
    @State private var error: String?
    @FocusState private var editing: Bool

    private enum Action { case single, batch }

    public init() {}

    public var body: some View {
        Form {
            inputSection
            if let result {
                Section {
                    RuleTestDetails(result: result)
                    if result.error == nil {
                        let isSaved = saved.contains(draft, result: result)
                        Button {
                            saved.save(draft, result: result)
                        } label: {
                            if isSaved {
                                Label("Saved", systemImage: "bookmark.fill")
                            } else {
                                Label("Save Test", systemImage: "bookmark")
                            }
                        }
                        .disabled(isSaved)
                        .accessibilityIdentifier("ruleTest.save")
                    }
                } header: {
                    RuleTestVerdict(result: result, expected: draft.expectedPolicy)
                } footer: {
                    if result.error == nil {
                        Text("Only the host, protocol, port and expected policy are saved on this device.")
                    }
                }
            }
            if !saved.cases.isEmpty {
                savedSection
            }
        }
        .proxyCatForm()
        .navigationTitle("Rule Test")
        .proxyCatInlineTitle()
        .disabled(action != nil)
        .errorAlert($error)
        .onChange(of: draft.id) { result = nil }
        .onChange(of: saved.cases) { batch = [:] }
        .onChange(of: profiles.active) { clearResults() }
        .onChange(of: environment.configurationRevision) { clearResults() }
        .onChange(of: environment.appliedProfileID) { clearResults() }
        .onChange(of: client.isConnected) { clearResults() }
        .task {
            for await _ in NotificationCenter.default.notifications(named: ProfileStore.activeContentDidChange) {
                clearResults()
            }
        }
        .task(id: action) {
            guard let action else { return }
            await run(action)
        }
    }

    private var inputSection: some View {
        Section {
            if let profile = profiles.active {
                LabeledContent("Active Profile", value: profile.name)
            } else {
                Text("No profile selected").foregroundStyle(.secondary)
            }
            TextField("URL, domain or IP address", text: $draft.destination)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
                .focused($editing)
                .accessibilityIdentifier("ruleTest.destination")
                #if os(iOS)
                .keyboardType(.URL)
                #endif
            Picker("Protocol", selection: $draft.network) {
                ForEach(RuleTestCase.Network.allCases, id: \.self) { network in
                    Text(verbatim: network.rawValue).tag(network)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("ruleTest.network")
            LabeledContent("Port") {
                TextField("Automatic", text: $draft.port)
                    .multilineTextAlignment(.trailing)
                    .focused($editing)
                    .accessibilityIdentifier("ruleTest.port")
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
            }
            TextField("Expected policy (optional)", text: $draft.expectedPolicy)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
                .focused($editing)
                .accessibilityIdentifier("ruleTest.expected")
            Button {
                editing = false
                result = nil
                action = .single
            } label: {
                HStack {
                    Label("Run Test", systemImage: "play.fill")
                    if action == .single { ProgressView().controlSize(.small) }
                }
            }
            .disabled(profiles.active == nil || draft.destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("ruleTest.run")
        } footer: {
            Text("Tests the saved profile and enabled module rules offline. Leave the port blank to use the URL port or 443 for a domain or IP address.")
        }
    }

    private var savedSection: some View {
        Section {
            Button {
                editing = false
                batch = [:]
                action = .batch
            } label: {
                HStack {
                    Label("Run All Tests", systemImage: "play.rectangle")
                    if action == .batch { ProgressView().controlSize(.small) }
                }
            }
            .disabled(profiles.active == nil)
            .accessibilityIdentifier("ruleTest.runAll")
            ForEach(saved.cases) { test in
                DisclosureGroup {
                    if let result = batch[test.id] {
                        RuleTestDetails(result: result)
                    }
                    Button("Load Test") {
                        draft = test
                        result = nil
                    }
                    Button("Delete", role: .destructive) { saved.remove(test) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: test.destination).font(.body.monospaced())
                        Text(verbatim: "\(test.network.rawValue) · \(test.port)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !test.expectedPolicy.isEmpty {
                            LabeledContent("Expected policy", value: test.expectedPolicy)
                                .font(.caption)
                        }
                        if let result = batch[test.id] {
                            HStack {
                                RuleTestVerdict(result: result, expected: test.expectedPolicy)
                                if result.isConclusive {
                                    Text(verbatim: result.policy)
                                }
                            }
                            .font(.subheadline.weight(.medium))
                        }
                    }
                }
            }
        } header: {
            Text("Saved Tests")
        } footer: {
            Text("Tests compare the exact policy name in the rule. Save the same host, protocol and port again to update the expectation.")
        }
    }

    private func clearResults() {
        action = nil
        result = nil
        batch = [:]
    }

    private func run(_ request: Action) async {
        defer { if !Task.isCancelled { action = nil } }
        guard let profile = profiles.active else { return }
        let tests = request == .single ? [draft] : saved.cases
        let controller = client.isConnected && environment.appliedProfileID == profile.id
            ? MihomoController(transport: client) : nil
        do {
            let output = try await RuleTester.run(tests, profile: profile, controller: controller)
            guard !Task.isCancelled, profile == profiles.active, request == action else { return }
            switch request {
            case .single:
                result = output.first
            case .batch:
                batch = Dictionary(zip(tests.map(\.id), output), uniquingKeysWith: { _, latest in latest })
            }
        } catch {
            if !Task.isCancelled { self.error = String(localized: "Could not read the profile or module rules.") }
        }
    }
}

private struct RuleTestVerdict: View {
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

private struct RuleTestDetails: View {
    let result: RuleTestResult

    var body: some View {
        if let error = result.error {
            if error == "port" {
                Text("Enter a port from 1 to 65535.").foregroundStyle(.red)
            } else {
                Text("Enter a valid URL, domain or IP address without credentials.").foregroundStyle(.red)
            }
        } else {
            LabeledContent("Destination", value: endpoint)
            LabeledContent(result.isConclusive ? LocalizedStringKey("Policy") : "Possible policy", value: result.policy)
            if let rule = result.match {
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.isConclusive ? LocalizedStringKey("First matching rule") : "Possible match")
                        .font(.subheadline.weight(.medium))
                    location(rule)
                }
            } else if result.mode != "rule" {
                Text("The profile uses direct or global mode and bypasses rules.")
            } else {
                Text("If no rule matches, mihomo uses DIRECT.")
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
            ForEach(result.issues, id: \.reason) { issue in
                VStack(alignment: .leading, spacing: 6) {
                    Label(reason(issue.reason), systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                    location(issue.rule)
                }
            }
        }
    }

    private var endpoint: String {
        let host = result.host.contains(":") ? "[\(result.host)]" : result.host
        return "\(host):\(result.port)"
    }

    private func location(_ rule: RuleTestResult.Location) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text(rule.module ? LocalizedStringKey("Module rules") : "Profile rules")
                Text(verbatim: "#\(rule.position)")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            Text(verbatim: rule.text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
        }
    }

    private func reason(_ reason: String) -> LocalizedStringKey {
        switch reason {
        case "dns": "This rule needs a DNS lookup. Offline tests skip DNS."
        case "address": "This rule needs a destination IP and forbids DNS lookup."
        case "geo": "GEO and ASN data are not checked offline."
        case "process": "The originating app or process is unknown."
        case "provider": "The rule set is unavailable offline."
        case "context": "This rule needs connection details that the test cannot supply."
        default: "This rule could not be evaluated offline."
        }
    }
}
