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
    @State private var resolveDNS = false
    @FocusState private var editing: Bool

    private enum Action { case single, batch }

    public init() {}

    public var body: some View {
        ScrollViewReader { scroll in
            form
                // Wait a layout tick after the conditional Result section is
                // inserted into Form's backing UICollectionView so scrollTo
                // never targets an uncommitted index path.
                .task(id: result != nil) {
                    guard result != nil else { return }
                    await Task.yield()
                    guard !Task.isCancelled, result != nil else { return }
                    scroll.scrollTo("ruleTest.result", anchor: .center)
                }
        }
    }

    private var form: some View {
        Form {
            inputSection
            if let result {
                Section {
                    RuleTestDetails(result: result, test: draft)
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
                        Text("Saved tests include the host, port, protocol, expected policy and simulation fields. URL paths and DNS answers are discarded.")
                    }
                }
                .id("ruleTest.result")
            }
            Section {
                ProxyCatNavigationRow(title: "Rule Comparisons", systemImage: "arrow.left.arrow.right",
                                      tint: .teal, accessibilityID: "ruleTest.comparisons") {
                    RuleComparisonView()
                }
            }
            if !saved.cases.isEmpty {
                savedSection
            }
        }
        .proxyCatForm()
        .navigationTitle("Rule Test")
        .proxyCatInlineTitle()
        .scrollDismissesKeyboard(.interactively)
        #if os(iOS)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = false }
            }
        }
        #endif
        .disabled(action != nil)
        .errorAlert($error)
        .onChange(of: draft.id) { result = nil }
        .onChange(of: resolveDNS) { result = nil }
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

    private var canRun: Bool {
        profiles.active != nil && action == nil && !draft.destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func submit() {
        editing = false
        guard canRun else { return }
        result = nil
        action = .single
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
                .onSubmit(submit)
                .accessibilityIdentifier("ruleTest.destination")
                .proxyCatKeyboard(.url)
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
                    .proxyCatKeyboard(.numberPad)
            }
            TextField("Expected policy (optional)", text: $draft.expectedPolicy)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
                .focused($editing)
                .onSubmit(submit)
                .accessibilityIdentifier("ruleTest.expected")
            NavigationLink {
                RuleMetadataView(test: $draft)
            } label: {
                LabeledContent("Connection Details") {
                    if draft.hasMetadata {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                    } else {
                        Text("Optional")
                    }
                }
            }
            .accessibilityIdentifier("ruleTest.metadata")
            Toggle("Resolve IP when needed", isOn: $resolveDNS)
                .accessibilityIdentifier("ruleTest.dns")
            Button(action: submit) {
                HStack {
                    Label("Run Test", systemImage: "play.fill")
                    if action == .single { ProgressView().controlSize(.small) }
                }
            }
            .disabled(!canRun)
            .accessibilityIdentifier("ruleTest.run")
        } footer: {
            if resolveDNS {
                Text("A single test may query DNS for this host. Saved batches and automatic comparisons stay offline.")
            } else {
                Text("Uses saved rules, enabled modules, local GEO data and cached rule sets. The port defaults to the URL port or 443.")
            }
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
                        RuleTestDetails(result: result, test: test)
                    }
                    Button("Load Test") {
                        draft = test
                        resolveDNS = false
                        result = nil
                    }
                    Button("Delete", role: .destructive) { saved.remove(test) }
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: test.destination).font(.body.monospaced())
                        Text(verbatim: "\(test.network.rawValue) · \(test.port)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if test.hasMetadata {
                            let fields = [test[.sourceIP], test[.process], test[.inboundType], test[.destinationIP]]
                                .filter { !$0.isEmpty }
                            if !fields.isEmpty {
                                Text(verbatim: fields.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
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
            Text("Save the same endpoint and simulation fields again to update the expected policy. A profile save or subscription update reruns these tests offline.")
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
            let output = try await RuleTester.run(tests, profile: profile, controller: controller,
                                                  trace: request == .single, resolveDNS: request == .single && resolveDNS)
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
                Text("If no rule matches, mihomo uses DIRECT.")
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
