import Library
import SwiftUI

struct ProxyGroupCard: View {
    let group: Proxy
    let store: ProxiesStore
    let search: String
    let order: ProxySortOrder
    let hideUnavailable: Bool
    let showCards: Bool
    let scroll: ScrollViewProxy

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var qualityMember: ProxyMember?

    var body: some View {
        ProxyCollectionCard(
            name: group.name, type: group.type, count: store.memberCount(in: group),
            summary: store.selectedLeaf(of: group), isExpanded: store.isExpanded(group.name),
            toggle: { store.toggleExpanded(group.name) }
        ) {
            if group.isPinned {
                ProxyIconButton(
                    title: "Restore automatic selection", symbol: "pin.slash",
                    isBusy: store.isChangingRouting(in: group.name)
                ) {
                    Task { await store.unpin(group) }
                }
                .disabled(store.groupTesting.contains(group.name))
            }
            ProxyIconButton(
                title: "Test group latency", symbol: "stopwatch",
                isBusy: store.groupTesting.contains(group.name)
            ) {
                HapticFeedback.impact.play()
                Task { await store.testGroup(group) }
            }
            .disabled(store.isChangingRouting(in: group.name))
            .accessibilityIdentifier("proxies.test.\(group.name)")
        } content: {
            let members = store.members(
                in: group, search: search, groupSearch: store.groupSearch(group.name),
                order: order, hideUnavailable: hideUnavailable
            )
            HStack(spacing: 8) {
                ProxySearchField(
                    text: Binding(get: { store.groupSearch(group.name) }, set: { store.setGroupSearch($0, in: group.name) }),
                    prompt: "Filter this group"
                )
                if let selected = group.now, members.contains(where: { $0.name == selected }) {
                    ProxyIconButton(title: "Jump to selected node", symbol: "scope") {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) {
                            scroll.scrollTo(ProxyMemberLocation(group: group.name, node: selected), anchor: .center)
                        }
                    }
                }
            }
            ProxyMemberGrid(isCardLayout: showCards, isEmpty: members.isEmpty) {
                ForEach(members) { member in
                    ProxyMemberCard(
                        member: member, order: order, url: store.testURL(for: group), isSelected: group.now == member.name,
                        isTesting: store.isTesting(member.name, in: group),
                        isChangingRouting: store.isChangingRouting(in: group.name) || store.groupTesting.contains(group.name),
                        onSelect: group.isSelectable ? { Task { await store.select(group: group, name: member.name) } } : nil,
                        onTest: { Task { await store.testNode(member.name, in: group) } },
                        onQuality: { qualityMember = member }
                    )
                    .id(ProxyMemberLocation(group: group.name, node: member.name))
                }
            }
        }
        .sheet(item: $qualityMember) { member in
            ProxyQualityView(member: member, store: store, source: .group(group))
        }
    }
}

struct ProxyProviderCard: View {
    let provider: ProxyProvider
    let store: ProxiesStore
    let search: String
    let order: ProxySortOrder
    let showCards: Bool
    @State private var qualityMember: ProxyMember?

    var body: some View {
        ProxyCollectionCard(
            name: provider.name, type: provider.vehicleType, count: provider.nodes.count,
            summary: provider.updatedAt?.formatted(date: .abbreviated, time: .shortened),
            isExpanded: store.isExpanded(provider.name, provider: true),
            toggle: { store.toggleExpanded(provider.name, provider: true) }
        ) {
            ProxyIconButton(
                title: "Update proxy provider", symbol: "arrow.clockwise",
                isBusy: store.providerUpdating.contains(provider.name)
            ) {
                Task { await store.updateProvider(provider) }
            }
            .disabled(store.isBatchUpdating)
            ProxyIconButton(
                title: "Test provider latency", symbol: "stopwatch",
                isBusy: store.providerTesting.contains(provider.name)
            ) {
                HapticFeedback.impact.play()
                Task { await store.testProvider(provider) }
            }
            .disabled(provider.nodes.isEmpty)
        } content: {
            let members = store.members(in: provider, search: search, order: order)
            ProxyMemberGrid(isCardLayout: showCards, isEmpty: members.isEmpty) {
                ForEach(members) { member in
                    ProxyMemberCard(
                        member: member, order: order, url: store.testURL(for: provider), isSelected: false,
                        isTesting: store.isTesting(member.name, in: provider), isChangingRouting: false,
                        onSelect: nil, onTest: { Task { await store.testNode(member.name, in: provider) } },
                        onQuality: { qualityMember = member }
                    )
                }
            }
        }
        .sheet(item: $qualityMember) { member in
            ProxyQualityView(member: member, store: store, source: .provider(provider))
        }
    }
}

private struct ProxyMemberLocation: Hashable {
    let group: String
    let node: String
}

private struct ProxyCollectionCard<Actions: View, Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let name: String
    let type: String
    let count: Int
    let summary: String?
    let isExpanded: Bool
    let toggle: () -> Void
    @ViewBuilder let actions: () -> Actions
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2), toggle)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Text("\(type) · \(count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let summary {
                                Text(summary)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text(isExpanded ? "Collapse" : "Expand"))
                actions()
            }
            if isExpanded {
                Divider()
                content()
            }
        }
        .proxyCatCard()
    }
}

private struct ProxyMemberGrid<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var dynamicType

    let isCardLayout: Bool
    let isEmpty: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if isEmpty {
            Text("No matching nodes")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
        } else {
            let columns: [GridItem] = isCardLayout && !dynamicType.isAccessibilitySize
                ? [GridItem(.adaptive(minimum: 148), spacing: 8)] : [GridItem(.flexible())]
            LazyVGrid(columns: columns, spacing: 8, content: content)
        }
    }
}
