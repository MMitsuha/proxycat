import Library
import SwiftUI
import UserNotifications

struct SubscriptionDraft {
    var quota: String
    var used: String
    var expiry: Date?
    var reset: Date?

    init(_ values: SubscriptionValues? = nil) {
        quota = Self.gigabytes(values?.quotaBytes)
        used = Self.gigabytes(values?.usedBytes)
        expiry = values?.expiresAt
        reset = values?.resetsAt
    }

    private static func gigabytes(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        return (Decimal(bytes) / 1_000_000_000).formatted(.number.grouping(.never).precision(.fractionLength(0...9)))
    }

    var values: SubscriptionValues? {
        let quotaBytes = SubscriptionValues.bytes(fromGigabytes: quota)
        let usedBytes = SubscriptionValues.bytes(fromGigabytes: used)
        guard quota.isEmpty || (quotaBytes ?? 0) > 0, used.isEmpty || usedBytes != nil else { return nil }
        return SubscriptionValues(usedBytes: usedBytes, quotaBytes: quotaBytes, expiresAt: expiry, resetsAt: reset)
    }
}

struct SubscriptionFields: View {
    @Binding var draft: SubscriptionDraft
    var profile: Profile?

    private var report: SubscriptionUsage? {
        guard let sample = profile?.subscriptionUsage, !sample.isStale else { return nil }
        return sample
    }

    var body: some View {
        let saved = profile?.subscriptionDefaults
        if report?.quotaBytes == nil || saved?.quotaBytes != nil || !draft.quota.isEmpty {
            amount("Quota (GB)", text: $draft.quota)
        }
        if report?.usedBytes == nil || saved?.usedBytes != nil || !draft.used.isEmpty {
            amount("Used (GB)", text: $draft.used)
        }
        if report?.expiresAt == nil || saved?.expiresAt != nil || draft.expiry != nil {
            date("Set Expiry", title: "Expiry", value: $draft.expiry)
        }
        if report?.resetsAt == nil || saved?.resetsAt != nil || draft.reset != nil {
            date("Set Reset Date", title: "Data Reset", value: $draft.reset)
        }
        if draft.values == nil {
            Text("Enter a positive quota and nonnegative usage in GB, or leave the fields empty.")
                .font(.caption)
                .foregroundStyle(.red)
        }
    }

    private func amount(_ title: LocalizedStringKey, text: Binding<String>) -> some View {
        LabeledContent(title) {
            TextField("Optional", text: text)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .accessibilityLabel(Text(title))
                .proxyCatKeyboard(.decimalPad)
        }
    }

    @ViewBuilder
    private func date(_ toggle: LocalizedStringKey, title: LocalizedStringKey, value: Binding<Date?>) -> some View {
        Toggle(toggle, isOn: Binding(
            get: { value.wrappedValue != nil },
            set: { value.wrappedValue = $0 ? .now.addingTimeInterval(86_400) : nil }
        ))
        if let selection = Binding(value) {
            DatePicker(title, selection: selection)
        }
    }
}

struct SubscriptionEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(ProfileStore.self) private var store
    let profile: Profile
    @State private var draft: SubscriptionDraft
    @State private var alerts: Bool
    @State private var saving = false
    @State private var checking = false
    @State private var saveError: String?

    init(profile: Profile, alertsEnabled: Bool) {
        self.profile = profile
        _draft = State(initialValue: SubscriptionDraft(profile.subscriptionDefaults))
        _alerts = State(initialValue: alertsEnabled)
    }

    private var current: Profile {
        store.profiles.first { $0.id == profile.id && $0.remoteURL == profile.remoteURL } ?? profile
    }

    var body: some View {
        let latest = current
        Form {
            Section {
                Text(verbatim: latest.name).font(.headline)
                SubscriptionStatus(profile: latest)
                if let checkedAt = latest.subscriptionUsage?.checkedAt ?? latest.lastUpdated {
                    LabeledContent("Last Update", value: checkedAt.formatted(date: .abbreviated, time: .shortened))
                }
                if let estimate, estimate > .now {
                    LabeledContent("Estimated Depletion", value: estimate.formatted(.relative(presentation: .numeric)))
                }
                Button {
                    Task { await checkUsage() }
                } label: {
                    Label("Refresh Usage Only", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("subscription.refresh")
            } footer: {
                Text("Usage comes from your provider or your entries. It can differ from traffic recorded on this device. Refreshing usage leaves your YAML unchanged.")
            }

            if let report = latest.subscriptionUsage, let date = report.reportedAt {
                Section {
                    if let upload = report.uploadBytes { LabeledContent("Upload", value: ByteFormatter.fileSize(upload)) }
                    if let download = report.downloadBytes { LabeledContent("Download", value: ByteFormatter.fileSize(download)) }
                    if let quota = report.quotaBytes { LabeledContent("Data Quota", value: ByteFormatter.fileSize(quota)) }
                    if let expiry = report.expiresAt { LabeledContent("Expiry", value: expiry.formatted()) }
                    if let reset = report.resetsAt { LabeledContent("Data Reset", value: reset.formatted()) }
                    LabeledContent("Reported", value: date.formatted(date: .abbreviated, time: .shortened))
                } header: {
                    Text("Provider Report")
                }
            }

            if shouldOfferManualValues(for: latest) {
                Section {
                    SubscriptionFields(draft: $draft, profile: latest)
                } header: {
                    Text("Manual Values")
                } footer: {
                    Text("Used only for missing provider values. Clear a field or turn off a date to remove it.")
                }
            }

            Section {
                Toggle("Subscription Alerts", isOn: $alerts)
                    .accessibilityIdentifier("subscription.alerts")
            } footer: {
                Text("On this device, alert at 80%, 90% and 100% usage, 7, 3 and 1 days before expiry, and if an update fails. Usage is checked on refresh.")
            }
        }
        .disabled(saving || checking)
        .interactiveDismissDisabled(saving || checking)
        .proxyCatForm()
        .navigationTitle("Subscription Details")
        .proxyCatInlineTitle()
        .toolbar {
            FormSaveToolbar(isWorking: saving || checking, canSave: draft.values != nil,
                            onCancel: { dismiss() }, onSave: { Task { await save() } })
        }
        .errorAlert($saveError, title: "Action failed", hapticFeedback: true)
    }

    private func shouldOfferManualValues(for latest: Profile) -> Bool {
        guard let report = latest.subscriptionUsage, !report.isStale else { return true }
        return draft.values != SubscriptionValues() || latest.subscriptionDefaults != nil ||
            report.quotaBytes == nil || report.usedBytes == nil ||
            report.expiresAt == nil || report.resetsAt == nil
    }

    private var estimate: Date? {
        let values = current.subscription
        guard let date = current.subscriptionUsage?.estimatedDepletion(remainingBytes: values.remainingBytes),
              date < (values.expiresAt ?? .distantFuture), date < (values.resetsAt ?? .distantFuture)
        else { return nil }
        return date
    }

    private func checkUsage() async {
        guard !checking, !saving else { return }
        checking = true
        defer { checking = false }
        do {
            try await store.refreshRemote(profile, usageOnly: true)
        } catch is CancellationError {
            return
        } catch {
            saveError = String(localized: "Update failed")
        }
    }

    private func save() async {
        guard !saving, let values = draft.values else { return }
        saving = true
        defer { saving = false }
        do {
            if alerts {
                let center = UNUserNotificationCenter.current()
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    alerts = false
                    saveError = String(localized: "Allow notifications for ProxyCat in system settings, or save with alerts off.")
                    return
                }
            }
            try store.setSubscription(values, alerts: alerts, for: profile)
            HapticFeedback.success.play()
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
