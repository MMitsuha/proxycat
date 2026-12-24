import Library
import SwiftUI

public struct ProfileDoctorView: View {
    @Environment(ProfileStore.self) private var store
    @Environment(RuntimeSettings.self) private var settings
    @State private var selectedID: UUID?
    @State private var refreshID = UUID()
    @State private var state: LoadState = .checking

    public init() {}

    private enum LoadState {
        case checking
        case failed
        case loaded([ProfileDoctor.Severity: [ProfileDoctor.Finding]])
    }

    private struct Request: Equatable {
        let profile: Profile
        let settings: RuntimeSettings.Snapshot
        let refreshID: UUID
    }

    private var selection: Profile? {
        store.profiles.first { $0.id == selectedID } ?? store.active ?? store.profiles.first
    }

    private var isChecking: Bool {
        if case .checking = state { return true }
        return false
    }

    public var body: some View {
        Group {
            if let profile = selection {
                let request = Request(profile: profile, settings: settings.snapshot, refreshID: refreshID)
                List {
                    Section {
                        Picker("Profile", selection: Binding(get: { profile.id }, set: { selectedID = $0 })) {
                            ForEach(store.profiles) { item in
                                Text(verbatim: item.name).tag(item.id)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("profileDoctor.profile")
                    } footer: {
                        Text("Checks the saved YAML on this device. Modules, remote data and connection tests are excluded. Selecting a profile here leaves the active VPN unchanged.")
                    }
                    results
                }
                .listStyle(.proxyCatGrouped)
                .task(id: request) { await check(request) }
                .toolbar {
                    Button {
                        refreshID = UUID()
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(isChecking)
                    .accessibilityIdentifier("profileDoctor.refresh")
                }
            } else {
                ProxyCatEmptyState(
                    title: "No profiles", systemImage: "doc.text.magnifyingglass",
                    description: "Add a profile in Profiles to check its YAML."
                )
            }
        }
        .navigationTitle("Config Doctor")
        .proxyCatInlineTitle()
    }

    @ViewBuilder private var results: some View {
        switch state {
        case .checking:
            ProgressView("Checking profile…")
        case .failed:
            ProxyCatLoadFailureView(message: String(localized: "Could not check the saved profile.", bundle: .main)) {
                refreshID = UUID()
            }
        case let .loaded(sections):
            if sections.isEmpty {
                Label("No issues found in these checks.", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("profileDoctor.clear")
            }
            ForEach(ProfileDoctor.Severity.allCases, id: \.self) { severity in
                if let findings = sections[severity] {
                    Section {
                        ForEach(findings.indices, id: \.self) { index in
                            DoctorFindingRow(finding: findings[index])
                        }
                    } header: {
                        HStack {
                            Text(severity.title)
                            Text(verbatim: findings.count.formatted()).monospacedDigit()
                        }
                    }
                }
            }
        }
    }

    private func check(_ request: Request) async {
        state = .checking
        do {
            let findings = try await ProfileDoctor.check(request.profile, in: store, settings: request.settings)
            try Task.checkCancellation()
            state = .loaded(Dictionary(grouping: findings, by: \.severity))
        } catch {
            if !Task.isCancelled { state = .failed }
        }
    }
}

private extension ProfileDoctor.Severity {
    var title: LocalizedStringKey {
        switch self {
        case .error: "Errors"
        case .warning: "Warnings"
        case .info: "Information"
        }
    }

    var symbol: (name: String, color: Color) {
        switch self {
        case .error: ("xmark.octagon.fill", .red)
        case .warning: ("exclamationmark.triangle.fill", .orange)
        case .info: ("info.circle", .secondary)
        }
    }
}

private struct DoctorFindingRow: View {
    let finding: ProfileDoctor.Finding

    var body: some View {
        let symbol = finding.severity.symbol
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol.name)
                .foregroundStyle(symbol.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline)
                    Spacer(minLength: 4)
                    if finding.line > 0 {
                        Text("Line \(finding.line)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if let name = finding.subject {
                    Text(verbatim: name)
                        .font(.subheadline.monospaced())
                        .textSelection(.enabled)
                }
                Text(advice)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("profileDoctor.\(finding.code.rawValue).\(finding.line)")
    }

    private var title: LocalizedStringKey {
        switch finding.code {
        case .invalidYAML: "Could not parse the profile"
        case .invalidDefinition: "Invalid node or group"
        case .duplicateName: "Duplicate name"
        case .missingTarget: "Unknown node or group"
        case .missingProvider: "Unknown provider"
        case .missingSubRule: "Unknown sub-rule"
        case .invalidRule: "Invalid routing rule"
        case .duplicateRule: "Duplicate rule"
        case .shadowedRule: "Rule covered by an earlier rule"
        case .unusedNode: "Unreferenced node"
        case .unusedGroup: "Unreferenced group"
        case .override, .controller, .managedTunnel: "Managed by ProxyCat"
        case .invalidRoutes: "Invalid iOS routes"
        case .scopedRoutes: "iOS-only routing"
        case .ignoredRoute: "Route setting ignored"
        }
    }

    private var advice: LocalizedStringKey {
        switch finding.code {
        case .invalidYAML:
            "Check the YAML syntax and field types in the profile editor."
        case .invalidDefinition:
            "Check the name, type and options of this entry."
        case .duplicateName:
            "Choose a unique name and update the references to it."
        case .missingTarget:
            "Check the spelling or define this node or group in the profile."
        case .missingProvider:
            "Check the name in proxy-providers or rule-providers."
        case .missingSubRule:
            "Check the target name in sub-rules."
        case .invalidRule:
            "Check the rule type, matching condition and destination."
        case .duplicateRule:
            "This repeats line \(finding.relatedLine ?? 0). Review whether you need both copies."
        case .shadowedRule:
            "Line \(finding.relatedLine ?? 0) matches first. Move this rule earlier if it should take priority."
        case .unusedNode, .unusedGroup:
            "No explicit reference was found in the profile. Check GLOBAL and modules before removing it."
        case .override:
            "When the VPN loads this profile, ProxyCat uses \(finding.value ?? "") for this field."
        case .controller:
            "ProxyCat applies its own controller settings. Review Web UI in Settings."
        case .managedTunnel:
            "The system VPN manages this field when the tunnel starts."
        case .invalidRoutes:
            "Use full or profile. The profile mode requires explicit CIDRs in tun.route-address and does not support route sets or exclusions."
        case .scopedRoutes:
            "Only iOS supports profile routes. Use full mode to connect on macOS."
        case .ignoredRoute:
            "This field does not change the system routes. On iOS, use profile mode with tun.route-address for specific routes."
        }
    }
}
