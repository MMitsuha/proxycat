#if os(macOS)
import Library
import SwiftUI

/// Keep names in the host process only. Never persist potentially identifying
/// server labels or show selections from another profile or group.
@MainActor @Observable
final class VPNMenuHistory {
    private struct Selection: Equatable {
        let profileID: UUID
        let group: String
        let node: String
    }

    private var selections: [Selection] = []

    func record(_ name: String, group: String, profileID: UUID) {
        let item = Selection(profileID: profileID, group: group, node: name)
        selections.removeAll { $0 == item }
        selections.insert(item, at: 0)
        if selections.count > 30 { selections.removeLast() }
    }

    func recent(in group: String, profileID: UUID, members: [ProxyMember]) -> [ProxyMember] {
        Array(selections.lazy.filter { $0.profileID == profileID && $0.group == group }
            .compactMap { item in members.first { $0.name == item.node } }.prefix(3))
    }

    func lastGroup(for profileID: UUID?) -> String? {
        selections.first { $0.profileID == profileID }?.group
    }
}

/// Only mounted while the menu can reach the running tunnel. A new
/// configuration invalidates the entire snapshot, including in-flight probes.
struct VPNMenuProxies: View {
    private struct Configuration: Equatable {
        let revision: Int
        let profileID: UUID?
    }

    private let environment: ExtensionEnvironment
    private let history: VPNMenuHistory
    @State private var store: ProxiesStore
    @State private var groupName: String?
    @State private var search = ""
    @State private var test: Task<Void, Never>?
    @FocusState private var isSearching: Bool

    init(environment: ExtensionEnvironment, history: VPNMenuHistory) {
        self.environment = environment
        self.history = history
        _store = State(initialValue: ProxiesStore(transport: environment.commandClient))
    }

    private var configuration: Configuration {
        Configuration(revision: environment.configurationRevision, profileID: environment.appliedProfileID)
    }

    private var group: Proxy? {
        let preferred = groupName ?? history.lastGroup(for: configuration.profileID)
        return store.groups.first { $0.name == preferred } ?? store.groups.first(where: \.isSelectable) ?? store.groups.first
    }

    var body: some View {
        VStack(spacing: 8) {
            if store.loadError != nil {
                HStack {
                    Text(store.hasLoaded ? "Action failed" : "Could not load proxies.")
                        .font(.callout)
                    Spacer(minLength: 0)
                    Button("Retry") { Task { await refresh() } }
                        .disabled(store.isRefreshing)
                }
            } else if let group {
                controls(for: group)
                nodeList(in: group)
            } else if store.hasLoaded {
                Text("No proxy groups").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: configuration) {
            guard !Task.isCancelled else { return }
            stopTesting()
            store.reset()
            search = ""
            await refresh()
        }
        .onDisappear {
            stopTesting()
            // An accepted switch still needs to finish closing affected
            // connections according to the user's existing preference.
            if !store.groups.contains(where: { store.isChangingRouting(in: $0.name) }) {
                store.reset()
            }
        }
    }

    private func refresh() async {
        await store.refresh(configurationRevision: configuration.revision, profileID: configuration.profileID)
    }

    @ViewBuilder
    private func controls(for group: Proxy) -> some View {
        HStack {
            Picker("Proxy Group", selection: Binding(
                get: { group.name },
                set: { groupName = $0; search = "" }
            )) {
                ForEach(store.groups, id: \.name) { item in
                    Text(item.name.vpnMenuTitle).tag(item.name)
                }
            }
            .labelsHidden()
            .lineLimit(1)
            .accessibilityIdentifier("vpnMenu.group")
            if group.isPinned {
                Button("Restore automatic selection", systemImage: "pin.slash") {
                    let target = configuration
                    Task {
                        guard isCurrent(target) else { return }
                        await store.unpin(group)
                    }
                }
                .labelStyle(.iconOnly)
                .help("Restore automatic selection")
            }
            Button {
                startTest(in: group)
            } label: {
                if store.groupTesting.contains(group.name) {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "stopwatch")
                }
            }
            // Testing an automatic group releases its pin. Require the
            // explicit unpin action above before doing so from this menu.
            .disabled(group.isPinned)
            .help(group.isPinned ? "Restore automatic selection before testing the group." : "Test group latency")
            .accessibilityLabel(Text("Test group latency"))
            .accessibilityIdentifier("vpnMenu.testGroup")
            .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Refresh", systemImage: "arrow.clockwise") {
                Task { await refresh() }
            }
            .labelStyle(.iconOnly)
            .help("Refresh")
        }
        .disabled(isBusy(in: group))
        HStack {
            if let now = group.now, !now.isEmpty {
                let leaf = store.selectedLeaf(of: group) ?? now
                let current = now == leaf ? now : "\(now) › \(leaf)"
                Label(current, systemImage: group.isPinned ? "pin.fill" : "checkmark.circle.fill")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(current)
            }
            Spacer(minLength: 0)
            Text(group.type)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    private func nodeList(in group: Proxy) -> some View {
        let members = store.members(in: group, search: search, groupSearch: "", order: .configuration, hideUnavailable: false)
        let recent = search.isEmpty ? configuration.profileID.map {
            history.recent(in: group.name, profileID: $0, members: members)
        } ?? [] : []
        let recentNames = Set(recent.map(\.name))
        return VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button("Filter nodes by name", systemImage: "magnifyingglass") { isSearching = true }
                    .keyboardShortcut("f")
                TextField("Filter nodes by name", text: $search)
                    .textFieldStyle(.plain)
                    .focused($isSearching)
                    .accessibilityIdentifier("vpnMenu.search")
                    .onSubmit {
                        if !search.isEmpty, members.count == 1, let member = members.first {
                            select(member, in: group)
                        }
                    }
                if !search.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { search = "" }
                }
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))

            ScrollView {
                LazyVStack(spacing: 2) {
                    if members.isEmpty {
                        Text("No matching nodes").foregroundStyle(.secondary).padding()
                    }
                    if !recent.isEmpty {
                        sectionTitle("Recent nodes")
                        ForEach(recent) { member in nodeRow(member, in: group) }
                    }
                    if recent.count < members.count {
                        if !recent.isEmpty { sectionTitle("Nodes") }
                        ForEach(recent.isEmpty ? members : members.filter { !recentNames.contains($0.name) }) { member in
                            nodeRow(member, in: group)
                        }
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(height: 134)
            .id([group.name, search])
        }
    }

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
    }

    private func nodeRow(_ member: ProxyMember, in group: Proxy) -> some View {
        let selected = member.name == group.now
        let testing = store.isTesting(member.name, in: group)
        return HStack(spacing: 4) {
            Button {
                select(member, in: group)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .opacity(selected ? 1 : 0)
                        .accessibilityHidden(true)
                    Text(member.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .disabled(!group.isSelectable || isBusy(in: group))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(member.name)
            Button {
                startTest(in: group, member: member)
            } label: {
                HStack(spacing: 4) {
                    if testing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(member.delay.map { String(localized: "\($0) ms") } ?? "—")
                        Image(systemName: "stopwatch")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 40, minHeight: 24, alignment: .trailing)
                .contentShape(Rectangle())
            }
            .help("Test latency")
            .accessibilityLabel(Text("Test latency"))
            .accessibilityValue(member.delay.map { Text("\($0) ms") } ?? Text("No latency measurement"))
            .disabled(isBusy(in: group))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .background(Color.accentColor.opacity(selected ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 6))
    }

    private func isBusy(in group: Proxy) -> Bool {
        test != nil || store.isRefreshing || store.isChangingRouting(in: group.name)
    }

    private func isCurrent(_ target: Configuration) -> Bool {
        environment.profile.isConnected && environment.commandClient.isConnected && target == configuration
    }

    private func startTest(in group: Proxy, member: ProxyMember? = nil) {
        guard !isBusy(in: group) else { return }
        let target = configuration
        test = Task {
            defer { if !Task.isCancelled { test = nil } }
            guard !Task.isCancelled, isCurrent(target) else { return }
            if let member { await store.testNode(member.name, in: group) }
            else { await store.testGroup(group) }
        }
    }

    private func stopTesting() {
        test?.cancel()
        test = nil
    }

    private func select(_ member: ProxyMember, in group: Proxy) {
        guard group.isSelectable, !isBusy(in: group), member.name != group.fixed,
              !group.isSelector || member.name != group.now else { return }
        let target = configuration
        Task {
            guard isCurrent(target) else { return }
            await store.select(group: group, name: member.name)
            guard isCurrent(target), store.loadError == nil,
                  let applied = store.groups.first(where: { $0.name == group.name }),
                  applied.now == member.name || applied.fixed == member.name else { return }
            search = ""
            guard let id = target.profileID else { return }
            history.record(member.name, group: group.name, profileID: id)
        }
    }
}
#endif
