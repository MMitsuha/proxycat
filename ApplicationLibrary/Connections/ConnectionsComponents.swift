import Library
import SwiftUI

struct ConnectionOverview: View {
    let count: Int?
    let download: Int64?
    let upload: Int64?
    let isLive: Bool
    let isRetrying: Bool

    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                if let count {
                    Label {
                        Text("\(count) active connections")
                    } icon: {
                        Image(systemName: "circle.fill")
                            .imageScale(.small)
                            .foregroundStyle(isLive ? Color.green : Color.secondary)
                    }
                    .font(.subheadline.weight(.semibold))
                }
                if isRetrying {
                    Label("Retrying updates", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                } else if count == nil {
                    Label("Waiting for updates", systemImage: "circle.dotted")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 2)

            let layout = dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(spacing: 8))
            layout {
                metric("Total downloaded", image: "arrow.down", tint: .green, bytes: download)
                metric("Total uploaded", image: "arrow.up", tint: .blue, bytes: upload)
            }
        }
        .padding(.vertical, 4)
    }

    private func metric(_ title: LocalizedStringKey, image: String, tint: Color, bytes: Int64?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ProxyCatMetricHeader(title: title, systemImage: image, tint: tint)
            Text(bytes.map(ByteFormatter.string) ?? "—")
                .font(.system(.title3, design: .rounded, weight: .semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .proxyCatCard()
        .accessibilityElement(children: .combine)
    }
}

struct ConnectionRow: View {
    let connection: Connection
    let isLive: Bool

    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        let target = connection.metadata.targetAddress
        let route = [connection.rule, connection.primaryChain]
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
        let total = ByteFormatter.string(connection.totalBytes)

        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(target.isEmpty ? "—" : target)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(dynamicType.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                Spacer(minLength: 0)
                if !connection.metadata.network.isEmpty {
                    NetworkBadge(network: connection.metadata.network)
                }
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if !route.isEmpty {
                    Label(route, systemImage: "arrow.triangle.branch")
                        .lineLimit(dynamicType.isAccessibilitySize ? 2 : 1)
                }
                Spacer(minLength: 0)
                Text(connection.start, style: .relative)
                    .lineLimit(1)
                    .accessibilityLabel("Started")
                    .accessibilityValue(connection.start.formatted(date: .abbreviated, time: .standard))
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            let layout = dynamicType.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                : AnyLayout(HStackLayout(spacing: 12))
            layout {
                if isLive {
                    rate(connection.downloadSpeed, title: "Download", image: "arrow.down", tint: .green)
                    rate(connection.uploadSpeed, title: "Upload", image: "arrow.up", tint: .blue)
                }
                Text(total)
                    .frame(maxWidth: .infinity, alignment: dynamicType.isAccessibilitySize ? .leading : .trailing)
                    .accessibilityLabel("Total")
                    .accessibilityValue(total)
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    private func rate(_ bytes: Int64, title: LocalizedStringKey, image: String, tint: Color) -> some View {
        let speed = ByteFormatter.rate(bytes)
        return HStack(spacing: 4) {
            Image(systemName: image)
                .foregroundStyle(tint)
            Text(speed)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(speed)
    }
}

private struct NetworkBadge: View {
    let network: String

    var body: some View {
        ProxyCatBadge(text: network.uppercased(), tint: color)
    }

    private var color: Color {
        switch network.lowercased() {
        case "tcp": .blue
        case "udp": .purple
        default: .secondary
        }
    }
}

struct ConnectionDetailSheet: View {
    let store: ConnectionsStore
    @State private var lastConnection: Connection
    @Environment(\.dismiss) private var dismiss

    init(connection: Connection, store: ConnectionsStore) {
        self.store = store
        _lastConnection = State(initialValue: connection)
    }

    private var currentConnection: Connection? {
        store.connections.first { $0.id == lastConnection.id }
    }

    var body: some View {
        let current = currentConnection
        let connection = current ?? lastConnection
        let metadata = connection.metadata
        let isLive = store.isStreaming && current != nil

        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(metadata.targetAddress.isEmpty ? "—" : metadata.targetAddress)
                            .font(.headline)
                            .textSelection(.enabled)
                        status(isLive: isLive)
                            .font(.caption.weight(.medium))
                    }
                    .padding(.vertical, 4)
                }

                Section("Traffic") {
                    if isLive {
                        field("Download speed", ByteFormatter.rate(connection.downloadSpeed))
                        field("Upload speed", ByteFormatter.rate(connection.uploadSpeed))
                    }
                    field("Download", ByteFormatter.string(connection.download))
                    field("Upload", ByteFormatter.string(connection.upload))
                    field("Started", connection.start.formatted(date: .abbreviated, time: .standard))
                }

                Section("Routing") {
                    field("Rule", connection.rule)
                    if !connection.rulePayload.isEmpty { field("Payload", connection.rulePayload) }
                    field("Chain", connection.chains.joined(separator: " ← "))
                }

                Section("Target") {
                    if !metadata.host.isEmpty { field("Host", metadata.host) }
                    if !metadata.destinationAddress.isEmpty { field("Destination", metadata.destinationAddress) }
                    field("Network", metadata.network.uppercased())
                    field("Type", metadata.type)
                    if let sniff = metadata.sniffHost, !sniff.isEmpty { field("SNI", sniff) }
                }

                Section("Source") {
                    field("Address", metadata.sourceAddress)
                    if !metadata.process.isEmpty { field("Process", metadata.process) }
                    if !metadata.processPath.isEmpty { field("Process Path", metadata.processPath) }
                    field("ID", connection.id)
                }

                if isLive {
                    Section {
                        Button("Close connection", role: .destructive) {
                            Task { await store.close(id: connection.id) }
                        }
                        .disabled(store.isClosing)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .proxyCatForm()
            .navigationTitle("Connection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .errorAlert(
                Binding(
                    get: { store.actionError },
                    set: { if $0 == nil { store.clearActionError() } }
                ),
                title: "Action failed"
            )
        }
        .onChange(of: current, initial: true) { _, connection in
            if let connection { lastConnection = connection }
        }
    }

    @ViewBuilder
    private func status(isLive: Bool) -> some View {
        if isLive {
            Label {
                Text("Active")
            } icon: {
                Image(systemName: "circle.fill")
                    .foregroundStyle(.green)
            }
        } else if store.isStreaming {
            Label("Connection ended", systemImage: "stop.circle")
                .foregroundStyle(.secondary)
        } else {
            Label("Waiting for updates", systemImage: "circle.dotted")
                .foregroundStyle(.secondary)
        }
    }

    private func field(_ key: LocalizedStringKey, _ value: String) -> some View {
        LabeledContent {
            Text(value.isEmpty ? "—" : value)
                .font(.subheadline.monospaced())
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        } label: {
            Text(key)
                .font(.subheadline)
        }
    }
}
