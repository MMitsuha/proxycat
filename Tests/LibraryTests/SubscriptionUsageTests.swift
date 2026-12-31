import Foundation
import Testing
@testable import Library

@Suite(.serialized) struct SubscriptionUsageTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let url = URL(string: "https://subscription-usage-test.invalid/plan")!
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    @MainActor private func makeStore() -> ProfileStore {
        ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime.json").path))
    }

    @Test func parsesIndividualFieldsAndDatesAcrossHeaderLines() {
        let sample = SubscriptionUsage(header: """
        DownLoad = 75 ; UPLOAD=2 ; ignored=x; total=100, upload=5; total=bad;
        expire=1900000000; reset_at=1850000000000
        """, at: now)
        #expect(sample.downloadBytes == 75)
        #expect(sample.uploadBytes == 5)
        #expect(sample.usedBytes == 80)
        #expect(sample.quotaBytes == 100)
        #expect(sample.expiresAt == Date(timeIntervalSince1970: 1_900_000_000))
        #expect(sample.resetsAt == Date(timeIntervalSince1970: 1_850_000_000))
        #expect(sample.reportedAt == now)
        #expect(!sample.isStale)
    }

    @Test func malformedPartialAndOverflowingCountersNeverBecomeUsageOrDates() {
        let bad = SubscriptionUsage(header: "total=-1;upload=NaN;download=1e4;reset=7;expire=9223372036854775807")
        #expect(bad.reportedAt == nil)
        let partial = SubscriptionUsage(header: "total=0;download=123;upload=-1;expire=0")
        #expect(partial.downloadBytes == 123)
        #expect(partial.usedBytes == nil)
        #expect(partial.quotaBytes == nil)
        #expect(partial.expiresAt == nil)
        #expect(partial.resetsAt == nil)
        #expect(SubscriptionUsage(header: "upload=9223372036854775807;download=1").usedBytes == nil)
        #expect(SubscriptionUsage(header: "upload=9223372036854775808;download=0").uploadBytes == nil)
        #expect(SubscriptionUsage(header: "upload=0;download=0").usedBytes == 0)
        #expect(SubscriptionValues(usedBytes: 10, quotaBytes: 0).fractionUsed == nil)
    }

    @Test func missingReportsKeepTheirOriginalTimestampAndValidZeroClearsLimits() {
        let previous = SubscriptionUsage(header: "upload=2;download=3;total=100;expire=1900000000", at: now)
        let later = now.addingTimeInterval(86_400)
        for header in [nil, "", "total=invalid;expired=y"] {
            let missing = SubscriptionUsage(header: header, at: later).following(previous)
            #expect(missing.isStale)
            #expect(missing.reportedAt == now)
            #expect(missing.checkedAt == later)
            #expect(missing.usedBytes == 5)
        }
        let cleared = SubscriptionUsage(header: "total=0;expire=0", at: later).following(previous)
        #expect(!cleared.isStale)
        #expect(cleared.quotaBytes == nil)
        #expect(cleared.expiresAt == nil)
    }

    @Test func manualValuesAreFallbacksAndSupportLocalizedDecimalGB() {
        var profile = Profile(name: "Plan", fileName: "plan.yaml", remoteURL: url)
        let manual = SubscriptionValues(usedBytes: 25, quotaBytes: 50, expiresAt: now, resetsAt: now)
        profile.subscriptionDefaults = manual
        profile.subscriptionUsage = SubscriptionUsage(header: "upload=0;download=75;expire=1900000000")
        #expect(profile.subscription.usedBytes == 75)
        #expect(profile.subscription.quotaBytes == 50)
        #expect(profile.subscription.remainingBytes == 0)
        #expect(profile.subscription.fractionUsed == 1)
        #expect(profile.subscription.expiresAt != now)
        #expect(profile.subscription.resetsAt == now)
        #expect(profile.subscriptionDefaults == manual)
        profile.subscriptionUsage = SubscriptionUsage(header: nil, at: .distantFuture).following(profile.subscriptionUsage)
        #expect(profile.subscription == manual)
        #expect(SubscriptionValues.bytes(fromGigabytes: "1,25", locale: Locale(identifier: "ru_RU")) == 1_250_000_000)
        #expect(SubscriptionValues.bytes(fromGigabytes: "٢٫٥", locale: Locale(identifier: "ar_EG")) == 2_500_000_000)
        #expect(SubscriptionValues.bytes(fromGigabytes: "0.000000001") == 1)
        for invalid in ["", "-1", "2GB", "2..0", "1e10", "1.0000000001", "9223372037", "NaN"] {
            #expect(SubscriptionValues.bytes(fromGigabytes: invalid) == nil)
        }
    }

    @Test func summaryIncludesOnlyCompleteUnexpiredRemotePlansAndClampsOverageIndividually() {
        func profile(_ used: Int64, _ quota: Int64?, expired: Bool = false) -> Profile {
            var p = Profile(name: "Plan", fileName: "plan.yaml", remoteURL: url)
            p.subscriptionDefaults = .init(usedBytes: used, quotaBytes: quota, expiresAt: expired ? now : nil)
            return p
        }
        var local = profile(2, 100)
        local.remoteURL = nil
        let summary = SubscriptionSummary(profiles: [
            profile(150, 100), profile(25, 50), profile(20, nil), profile(1, 100, expired: true), local,
        ], now: now)
        #expect(summary.count == 2)
        #expect(summary.usedBytes == 175)
        #expect(summary.quotaBytes == 150)
        #expect(summary.remainingBytes == 25)
        let overflow = SubscriptionSummary(profiles: [profile(1, Int64.max), profile(2, 20)])
        #expect(overflow.quotaBytes == nil)
        #expect(overflow.remainingBytes == nil)
    }

    @Test func estimatesNeedTimeAndRestartAfterCounterReset() {
        let first = SubscriptionUsage(header: "upload=0;download=10;total=100", at: now)
        let soon = SubscriptionUsage(header: "upload=0;download=11;total=100", at: now.addingTimeInterval(10)).following(first)
        #expect(soon.estimatedDepletion(remainingBytes: 89) == nil)
        let later = SubscriptionUsage(header: "upload=0;download=20;total=100", at: now.addingTimeInterval(86_400)).following(soon)
        #expect(later.estimatedDepletion(remainingBytes: 80) == now.addingTimeInterval(9 * 86_400))
        let reset = SubscriptionUsage(header: "upload=0;download=0;total=100", at: now.addingTimeInterval(172_800)).following(later)
        #expect(reset.estimatedDepletion(remainingBytes: 100) == nil)
    }

    @Test func remindersOnlyCrossThresholdsOnceAndScheduleFutureDates() {
        #expect(SubscriptionAlerts.crossedThreshold(from: nil, to: 0.8) == 80)
        #expect(SubscriptionAlerts.crossedThreshold(from: 0.79, to: 0.95) == 90)
        #expect(SubscriptionAlerts.crossedThreshold(from: 0.91, to: 0.92) == nil)
        #expect(SubscriptionAlerts.crossedThreshold(from: 0.91, to: 1) == 100)
        #expect(SubscriptionAlerts.crossedThreshold(from: 1, to: 0.1) == nil)
        let expiry = now.addingTimeInterval(8 * 86_400)
        let reminders = SubscriptionAlerts.expiryReminders(for: expiry, now: now)
        #expect(reminders.map(\.days) == [7, 3, 1])
        #expect(reminders.first?.fire == now.addingTimeInterval(86_400))
        #expect(SubscriptionAlerts.expiryReminders(for: expiry, now: expiry.addingTimeInterval(-3 * 86_400)).map(\.days) == [1])
        #expect(SubscriptionAlerts.expiryReminders(for: expiry, now: expiry).isEmpty)
    }

    @Test func backupChecksOnlyUserEntriesAndOmitsUnsetSubscriptionMetadata() throws {
        let profile = Profile(
            id: try #require(UUID(uuidString: "0D2288A9-D0D4-4ADF-AA58-0148A93A96DA")),
            name: "A",
            fileName: "a.yaml",
            remoteURL: URL(string: "https://example.invalid")
        )
        let encoded = try JSONEncoder().encode(profile)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("subscription"))
        #expect(try JSONDecoder().decode(Profile.self, from: encoded) == profile)
        var content = ICloudBackupContent(runtimeSettings: .defaults, hostSettings: .defaults,
                                          profiles: [.init(profile: profile, yaml: "mixed-port: 7890\n")])
        let original = try ICloudBackupSnapshot.checksum(for: content)
        content.profiles[0].profile.subscriptionUsage = SubscriptionUsage(header: "total=100;upload=1;download=2")
        #expect(try ICloudBackupSnapshot.checksum(for: content) == original)
        content.profiles[0].profile.subscriptionDefaults = SubscriptionValues(quotaBytes: 500)
        #expect(try ICloudBackupSnapshot.checksum(for: content) != original)
        let roundTrip = try JSONDecoder().decode(ICloudBackupContent.self, from: JSONEncoder().encode(content))
        #expect(roundTrip == content)
    }

    @MainActor @Test func importsAndRefreshesUsageWithoutReplacingEditsOrReloadingTheTunnel() async throws {
        RemoteProfileFetcher.registerProtocolClass(UsageProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(UsageProtocol.self) }
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let manual = SubscriptionValues(quotaBytes: 500, resetsAt: now)
        let profile = try await store.importRemote(from: url, name: "Plan", automaticallyUpdates: false, subscriptionDefaults: manual)
        #expect(profile.subscription.usedBytes == 50)
        #expect(profile.subscription.quotaBytes == 100)
        #expect(profile.subscription.resetsAt == now)
        #expect(!store.subscriptionAlertsEnabled(for: profile))
        try await store.updateContent(of: profile, validatedYAML: .init(content: "mixed-port: 7891\n"))
        let local = try #require(store.active)
        #expect(local.subscriptionUsage == profile.subscriptionUsage)
        try await confirmation(expectedCount: 0) { reloaded in
            let observer = NotificationCenter.default.addObserver(forName: ProfileStore.activeContentDidChange,
                                                                   object: nil, queue: nil) { notification in
                if notification.object as? ProfileStore === store { reloaded() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            try await store.refreshRemote(local, usageOnly: true)
            let current = try #require(store.active)
            #expect(current.lastUpdated == local.lastUpdated)
            #expect(try await store.readCurrentYAML(of: current) == "mixed-port: 7891\n")
            try store.setSubscription(.init(resetsAt: now), alerts: false, for: current)
            #expect(throws: ProfileError.self) { try store.setSubscription(manual, alerts: false, for: current) }
        }
        try await store.refreshRemote(profile)
        store.reload()
        #expect(store.active?.subscriptionDefaults?.resetsAt == now)
        #expect(store.active?.subscriptionUsage?.usedBytes == 50)
        #expect(store.active?.automaticallyUpdates == false)
        #expect(store.active?.subscriptionUsage?.checkedAt != profile.subscriptionUsage?.checkedAt)
    }

    @MainActor @Test func headerChangesPersistEvenWithUnchangedYAMLAndFailuresKeepLastReport() async throws {
        RemoteProfileFetcher.registerProtocolClass(UsageProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(UsageProtocol.self) }
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        var first = Profile(name: "Plan", fileName: "plan.yaml", remoteURL: url)
        first.subscriptionUsage = .init(header: "total=10;upload=0;download=1", at: now)
        var failed = Profile(name: "Failed", fileName: "failed.yaml", remoteURL: url.appendingPathComponent("failed"))
        failed.subscriptionUsage = first.subscriptionUsage
        try await store.replaceAll(with: [first, failed], contentsByID: [first.id: UsageProtocol.yaml, failed.id: UsageProtocol.yaml],
                                   activeProfileID: first.id)
        try await store.refreshRemote(first)
        store.reload()
        #expect(store.active?.subscription.remainingBytes == 50)
        await #expect(throws: ProfileError.self) { try await store.refreshRemote(failed) }
        #expect(store.failedSubscriptionUpdates.contains(failed.id))
        #expect(store.profiles.last == failed)
    }
}

private final class UsageProtocol: URLProtocol {
    static let yaml = "mixed-port: 7890\n"

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "subscription-usage-test.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let status = url.lastPathComponent == "failed" ? 503 : 200
        let headers = ["sUbScRiPtIoN-uSeRiNfO": "total=100;download=48;upload=2"]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.yaml.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
