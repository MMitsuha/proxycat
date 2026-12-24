import Library
import SwiftUI

struct SubscriptionOverview: View {
    @Environment(ProfileStore.self) private var store
    @State private var editing: Profile?

    var body: some View {
        let profiles = store.profiles.filter { $0.remoteURL != nil }
        let total = SubscriptionSummary(profiles: profiles)
        List {
            if total.count > 0 {
                Section {
                    if let remaining = total.remainingBytes {
                        LabeledContent("Remaining Data", value: ByteFormatter.fileSize(remaining)).font(.headline)
                    }
                    if let used = total.usedBytes { LabeledContent("Data Used", value: ByteFormatter.fileSize(used)) }
                    if let quota = total.quotaBytes { LabeledContent("Data Quota", value: ByteFormatter.fileSize(quota)) }
                } header: {
                    HStack {
                        Text("Subscription Usage")
                        Spacer()
                        Text(verbatim: "\(total.count) / \(profiles.count)").monospacedDigit()
                    }
                } footer: {
                    Text("Totals include unexpired subscriptions with known usage and quota. Each subscription has its own allowance.")
                }
            }
            Section {
                ForEach(profiles) { profile in
                    Button {
                        editing = profile
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(verbatim: profile.name).font(.headline)
                                Spacer()
                                Image(systemName: "slider.horizontal.3").foregroundStyle(.tint)
                            }
                            SubscriptionStatus(profile: profile)
                            if let date = profile.subscriptionUsage?.checkedAt ?? profile.lastUpdated {
                                Text("Updated \(date.formatted(.relative(presentation: .named)))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("subscription.edit.\(profile.id.uuidString)")
                }
            } header: {
                Text("Subscriptions")
            } footer: {
                Text("Select a subscription to review provider data, fill in missing values or set alerts.")
            }
        }
        .listStyle(.proxyCatGrouped)
        .navigationTitle("Subscriptions")
        .sheet(item: $editing) { profile in
            NavigationStack {
                SubscriptionEditor(profile: profile, alertsEnabled: store.subscriptionAlertsEnabled(for: profile))
            }
            #if os(macOS)
            .frame(minWidth: 500, idealWidth: 600, minHeight: 440, idealHeight: 600)
            #endif
        }
    }
}

/// Also used in profile rows. Only show reset information when supplied.
struct SubscriptionStatus: View {
    @Environment(ProfileStore.self) private var store
    let profile: Profile
    var compact = false

    var body: some View {
        let values = profile.subscription
        VStack(alignment: .leading, spacing: 4) {
            if let used = values.usedBytes, let quota = values.quotaBytes, let fraction = values.fractionUsed {
                HStack {
                    Text("\(ByteFormatter.fileSize(used)) of \(ByteFormatter.fileSize(quota)) used")
                    Spacer(minLength: 4)
                    Text(fraction, format: .percent.precision(.fractionLength(0...1)))
                        .foregroundStyle(tint(fraction))
                }
                ProgressView(value: fraction)
                    .tint(tint(fraction))
                    .accessibilityHidden(true)
                if let remaining = values.remainingBytes {
                    Text("\(ByteFormatter.fileSize(remaining)) remaining")
                }
            } else if let quota = values.quotaBytes {
                Text("\(ByteFormatter.fileSize(quota)) quota")
            } else if let used = values.usedBytes {
                Text("\(ByteFormatter.fileSize(used)) used")
            } else if !compact {
                Text("Usage unavailable")
            }
            if let date = values.expiresAt {
                if date <= .now {
                    Label("Expired", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                } else {
                    Label("Expires \(date.formatted(.relative(presentation: .numeric)))", systemImage: "calendar")
                        .foregroundStyle(date.timeIntervalSinceNow <= 7 * 86_400 ? Color.orange : .secondary)
                }
            }
            if let date = values.resetsAt {
                Label("Data reset \(date.formatted(.relative(presentation: .numeric)))", systemImage: "arrow.clockwise")
            }
            if store.failedSubscriptionUpdates.contains(profile.id) {
                Label("Update failed", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if profile.subscriptionUsage?.isStale == true {
                Label("Showing the last available report", systemImage: "clock.badge.exclamationmark")
            }
        }
        .font(compact ? .caption : .subheadline)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }

    private func tint(_ fraction: Double) -> Color {
        if fraction >= 1 { return .red }
        if fraction >= 0.8 { return .orange }
        return .accentColor
    }
}
