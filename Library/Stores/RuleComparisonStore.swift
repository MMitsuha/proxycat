import CryptoKit
import Foundation
import Observation

private func digest(_ text: String) -> Data {
    Data(SHA256.hash(data: Data(text.utf8)))
}

/// A projection of a test run. Rule payloads, source metadata and parser
/// errors may contain paths or credentials and must not enter the archive.
public struct RuleComparison: Codable, Identifiable, Sendable {
    public enum Verdict: String, Codable, Sendable {
        case passed, failed, inconclusive, noExpectation
    }

    public struct Outcome: Codable, Equatable, Sendable {
        public let policy: String
        public let verdict: Verdict
        public let position: Int?
        public let module: Bool
        public let ruleType: String
        private let policyDigest: Data
        fileprivate let ruleDigest: Data?

        init(_ result: RuleTestResult, expected: String) {
            policyDigest = digest(result.policy)
            policy = result.policy.count <= 100 && !result.policy.contains(where: { "/\\?@=#&\n\r".contains($0) })
                ? result.policy : "•••"
            position = result.match?.position
            module = result.match?.module ?? false
            ruleDigest = result.match.map { digest(($0.scope ?? "") + "\u{0}" + $0.text) }
            let type = result.match?.text.prefix(while: { $0 != "," }) ?? ""
            ruleType = type.count <= 32 && type.allSatisfy { $0.isUppercase || $0.isNumber || $0 == "-" }
                ? String(type) : ""
            switch result.verdict(expectedPolicy: expected) {
            case .passed: verdict = .passed
            case .failed: verdict = .failed
            case .inconclusive: verdict = .inconclusive
            case .noExpectation: verdict = .noExpectation
            }
        }
    }

    public struct Entry: Codable, Identifiable, Sendable {
        public let id: Data
        public let host: String
        public let network: RuleTestCase.Network
        public let port: Int
        public let before: Outcome?
        public let after: Outcome
        public var ruleChanged: Bool {
            guard let before else { return false }
            return before.ruleDigest != after.ruleDigest || before.module != after.module || before.position != after.position
        }
        public var changed: Bool { before.map { $0 != after } ?? false }
    }

    public let id: UUID
    public let date: Date
    public let subscription: Bool
    public let total: Int
    public let changed: Int
    public let failed: Int
    public let inconclusive: Int
    public let entries: [Entry]
    private let fingerprint: Data

    private static func fingerprint(_ cases: [RuleTestCase]) -> Data {
        digest(cases.map { digest($0.id).base64EncodedString() + digest($0.expectedPolicy).base64EncodedString() }.joined())
    }

    public func isCurrent(for cases: [RuleTestCase]) -> Bool {
        fingerprint == Self.fingerprint(cases)
    }

    init(id: UUID, date: Date, subscription: Bool, cases: [RuleTestCase], previous: [RuleTestResult]?,
         current: [RuleTestResult]) {
        self.id = id
        self.date = date
        self.subscription = subscription
        fingerprint = Self.fingerprint(cases)
        total = cases.count
        let rows = cases.indices.map { i in
            let test = cases[i]
            return Entry(id: digest(test.id), host: String(current[i].host.prefix(255)), network: test.network,
                         port: current[i].port, before: previous.map { Outcome($0[i], expected: test.expectedPolicy) },
                         after: Outcome(current[i], expected: test.expectedPolicy))
        }
        changed = rows.filter(\.changed).count
        failed = rows.filter { $0.after.verdict == .failed }.count
        inconclusive = rows.filter { $0.after.verdict == .inconclusive }.count
        entries = Array((rows.filter(\.changed) + rows.filter { !$0.changed }).prefix(50))
    }
}

@MainActor @Observable
public final class RuleComparisonStore {
    public static let shared = RuleComparisonStore(defaults: .standard, saved: .shared)
    public private(set) var reports: [RuleComparison]
    public private(set) var running: Set<UUID> = []
    public private(set) var failures: Set<UUID> = []

    typealias Compare = @Sendable ([RuleTestCase], String, String, UUID) async throws ->
        (before: [RuleTestResult], after: [RuleTestResult])
    private static let key = "io.proxycat.ruleTest.comparisons.v1"
    private let defaults: UserDefaults
    private let saved: RuleTestCaseStore
    private let compare: Compare
    private var requests: [UUID: (token: UUID, date: Date, task: Task<Void, Never>)] = [:]
    var hasCases: Bool { !saved.cases.isEmpty }

    init(defaults: UserDefaults, saved: RuleTestCaseStore, compare: @escaping Compare = {
        try await RuleTester.compareInputs($0, before: $1, after: $2, profileID: $3)
    }) {
        self.defaults = defaults
        self.saved = saved
        self.compare = compare
        reports = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([RuleComparison].self, from: $0)
        } ?? []
    }

    @discardableResult
    func schedule(profile: Profile, subscription: Bool, before: String?, after: String) -> Task<Void, Never>? {
        let id = profile.id
        remove(id)
        let cases = saved.cases
        guard !cases.isEmpty, let date = profile.lastUpdated else { return nil }
        let token = UUID()
        running.insert(id)
        // Take both snapshots at commit time. Never read the active profile
        // here, as another profile may be selected before the task starts.
        let task = Task(priority: .utility) { [weak self, compare] in
            guard !Task.isCancelled else { return }
            let pair = try? await compare(cases, before ?? after, after, id)
            guard let self, !Task.isCancelled, requests[id]?.token == token else { return }
            guard let pair, pair.before.count == cases.count, pair.after.count == cases.count else {
                requests[id] = nil
                running.remove(id)
                failures.insert(id)
                return
            }
            let report = await Task.detached(priority: .utility) {
                RuleComparison(id: id, date: date, subscription: subscription, cases: cases,
                               previous: before == nil ? nil : pair.before, current: pair.after)
            }.value
            guard !Task.isCancelled, requests[id]?.token == token else { return }
            requests[id] = nil
            running.remove(id)
            reports = Array((reports + [report]).sorted { $0.date > $1.date }.prefix(16))
            persist()
        }
        requests[id] = (token, date, task)
        return task
    }

    func reconcile(_ profiles: [Profile]) {
        for report in reports where !profiles.contains(where: { $0.id == report.id && $0.lastUpdated == report.date }) {
            remove(report.id)
        }
        for (id, request) in requests where !profiles.contains(where: { $0.id == id && $0.lastUpdated == request.date }) {
            remove(id)
        }
        failures.formIntersection(profiles.map(\.id))
    }

    func remove(_ id: UUID) {
        requests.removeValue(forKey: id)?.task.cancel()
        running.remove(id)
        failures.remove(id)
        if reports.contains(where: { $0.id == id }) {
            reports.removeAll { $0.id == id }
            persist()
        }
    }

    public func clear() {
        for request in requests.values { request.task.cancel() }
        requests.removeAll()
        running.removeAll()
        failures.removeAll()
        reports.removeAll()
        defaults.removeObject(forKey: Self.key)
    }

    private func persist() {
        defaults.set(try? JSONEncoder().encode(reports), forKey: Self.key)
    }
}
