import Library
import SwiftUI

struct RuleMetadataView: View {
    @Binding var test: RuleTestCase

    var body: some View {
        Form {
            Section {
                field(.destinationIP, "Destination IP", "192.0.2.1")
                field(.sniffHost, "Sniffed hostname", "example.org")
                field(.sourceIP, "Source IP", "192.0.2.10")
                field(.sourcePort, "Source port", "1–65535")
                field(.dscp, "DSCP", "0–63")
            } footer: {
                Text("Empty fields stay unknown. A destination IP lets you test a domain against IP rules without DNS.")
            }
            Section("Process") {
                field(.process, "Process name", "Browser")
                field(.processPath, "Process Path", "/Applications/…")
                field(.uid, "UID", "501")
            }
            Section("Inbound") {
                field(.inboundType, "Inbound type", "TUN, HTTP, SOCKS5")
                field(.inboundName, "Inbound name", "tun-in")
                field(.inboundIP, "Inbound IP", "127.0.0.1")
                field(.inboundPort, "Inbound port", "1–65535")
                field(.inboundUser, "Inbound user", "user")
                field(.rematchName, "Rematch name", "route")
            }
            Button("Reset", role: .destructive) {
                for field in RuleTestCase.Field.allCases { test[field] = "" }
            }
            .disabled(!test.hasMetadata)
        }
        .proxyCatForm()
        .navigationTitle("Connection Details")
        .proxyCatInlineTitle()
        .scrollDismissesKeyboard(.interactively)
    }

    private func field(_ key: RuleTestCase.Field, _ title: LocalizedStringKey, _ prompt: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: Binding(get: { test[key] }, set: { test[key] = $0 }),
                      prompt: Text(verbatim: prompt))
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .proxyCatUncapitalizedInput()
                .autocorrectionDisabled()
                .accessibilityIdentifier("ruleTest." + key.rawValue)
        }
    }
}

struct RuleSourceView: View {
    let profile: Profile?
    let rule: RuleTestResult.Location
    let test: RuleTestCase

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if rule.module {
                    if let scope = rule.scope, let id = UUID(uuidString: scope),
                       let source = ModuleStore.shared.modules.first(where: { $0.id == id }) {
                        NavigationLink {
                            ModuleEditorView(module: source, remote: !source.url.isEmpty)
                        } label: {
                            Label(source.name, systemImage: "puzzlepiece.extension")
                        }
                    } else {
                        Text("Module rules")
                    }
                    Text(verbatim: "#\(rule.line)")
                } else {
                    if let scope = rule.scope { Text(verbatim: scope) }
                    else { Text("Profile rules") }
                    Text(verbatim: "#\(rule.position)")
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            Text(verbatim: rule.text)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            if let profile, !rule.module, rule.line > 0 {
                RuleLocationActions(profile: profile, rule: rule, test: test)
            }
        }
    }
}

struct RuleTraceView: View {
    let result: RuleTestResult
    let test: RuleTestCase
    let profile: Profile
    @State private var steps: [RuleTestResult.Step]?
    @State private var failed = false

    var body: some View {
        Group {
            if let rows = result.trace ?? steps {
                List(rows.indices, id: \.self) { index in
                    let step = rows[index]
                    let indicator = style(for: step.reason)
                    VStack(alignment: .leading, spacing: 8) {
                        Label(ruleStepReason(step.reason), systemImage: indicator.symbol)
                            .foregroundStyle(indicator.color)
                            .font(.subheadline.weight(.medium))
                        RuleSourceView(profile: profile, rule: step.rule, test: test)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.proxyCatGrouped)
                .overlay {
                    if rows.isEmpty { Text("No matching rule").foregroundStyle(.secondary) }
                }
            } else if failed {
                Text("Could not read the profile or module rules.")
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Rule Trace")
        .proxyCatInlineTitle()
        .task {
            // Batch results retain only a summary. Request a detailed offline
            // replay for this case alone to avoid storing cases × rules.
            guard result.trace == nil else { return }
            do {
                let replay = try await RuleTester.run([test], profile: profile, controller: nil, trace: true)
                steps = replay.first?.trace ?? []
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func style(for reason: String) -> (symbol: String, color: Color) {
        switch reason {
        case "match": ("checkmark.circle.fill", .green)
        case "enter": ("arrow.turn.down.right", .accentColor)
        case "pass", "outsideSet": ("arrow.down.circle", .secondary)
        default: reason.hasSuffix("Mismatch") ? ("minus.circle", .secondary) : ("questionmark.circle", .orange)
        }
    }
}

func formattedRuleEndpoint(host: String, port: Int) -> String {
    let formattedHost = host.contains(":") ? "[\(host)]" : host
    return "\(formattedHost):\(port)"
}

func ruleStepReason(_ reason: String) -> LocalizedStringKey {
    switch reason {
    case "match": "Matched"
    case "enter": "Entered sub-rule"
    case "pass": "Pass through to next rule"
    case "domainMismatch": "Domain did not match"
    case "ipMismatch": "IP or network did not match"
    case "portMismatch": "Port did not match"
    case "processMismatch": "Process or UID did not match"
    case "networkMismatch": "Protocol did not match"
    case "outsideSet": "Not in rule set"
    case "logicMismatch": "Condition not met"
    case "contextMismatch": "Connection details did not match"
    case "dns": "This rule needs a destination address. Enter one or enable DNS."
    case "address": "This rule needs a destination IP and forbids DNS lookup."
    case "geo": "Required GEO or ASN data is unavailable."
    case "process": "The originating app or process is unknown."
    case "provider": "The local rule set is missing or unreadable."
    case "context": "This rule needs more connection details."
    default: "This rule could not be evaluated offline."
    }
}
