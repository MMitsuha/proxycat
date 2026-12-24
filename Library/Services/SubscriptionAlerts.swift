import Foundation
import UserNotifications

/// Permission and opt-in are local to this device. A backup cannot turn
/// notifications on, and a new profile never inherits another plan's alerts.
@MainActor
final class SubscriptionAlerts {
    private static let preference = "io.proxycat.subscription.alerts"
    nonisolated private static let leadDays = [7, 3, 1]
    private let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "SubscriptionAlerts")
    private var enabled = Set((UserDefaults.standard.stringArray(forKey: preference) ?? []).compactMap(UUID.init(uuidString:))) {
        didSet {
            UserDefaults.standard.set(enabled.map(\.uuidString), forKey: Self.preference)
        }
    }

    func isEnabled(for id: UUID) -> Bool { enabled.contains(id) }

    func reconcile(_ profiles: [Profile]) {
        guard !enabled.isEmpty else { return }
        let remote = profiles.filter { $0.remoteURL != nil && enabled.contains($0.id) }
        for id in enabled.subtracting(remote.map(\.id)) { remove(id) }
        for profile in remote {
            scheduleExpiry(for: profile, includeCurrentWindow: false)
        }
    }

    func remove(_ id: UUID) {
        guard enabled.contains(id) else { return }
        enabled.remove(id)
        cancelExpiry(id)
    }

    func update(from previous: Profile, to profile: Profile, enabled choice: Bool? = nil) {
        let wasEnabled = isEnabled(for: profile.id)
        guard choice ?? wasEnabled else {
            remove(profile.id)
            return
        }
        if !wasEnabled { enabled.insert(profile.id) }
        let before = wasEnabled ? previous.subscription : SubscriptionValues()
        let current = profile.subscription
        if before.expiresAt != current.expiresAt {
            scheduleExpiry(for: profile, includeCurrentWindow: true)
        }
        if let level = Self.crossedThreshold(from: before.fractionUsed, to: current.fractionUsed) {
            let percent = (Double(level) / 100).formatted(.percent)
            post(profile.id, key: "usage", body: String(localized: "A subscription has used at least \(percent) of its quota."))
        }
    }

    func updateFailed(for id: UUID) {
        guard isEnabled(for: id) else { return }
        post(id, key: "failed", body: String(localized: "A subscription update failed. Open Profiles to try again."))
    }

    /// When several thresholds are crossed at once, send only the highest.
    nonisolated static func crossedThreshold(from old: Double?, to new: Double?) -> Int? {
        guard let new else { return nil }
        return [100, 90, 80].first { level in
            let threshold = Double(level) / 100
            return (old ?? 0) < threshold && new >= threshold
        }
    }

    nonisolated static func expiryReminders(for expiry: Date, now: Date) -> [(days: Int, fire: Date)] {
        leadDays.compactMap { days in
            let fire = expiry.addingTimeInterval(-Double(days) * 86_400)
            return fire > now ? (days, fire) : nil
        }
    }

    private func cancelExpiry(_ id: UUID) {
        let keys = Self.leadDays.map { identifier(id, "expiry.\($0)") }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: keys)
    }

    private func scheduleExpiry(for profile: Profile, includeCurrentWindow: Bool) {
        cancelExpiry(profile.id)
        guard let expiry = profile.subscription.expiresAt else { return }
        let now = Date.now
        let date = expiry.formatted(date: .abbreviated, time: .shortened)
        let message = String(localized: "A subscription expires on \(date).")
        let reminders = Self.expiryReminders(for: expiry, now: now)
        for (days, fire) in reminders {
            post(profile.id, key: "expiry.\(days)", body: message, at: fire)
        }
        if includeCurrentWindow && reminders.count < Self.leadDays.count {
            let body = expiry > now ? message : String(localized: "A subscription expired on \(date).")
            post(profile.id, key: "expiry", body: body)
        }
    }

    private func identifier(_ id: UUID, _ key: String) -> String {
        "io.proxycat.subscription.\(id.uuidString).\(key)"
    }

    private func post(_ id: UUID, key: String, body: String, at date: Date? = nil) {
        // Even a profile name can be derived from a secret URL path. Keep
        // names, URLs and raw network errors off the lock screen.
        let content = UNMutableNotificationContent()
        content.title = String(localized: "Subscription Alerts")
        content.body = body
        content.sound = .default
        let trigger = date.map {
            UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0.timeIntervalSinceNow), repeats: false)
        }
        let request = UNNotificationRequest(identifier: identifier(id, key), content: content, trigger: trigger)
        UNUserNotificationCenter.current().add(request) { [logger] error in
            if error != nil { logger.warning("Could not schedule a subscription alert") }
        }
    }
}
