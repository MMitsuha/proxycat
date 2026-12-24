import Library
import SwiftUI

public struct ProxiesView: View {
    @Environment(ExtensionProfile.self) private var profile
    @Environment(ExtensionEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: ProxiesStore
    @State private var tab = ProxyTab.groups
    @State private var confirmClearQuality = false
    @AppStorage("io.proxycat.proxies.search") private var search = ""
    @AppStorage("io.proxycat.proxies.sortOrder") private var order = ProxySortOrder.qualityDescending
    @AppStorage("io.proxycat.proxies.hideUnavailable") private var hideUnavailable = false
    @AppStorage("io.proxycat.proxies.showCards") private var showCards = true
    @AppStorage(ProxiesStore.autoCloseKey) private var autoCloseConnections = true

    public init(transport: any ControllerTransport) {
        _store = State(initialValue: ProxiesStore(transport: transport))
    }

    public var body: some View {
        let revision = profile.isConnected ? environment.configurationRevision : nil
        Group {
            if !profile.isConnected {
                ContentUnavailableView(
                    localizedTitle: "Connect first to manage proxies", systemImage: "powerplug.portrait"
                )
            } else if store.hasLoaded {
                proxyBrowser
                    .id(environment.appliedProfileID)
            } else if let error = store.loadError {
                ProxyCatLoadFailureView(message: error) { Task { await store.refresh() } }
            } else {
                ProxyCatLoadingView()
            }
        }
        .background(ProxyCatUI.pageBackground.ignoresSafeArea())
        .navigationTitle("Proxies")
        .proxyCatInlineTitle()
        .task(id: revision) {
            guard !Task.isCancelled else { return }
            if let revision {
                await store.refresh(configurationRevision: revision, profileID: environment.appliedProfileID)
            } else {
                store.reset()
            }
        }
        .onChange(of: environment.appliedProfileID) { _, id in
            if profile.isConnected { store.setQualityProfile(id) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, profile.isConnected { Task { await store.refresh() } }
        }
        .errorAlert(
            Binding(
                get: { store.hasLoaded ? store.loadError : nil },
                set: { if $0 == nil { store.clearLoadError() } }
            ),
            title: "Action failed"
        )
        .alert("Clear all quality history?", isPresented: $confirmClearQuality) {
            Button("Clear", role: .destructive) { store.clearAllQualityHistory() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes local latency tests for all nodes across all profiles.")
        }
    }

    private var proxyBrowser: some View {
        VStack(spacing: 0) {
            controls
            if store.isBatchTesting {
                ProgressView(value: store.batchProgress)
                    .progressViewStyle(.linear)
                    .accessibilityIdentifier("proxies.testProgress")
            } else {
                Divider()
            }
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 12) {
                        switch tab {
                        case .groups:
                            if store.groups.isEmpty {
                                ContentUnavailableView(localizedTitle: "No proxy groups", systemImage: "point.3.connected.trianglepath.dotted")
                            }
                            ForEach(store.groups, id: \.name) { group in
                                ProxyGroupCard(
                                    group: group, store: store, search: search, order: order,
                                    hideUnavailable: hideUnavailable, showCards: showCards, scroll: scroll
                                )
                            }
                        case .providers:
                            if store.providers.isEmpty {
                                ContentUnavailableView(localizedTitle: "No proxy providers", systemImage: "tray")
                            }
                            ForEach(store.providers, id: \.name) { provider in
                                ProxyProviderCard(
                                    provider: provider, store: store, search: search, order: order, showCards: showCards
                                )
                            }
                        }
                    }
                    .padding(.horizontal, ProxyCatUI.pageHorizontalPadding)
                    .padding(.vertical, 12)
                }
                .id(tab)
                .accessibilityIdentifier("proxies.list")
                .scrollDismissesKeyboard(.interactively)
                .refreshable { await store.refresh() }
            }
        }
        .toolbar {
            ToolbarItem(placement: .proxyCatTrailing) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    if store.isRefreshing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(store.isRefreshing)
                .accessibilityLabel(Text("Refresh"))
                .accessibilityIdentifier("proxies.refresh")
            }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            Picker("Proxies", selection: $tab) {
                Text("Groups (\(store.groups.count))").tag(ProxyTab.groups)
                Text("Providers (\(store.providers.count))").tag(ProxyTab.providers)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("proxies.tabs")

            HStack(spacing: 8) {
                ProxySearchField(text: $search, prompt: "Filter nodes by name")
                    .accessibilityIdentifier("proxies.search")

                ProxyIconButton(
                    title: tab == .groups ? "Test all groups" : "Test all providers",
                    symbol: "stopwatch", isBusy: store.isBatchTesting
                ) {
                    let providers = tab == .providers
                    HapticFeedback.impact.play()
                    Task { await store.testAll(providers: providers) }
                }
                .disabled(tab == .groups ? store.groups.isEmpty : store.providers.isEmpty)

                options
            }
        }
        .padding(.horizontal, ProxyCatUI.pageHorizontalPadding)
        .padding(.vertical, 10)
        .background(ProxyCatUI.pageBackground)
    }

    private var options: some View {
        Menu {
            Picker("Sort nodes", selection: $order) {
                ForEach(ProxySortOrder.allCases, id: \.self) { order in
                    Text(order.title).tag(order)
                }
            }
            Picker("Node layout", selection: $showCards) {
                Label("Cards", systemImage: "square.grid.2x2").tag(true)
                Label("List", systemImage: "list.bullet").tag(false)
            }
            if tab == .groups {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) { store.toggleAllGroups() }
                } label: {
                    if store.groups.contains(where: { store.isExpanded($0.name) }) {
                        Label("Collapse all", systemImage: "chevron.up.2")
                    } else {
                        Label("Expand all", systemImage: "chevron.down.2")
                    }
                }
                .disabled(store.groups.isEmpty)
                Toggle("Hide unavailable nodes", isOn: $hideUnavailable)
                Toggle("Close connections on switch", isOn: $autoCloseConnections)
            } else {
                Button {
                    Task { await store.updateAllProviders() }
                } label: {
                    Label("Update all providers", systemImage: "arrow.clockwise")
                }
                .disabled(store.isBatchUpdating || store.providers.isEmpty)
            }
            Divider()
            Button(role: .destructive) { confirmClearQuality = true } label: {
                Label("Clear all quality history", systemImage: "trash")
            }
            .disabled(!store.hasQualityHistory)
            .accessibilityIdentifier("proxies.clearQuality")
        } label: {
            Image(systemName: "ellipsis")
                .proxyIconStyle()
        }
        .accessibilityLabel(Text("Proxy options"))
        .accessibilityIdentifier("proxies.options")
    }
}

private enum ProxyTab: Hashable {
    case groups, providers
}

private extension ProxySortOrder {
    var title: LocalizedStringKey {
        switch self {
        case .configuration: "Configuration order"
        case .latencyAscending: "Lowest latency first"
        case .latencyDescending: "Highest latency first"
        case .qualityAscending: "Lowest quality first"
        case .qualityDescending: "Highest quality first"
        case .availabilityDescending: "Highest availability first"
        case .jitterAscending: "Lowest jitter first"
        case .nameAscending: "Name A–Z"
        case .nameDescending: "Name Z–A"
        }
    }
}
