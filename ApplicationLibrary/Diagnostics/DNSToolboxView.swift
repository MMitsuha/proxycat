import Library
import SwiftUI

struct DNSToolboxView: View {
    private enum Action { case query, dns, fakeIP }
    private struct Query: Equatable {
        let name: String
        let type: DNSRecordType
        var mapping: Bool { DNSLookup.isAddress(name) }
    }
    private struct Answer {
        var system: [String]?
        var systemTime: Int?
        var core: DNSResponse?
        var coreTime: Int?
        var mapping: DNSMapping?
        var error: LocalizedStringKey?
    }

    @Environment(CommandClient.self) private var client
    @Environment(ExtensionEnvironment.self) private var environment
    @State private var name: String
    @State private var type = DNSRecordType.a
    @State private var answer: Answer?
    @State private var history = [Query]()
    @State private var action: Action?
    @State private var confirmReset = false
    @State private var message: LocalizedStringKey?
    @FocusState private var editing: Bool

    init(initialName: String) {
        _name = State(initialValue: DNSLookup.name(initialName) ?? "")
    }

    private var input: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var mapping: Bool { DNSLookup.isAddress(input) }
    private var canQuery: Bool {
        if mapping { return client.isConnected }
        return DNSLookup.name(input) != nil && (type.isAddress || client.isConnected)
    }

    var body: some View {
        Form {
            Section {
                TextField("Domain or IP address", text: $name)
                    .proxyCatUncapitalizedInput()
                    .autocorrectionDisabled()
                    .focused($editing)
                    .accessibilityIdentifier("dns.name")
                    .onSubmit { if canQuery { begin(.query) } }
                if !mapping {
                    Picker("Record type", selection: $type) {
                        ForEach(DNSRecordType.allCases, id: \.self) { type in
                            Text(verbatim: type.rawValue).tag(type)
                        }
                    }
                    .accessibilityIdentifier("dns.type")
                }
                Button { begin(.query) } label: {
                    Label(mapping ? "Look Up Mapping" : "Resolve", systemImage: "magnifyingglass")
                        .proxyCatFormActionLabel()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canQuery)
                .accessibilityIdentifier("dns.query")
            } footer: {
                if !client.isConnected {
                    Text("Without VPN, use system DNS for A and AAAA. Connect for other records, caches and IP mappings.")
                } else if mapping {
                    Text("Looks up an existing IP mapping inside meow-rs without sending a DNS request.")
                } else {
                    Text("A and AAAA queries compare system results with meow-rs. The system resolver may use the VPN.")
                }
            }
            .disabled(action != nil)
            if action != nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Spacer()
                    Button("Cancel", role: .cancel) { action = nil }
                }
            }
            if let answer { results(answer) }
            if let message { Text(message).font(.callout) }
            if client.isConnected {
                Section("Cache") {
                    Button("Flush DNS cache") { begin(.dns) }
                        .accessibilityIdentifier("dns.flush")
                    Button("Clear Fake-IP Mappings", role: .destructive) { confirmReset = true }
                }
                .disabled(action != nil)
            }
            if !history.isEmpty { recent }
        }
        .proxyCatForm()
        .navigationTitle("DNS Toolbox")
        .proxyCatInlineTitle()
        .alert("Clear Fake-IP Mappings?", isPresented: $confirmReset) {
            Button("Clear", role: .destructive) { begin(.fakeIP) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Existing connections may need to resolve their domains again.")
        }
        .onChange(of: name) { reset() }
        .onChange(of: type) { reset() }
        .onChange(of: environment.configurationRevision) { reset() }
        .onChange(of: client.isConnected) { reset() }
        .onDisappear {
            reset()
            history.removeAll()
        }
        .task(id: action) {
            guard let action else { return }
            await run(action)
        }
    }

    @ViewBuilder
    private func results(_ result: Answer) -> some View {
        if let mapping = result.mapping {
            Section("IP Mapping") {
                if mapping.enabled {
                    LabeledContent("Fake-IP") { Text(mapping.fake ? "Yes" : "No") }
                    if mapping.host.isEmpty {
                        Text("No cached mapping for this address.").foregroundStyle(.secondary)
                    } else {
                        Text(verbatim: mapping.host).textSelection(.enabled)
                        Button("Resolve Domain") { name = mapping.host }
                    }
                } else {
                    Text("IP mapping is disabled in this profile.")
                }
            }
        }
        if let time = result.systemTime {
            Section {
                if let addresses = result.system {
                    ForEach(Array(addresses.enumerated()), id: \.offset) { _, address in
                        HStack {
                            Text(verbatim: address).monospaced().textSelection(.enabled)
                            if client.isConnected {
                                Spacer()
                                Button { name = address } label: {
                                    Image(systemName: "arrow.turn.down.right")
                                }
                                .accessibilityLabel("Look Up Mapping")
                            }
                        }
                    }
                } else {
                    Text("No address").foregroundStyle(.secondary)
                }
            } header: { timingHeader("System DNS", time) }
        }
        if let time = result.coreTime {
            Section {
                if let response = result.core {
                    LabeledContent("Status") { Text(verbatim: response.statusText) }
                    if response.truncated { Text("Truncated response").foregroundStyle(.orange) }
                    if let records = response.answers, !records.isEmpty {
                        rows(records)
                    } else {
                        Text("No answer records").foregroundStyle(.secondary)
                    }
                    if let authority = response.authority, !authority.isEmpty {
                        DisclosureGroup("Authority") { rows(authority) }
                    }
                }
            } header: { timingHeader("meow-rs DNS", time) }
        }
        if let error = result.error {
            Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
        }
    }

    private func timingHeader(_ title: LocalizedStringKey, _ time: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(verbatim: "\(time) ms").monospacedDigit()
        }
    }

    private func rows(_ records: [DNSResponse.Record]) -> some View {
        ForEach(records.indices, id: \.self) { index in
            let record = records[index]
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(verbatim: DNSRecordType.name(for: record.type)).bold()
                    Text(verbatim: record.name)
                    Spacer()
                    Text(verbatim: "TTL \(record.ttl) s").fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                Text(verbatim: record.data).monospaced().textSelection(.enabled)
            }
            .contextMenu {
                Button("Copy") { ProxyCatUI.copyToClipboard(record.data) }
            }
        }
    }

    private var recent: some View {
        Section {
            ForEach(history.indices, id: \.self) { index in
                let query = history[index]
                Button {
                    name = query.name
                    type = query.type
                } label: {
                    HStack {
                        Text(verbatim: query.name)
                        Spacer()
                        Text(verbatim: query.mapping ? "IP" : query.type.rawValue).foregroundStyle(.secondary)
                    }
                }
            }
            Button("Clear", role: .destructive) { history.removeAll() }
        } header: {
            Text("Recent Queries")
        } footer: {
            Text("Only queries from this screen are shown. History is discarded when you leave.")
        }
        .disabled(action != nil)
    }

    private func reset() {
        action = nil
        message = nil
        answer = nil
    }

    private func begin(_ action: Action) {
        guard self.action == nil else { return }
        editing = false
        reset()
        self.action = action
    }

    private func run(_ action: Action) async {
        let controller = MeowController(transport: client)
        do {
            switch action {
            case .query:
                let query = Query(name: input, type: type)
                var result = Answer()
                if query.mapping {
                    result.mapping = try await controller.dnsMapping(address: query.name)
                } else {
                    if query.type.isAddress {
                        let start = ContinuousClock.now
                        result.system = try? await DNSLookup.system(query.name, type: query.type)
                        result.systemTime = NetworkDiagnostics.elapsed(since: start)
                    }
                    try Task.checkCancellation()
                    if client.isConnected {
                        let start = ContinuousClock.now
                        do {
                            result.core = try await controller.queryDNS(name: query.name, type: query.type)
                        } catch {
                            result.error = "Check that DNS is enabled in the running profile."
                        }
                        result.coreTime = NetworkDiagnostics.elapsed(since: start)
                    }
                }
                try Task.checkCancellation()
                answer = result
                history.removeAll { $0 == query }
                history.insert(query, at: 0)
                history = Array(history.prefix(12))
            case .dns:
                try await controller.flushDNSCache()
                try Task.checkCancellation()
                message = "DNS cache cleared."
            case .fakeIP:
                try await controller.flushFakeIP()
                try Task.checkCancellation()
                message = "Fake-IP mappings cleared."
            }
        } catch {
            guard !Task.isCancelled else { return }
            message = "The core could not complete the DNS operation."
        }
        self.action = nil
    }
}
