import Foundation
import Testing
@testable import Library

@MainActor
struct RuleComparisonTests {
    private let original = "rules:\n  - MATCH,DIRECT\n"
    private let replacement = "rules:\n  - DOMAIN,example.org,REJECT\n  - MATCH,DIRECT\n"

    private func savedCases(_ defaults: UserDefaults) throws -> RuleTestCaseStore {
        let saved = RuleTestCaseStore(defaults: defaults)
        let cases = [
            RuleTestCase(destination: "example.org", expectedPolicy: "DIRECT"),
            RuleTestCase(destination: "other.org")
        ]
        let results = try RuleTester.evaluate(cases, yaml: original)
        for (test, result) in zip(cases, results) { saved.save(test, result: result) }
        return saved
    }

    private func waitForReplay(_ comparisons: RuleComparisonStore) async throws -> RuleComparison {
        for _ in 0..<500 {
            if comparisons.running.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(comparisons.reports.first)
    }

    @Test func savesAndRemoteRefreshReplayAllCasesButUsageChecksDoNot() async throws {
        RemoteProfileFetcher.registerProtocolClass(ComparisonProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(ComparisonProtocol.self) }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let saved = try savedCases(defaults)
        let comparisons = RuleComparisonStore(defaults: defaults, saved: saved) { cases, before, after, _ in
            try (RuleTester.evaluate(cases, yaml: before), RuleTester.evaluate(cases, yaml: after))
        }
        let store = ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime").path),
                                 comparisons: comparisons)
        let url = try #require(URL(string: "https://comparison-test.invalid/private-token"))
        let profile = try await store.importYAML(original, name: "Remote", remoteURL: url)
        let active = try await store.importYAML(original, name: "Local")
        try store.setActive(active)
        try await store.refreshRemote(profile, usageOnly: true)
        #expect(comparisons.running.isEmpty && comparisons.reports.isEmpty)

        try await store.refreshRemote(profile)
        let unchanged = try await waitForReplay(comparisons)
        #expect(unchanged.subscription && unchanged.total == 2 && unchanged.changed == 0)
        #expect(unchanged.id == profile.id)
        try await store.updateContent(of: profile, yaml: replacement)
        let report = try await waitForReplay(comparisons)
        #expect(!report.subscription && report.changed == 2 && report.failed == 1)
        #expect(report.entries.first?.before?.verdict == .passed)
        #expect(report.entries.first?.after.verdict == .failed)
        #expect(report.entries.last?.after.position == 2)
        #expect(report.entries.last?.before?.policy == report.entries.last?.after.policy)
        #expect(comparisons.reports.count == 1)
        let reloaded = RuleComparisonStore(defaults: defaults, saved: saved)
        reloaded.reconcile(store.profiles)
        #expect(reloaded.reports.first?.date == report.date)
        saved.remove(saved.cases[0])
        #expect(!report.isCurrent(for: saved.cases))

        await store.refreshDueRemoteProfiles(at: .now.addingTimeInterval(100_000))
        let automatic = try await waitForReplay(comparisons)
        #expect(automatic.subscription && automatic.total == 1 && automatic.changed == 1)
        try store.delete(profile)
        #expect(comparisons.reports.isEmpty)
        #expect(RuleComparisonStore(defaults: defaults, saved: saved).reports.isEmpty)
    }

    @Test func lateCompletionCannotReplaceANewerReportOrUndoClear() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = try savedCases(defaults)
        let store = RuleComparisonStore(defaults: defaults, saved: saved) { cases, before, after, _ in
            try (RuleTester.evaluate(cases, yaml: before), RuleTester.evaluate(cases, yaml: after))
        }
        let profile = Profile(name: "Example", fileName: "test.yaml", lastUpdated: .now)
        let stale = store.schedule(profile: profile, subscription: true, before: original, after: original)
        let latest = store.schedule(profile: profile, subscription: false, before: original, after: replacement)
        await latest?.value
        await stale?.value
        #expect(store.reports.count == 1 && store.reports.first?.changed == 2)
        let deleted = store.schedule(profile: profile, subscription: true, before: original, after: original)
        store.clear()
        await deleted?.value
        #expect(store.reports.isEmpty && store.running.isEmpty)
    }

    @Test func comparisonFailureDoesNotRollBackTheSavedProfile() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { try? FileManager.default.removeItem(at: root) }
        let comparisons = RuleComparisonStore(defaults: defaults, saved: try savedCases(defaults)) { _, _, _, _ in
            throw CocoaError(.fileReadCorruptFile)
        }
        let store = ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime").path),
                                 comparisons: comparisons)
        let profile = try await store.importYAML(original, name: "Local")
        try await store.updateContent(of: profile, yaml: replacement)
        for _ in 0..<500 {
            if comparisons.running.isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(comparisons.failures.contains(profile.id))
        let current = try #require(store.active)
        let content = try await store.readCurrentYAML(of: current)
        #expect(content == replacement)
    }

    @Test func confidenceAndRulePayloadChangesAreVisibleWithoutSavingRuleText() throws {
        let cases = [RuleTestCase(destination: "example.org", expectedPolicy: "DIRECT")]
        let before = try RuleTester.evaluate(cases, yaml: "rules:\n  - IP-CIDR,192.0.2.0/24,REJECT\n  - MATCH,DIRECT\n")
        let after = try RuleTester.evaluate(cases, yaml: "rules:\n  - DOMAIN,private.invalid,REJECT\n  - MATCH,DIRECT\n")
        let report = RuleComparison(id: UUID(), date: .now, subscription: false, cases: cases,
                                    previous: before, current: after)
        #expect(report.changed == 1)
        #expect(report.entries.first?.before?.verdict == .inconclusive)
        #expect(report.entries.first?.after.verdict == .passed)
        let matching = try RuleTester.evaluate(cases, yaml: "rules:\n  - DOMAIN-SUFFIX,org,DIRECT\n")
        let changed = try RuleTester.evaluate(cases, yaml: "rules:\n  - DOMAIN-SUFFIX,example.org,DIRECT\n")
        let samePosition = RuleComparison(id: UUID(), date: .now, subscription: false, cases: cases,
                                          previous: matching, current: changed)
        #expect(samePosition.changed == 1)
        #expect(samePosition.entries.first?.ruleChanged == true)
        let data = try JSONEncoder().encode(samePosition)
        #expect(!String(decoding: data, as: UTF8.self).contains("DOMAIN-SUFFIX,"))
    }
}

private final class ComparisonProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "comparison-test.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("rules:\n  - MATCH,DIRECT\n".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
