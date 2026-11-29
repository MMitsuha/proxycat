import Library
import SwiftUI

public struct ConnectionsView: View {
    @Environment(ExtensionProfile.self) private var profile
    @Environment(\.scenePhase) private var scenePhase

    @State private var store: ConnectionsStore
    @State private var confirmCloseAll = false
    @State private var selectedConnection: Connection?

    public init(transport: any ControllerTransport) {
        _store = State(initialValue: ConnectionsStore(transport: transport))
    }

    public var body: some View {
        Group {
            if profile.isConnected {
                monitor
            } else {
                ProxyCatEmptyState(
                    title: "Connect first to view connections",
                    systemImage: "powerplug.portrait"
                )
            }
        }
        .navigationTitle("Connections")
        .navigationBarTitleDisplayMode(.inline)
        .background(ProxyCatUI.pageBackground.ignoresSafeArea())
        .task(id: profile.isConnected && scenePhase == .active) {
            if !Task.isCancelled, profile.isConnected, scenePhase == .active {
                store.start()
            } else if !Task.isCancelled {
                store.stop()
            }
        }
        .onDisappear { store.stop() }
        .onChange(of: profile.isConnected) { _, connected in
            if !connected {
                selectedConnection = nil
                confirmCloseAll = false
            }
        }
        .sheet(item: $selectedConnection) { connection in
            ConnectionDetailSheet(connection: connection, store: store)
        }
        .errorAlert(
            Binding(
                get: { selectedConnection == nil ? store.actionError : nil },
                set: { if $0 == nil { store.clearActionError() } }
            ),
            title: "Action failed"
        )
    }

    private var monitor: some View {
        @Bindable var store = store

        return List {
            ConnectionOverview(
                count: store.hasSnapshot ? store.connections.count : nil,
                download: store.hasSnapshot ? store.downloadTotal : nil,
                upload: store.hasSnapshot ? store.uploadTotal : nil,
                isLive: store.isStreaming,
                isRetrying: store.loadError != nil
            )
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))

            Section {
                if store.filteredConnections.isEmpty {
                    emptyState
                        .listRowBackground(Color.clear)
                } else {
                    ForEach(store.filteredConnections) { connection in
                        connectionButton(connection)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .proxyCatForm()
        .accessibilityIdentifier("connections.list")
        .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search connections")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Sort connections", selection: $store.sortOrder) {
                        ForEach(ConnectionSortOrder.allCases, id: \.self) { order in
                            Text(order.title).tag(order)
                        }
                    }
                } label: {
                    Label("Sort connections", systemImage: "arrow.up.arrow.down")
                }
                .accessibilityValue(store.sortOrder.title)
                .accessibilityIdentifier("connections.sort")

                Button(role: .destructive) {
                    confirmCloseAll = true
                } label: {
                    Label("Close all", systemImage: "xmark.circle")
                }
                .disabled(!store.isStreaming || store.connections.isEmpty || store.isClosing)
                .accessibilityIdentifier("connections.closeAll")
            }
        }
        .alert("Close all connections?", isPresented: $confirmCloseAll) {
            Button("Close all", role: .destructive) {
                guard store.isStreaming, !store.connections.isEmpty else { return }
                Task { await store.closeAll() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func connectionButton(_ connection: Connection) -> some View {
        Button {
            selectedConnection = connection
        } label: {
            ConnectionRow(connection: connection, isLive: store.isStreaming)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("connections.row.\(connection.id)")
        .swipeActions(edge: .trailing) {
            if store.isStreaming && !store.isClosing {
                Button(role: .destructive) {
                    Task { await store.close(id: connection.id) }
                } label: {
                    Label("Close", systemImage: "xmark.circle")
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if let error = store.loadError, store.connections.isEmpty {
            ProxyCatLoadFailureView(message: error)
        } else if !store.hasSnapshot {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        } else if store.connections.isEmpty {
            ProxyCatEmptyState(title: "No active connections", systemImage: "tray")
        } else {
            ProxyCatEmptyState(
                title: "No matching connections",
                systemImage: "magnifyingglass",
                description: "Try another search term."
            )
        }
    }
}

private extension ConnectionSortOrder {
    var title: LocalizedStringKey {
        switch self {
        case .newest: "Newest first"
        case .traffic: "Most traffic"
        case .speed: "Highest speed"
        }
    }
}
