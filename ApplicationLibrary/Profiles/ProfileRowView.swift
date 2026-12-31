import Library
import SwiftUI

struct ProfileRowView: View {
    let profile: Profile
    let isActive: Bool
    let isSelecting: Bool
    let isRefreshing: Bool
    var featured: Bool = false

    var body: some View {
        let remote = profile.remoteURL != nil
        return HStack(spacing: 12) {
            ProxyCatIconTile(
                systemImage: remote ? "icloud.fill" : "doc.text.fill",
                tint: isActive ? .accentColor : remote ? .teal : .secondary,
                size: featured ? 42 : 32
            )
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: profile.name)
                    .font(featured ? .headline : .body)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if let host = profile.remoteURL?.host() {
                        Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                    } else if remote {
                        Text("Subscription")
                    } else {
                        Text("Local Profile")
                    }
                    if let date = profile.subscriptionUsage?.checkedAt ?? profile.lastUpdated {
                        Text(verbatim: "·").accessibilityHidden(true)
                        Text(date.formatted(.relative(presentation: .named)))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if remote && !isSelecting {
                    SubscriptionStatus(profile: profile, compact: true)
                }
            }
            Spacer(minLength: 0)
            if isRefreshing {
                ProgressView().controlSize(.small)
            } else if isActive && !isSelecting && !featured {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
            }
        }
        .padding(.vertical, featured ? 5 : 2)
        .accessibilityElement(children: .combine)
    }
}

/// Multi-select mode replaces tap-to-activate with tap-to-toggle so
/// two or more profiles can be combined into a new one.
struct ProfileSelectionRow: View {
    let profile: Profile
    let isActive: Bool
    let isSelected: Bool
    let isRefreshing: Bool
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                ProfileRowView(
                    profile: profile,
                    isActive: isActive,
                    isSelecting: true,
                    isRefreshing: isRefreshing
                )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("profile.row.\(profile.id.uuidString)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct ProfileActiveShortcuts: View {
    let onEdit: () -> Void
    let onNodes: () -> Void
    let onModules: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            shortcut("Edit", "square.and.pencil", id: "edit", action: onEdit)
            Divider().frame(height: 22)
            shortcut("Nodes", "point.3.connected.trianglepath.dotted", id: "nodes", action: onNodes)
            Divider().frame(height: 22)
            shortcut("Modules", "shield.lefthalf.filled", id: "modules", action: onModules)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.tint)
        #if os(iOS)
        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
        #endif
    }

    private func shortcut(
        _ title: LocalizedStringResource,
        _ image: String,
        id: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Image(systemName: image)
                    Text(title)
                }
                .fixedSize()
                VStack(spacing: 4) {
                    Image(systemName: image)
                    Text(title).multilineTextAlignment(.center)
                }
                .padding(.vertical, 6)
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel(Text(verbatim: "\(String(localized: "Active Profile")): \(String(localized: title))"))
        .accessibilityIdentifier("profile.quick.\(id)")
        .help(Text(title))
    }
}
