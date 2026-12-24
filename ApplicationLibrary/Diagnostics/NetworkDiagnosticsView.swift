import Library
import SwiftUI

struct NetworkDiagnosticsView: View {
    @Environment(ExtensionEnvironment.self) private var environment
    @Environment(ExtensionProfile.self) private var profile
    @Environment(CommandClient.self) private var client
    @State private var host = "www.apple.com"
    @State private var group = ""
    @State private var groups: [Proxy] = []
    @State private var direct = false
    @State private var report: NetworkReport?
    @State private var running = false
    @State private var stage: NetworkReport.Check?
    @State private var failed = false
    @FocusState private var editing: Bool

    private var ready: Bool { profile.isConnected && client.isConnected }
    private var revision: Int? { ready ? environment.configurationRevision : nil }

    var body: some View {
        Form {
            targetSection
            if let report { reportSections(report) }
            Section("Network Tools") {
                ProxyCatNavigationRow(title: "DNS Toolbox", systemImage: "network", tint: .blue,
                                      accessibilityID: "diagnostics.dns") {
                    DNSToolboxView(initialName: host)
                }
                ProxyCatNavigationRow(title: "Rule Test", systemImage: "arrow.triangle.branch", tint: .purple,
                                      accessibilityID: "diagnostics.rules") { RuleTestView() }
                ProxyCatNavigationRow(title: "Network Timeline", systemImage: "clock.arrow.circlepath", tint: .teal,
                                      accessibilityID: "diagnostics.timeline") { NetworkTimelineView() }
            }
            Section("Profiles") {
                ProxyCatNavigationRow(title: "Config Doctor", systemImage: "doc.text.magnifyingglass", tint: .green,
                                      accessibilityID: "diagnostics.doctor") { ProfileDoctorView() }
                ProxyCatNavigationRow(title: "Module Permissions & Impact", systemImage: "hand.raised.fill",
                                      tint: .orange, accessibilityID: "diagnostics.impact") { ModuleImpactView() }
                ProxyCatNavigationRow(title: "Modules", systemImage: "puzzlepiece.extension.fill", tint: .indigo,
                                      accessibilityID: "diagnostics.modules") { ModuleListView() }
            }
        }
        .proxyCatForm()
        .navigationTitle("Network Diagnostics")
        .proxyCatInlineTitle()
        .onChange(of: revision) {
            groups = []
            group = ""
            direct = false
            running = false
            report = nil
        }
        .task(id: revision) {
            guard ready else { return }
            let proxies = try? await MihomoController(transport: client).proxies()
            guard !Task.isCancelled, let proxies else { return }
            groups = proxies.values.filter { $0.isGroup && $0.hidden != true }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        .task(id: running) {
            guard running else { return }
            do {
                let controller = ready ? MihomoController(transport: client) : nil
                let result = try await NetworkDiagnostics.run(
                    host: host, vpnConnected: profile.isConnected, controller: controller,
                    group: group.isEmpty ? nil : group, direct: direct
                ) { stage = $0 }
                guard !Task.isCancelled else { return }
                report = result
            } catch {
                guard !Task.isCancelled else { return }
                failed = true
            }
            running = false
        }
        .onChange(of: host) { report = nil }
        .onChange(of: group) { report = nil }
        .onChange(of: direct) { report = nil }
        .onDisappear { running = false }
        .alert("The network check could not finish.", isPresented: $failed) { Button("OK") {} }
    }

    private var targetSection: some View {
        Section {
            Group {
                HStack {
                    TextField("Website hostname", text: $host, prompt: Text(verbatim: "www.apple.com"))
                        .proxyCatUncapitalizedInput()
                        .autocorrectionDisabled()
                        .focused($editing)
                        .accessibilityIdentifier("diagnostics.host")
                    Menu {
                        ForEach(["www.apple.com", "github.com", "www.cloudflare.com", "www.bilibili.com"], id: \.self) { site in
                            Button { host = site } label: { Text(verbatim: site) }
                        }
                    } label: {
                        Label("Test Sites", systemImage: "list.bullet").labelStyle(.iconOnly)
                    }
                    .fixedSize()
                }
                if NetworkDiagnostics.target(host) == nil {
                    Text("Enter a domain without a scheme, path, or port.").font(.caption).foregroundStyle(.secondary)
                }
                if ready {
                    if !groups.isEmpty {
                        Picker("Proxy Group", selection: $group) {
                            Text("Skip").tag("")
                            ForEach(groups, id: \.name) { proxy in
                                Text(verbatim: proxy.name).tag(proxy.name)
                            }
                        }
                        if let selection = groups.first(where: { $0.name == group })?.now {
                            LabeledContent("Selected node") { Text(verbatim: selection) }
                        }
                    }
                    Toggle("Also test a direct connection", isOn: $direct)
                }
            }
            .disabled(running)
            if running {
                HStack {
                    ProgressView().controlSize(.small)
                    if let stage {
                        Text(verbatim: stage.title)
                    } else {
                        Text("Checking network…")
                    }
                    Spacer()
                    Button("Cancel", role: .cancel) { running = false }
                }
            } else {
                Button {
                    editing = false
                    report = nil
                    stage = nil
                    running = true
                } label: {
                    Label(report == nil ? "Run Diagnostics" : "Run Again", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(NetworkDiagnostics.target(host) == nil)
                .accessibilityIdentifier("diagnostics.run")
            }
        } footer: {
            if direct {
                Text("The direct check contacts this site outside the proxy and reveals your network address to it.")
            } else if ready {
                Text("Checks DNS and HTTPS for this site. Select a group to test its route separately.")
            } else {
                Text("Checks system DNS and HTTPS. Connect the VPN to test mihomo and proxy groups.")
            }
        }
    }

    @ViewBuilder
    private func reportSections(_ report: NetworkReport) -> some View {
        Section {
            if let path = report.path {
                LabeledContent("Network") {
                    VStack(alignment: .trailing) {
                        Text(path.kind.title)
                        Text(verbatim: [path.ipv4 ? "IPv4" : nil, path.ipv6 ? "IPv6" : nil].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption)
                    }
                }
            }
            ForEach(report.results) { result in
                LabeledContent {
                    Text(verbatim: result.detail).monospacedDigit().multilineTextAlignment(.trailing)
                } label: {
                    Label {
                        Text(result.id.title)
                    } icon: {
                        Image(systemName: result.symbol).foregroundStyle(result.tint)
                    }
                }
            }
            if let issue = report.firstIssue {
                Label(issue.advice, systemImage: "lightbulb").font(.callout)
                if ready, issue == .proxyGroup || issue == .https {
                    NavigationLink { ProxiesView(transport: client) } label: { Text("Proxies") }
                }
            }
        } header: {
            Text("Check Results")
        }
        if let timings = report.timings {
            Section("HTTPS Timing") {
                timing("DNS", timings.dns)
                timing("Connection setup", timings.connection)
                timing("TLS", timings.tls)
                timing("Time to first byte", timings.firstByte)
            }
        }
        Section {
            ShareLink(item: report.summary) {
                Label("Share Redacted Report", systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("diagnostics.share")
        } footer: {
            Text("The report excludes addresses, domains, profile and node names.")
        }
    }

    @ViewBuilder
    private func timing(_ key: LocalizedStringKey, _ value: Int?) -> some View {
        if let value {
            LabeledContent(key) { Text(verbatim: "\(value) ms").monospacedDigit() }
        }
    }
}

private extension NetworkReport.Check {
    var title: String {
        switch self {
        case .path: String(localized: "Network path")
        case .vpn: "VPN"
        case .controller: String(localized: "Core connection")
        case .systemDNS: String(localized: "System DNS")
        case .coreDNS: String(localized: "mihomo DNS")
        case .https: "HTTPS"
        case .proxyGroup: String(localized: "Proxy Group")
        case .direct: String(localized: "Direct connection")
        }
    }

    var advice: LocalizedStringKey {
        switch self {
        case .path: "Check Wi-Fi or cellular service, then try again."
        case .vpn, .controller: "Reconnect the VPN to restore communication with the core."
        case .systemDNS, .coreDNS: "Compare answers in DNS Toolbox."
        case .https: "Check the HTTP status and test a second site to narrow down the issue."
        case .proxyGroup: "Select another node in this group and run the check again."
        case .direct: "The direct check failed. Check the network or keep using a proxy."
        }
    }
}

private extension NetworkReport.Result {
    var symbol: String {
        if outcome == .skipped { return "minus.circle" }
        return outcome.isFailure ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
    }

    var tint: Color { outcome == .skipped ? .secondary : outcome.isFailure ? .orange : .green }

    var detail: String {
        let status: String = switch outcome {
        case .passed: milliseconds == nil ? String(localized: "Connected") : ""
        case .failed: String(localized: "Failed")
        case .timedOut: String(localized: "Timed out")
        case .skipped: id == .vpn ? String(localized: "Disconnected") : String(localized: "Skipped")
        case .refused: String(localized: "Could not connect")
        case .tls: String(localized: "TLS error")
        case .noAddress: String(localized: "No address")
        case .http(let code): "HTTP \(code)"
        }
        return [status, milliseconds.map { "\($0) ms" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

private extension NetworkReport {
    var summary: String {
        var lines = ["ProxyCat · " + String(localized: "Network Diagnostics")]
        lines += results.map { "\($0.id.title) — \($0.detail)" }
        if let timings {
            for (label, value) in [("DNS", timings.dns), (String(localized: "Connection setup"), timings.connection),
                                   ("TLS", timings.tls), (String(localized: "Time to first byte"), timings.firstByte)] {
                if let value { lines.append("\(label) — \(value) ms") }
            }
        }
        return lines.joined(separator: "\n")
    }
}
