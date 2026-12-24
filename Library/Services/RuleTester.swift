import Foundation
import Libmihomo
import Observation

public struct RuleTestCase: Codable, Equatable, Identifiable, Sendable {
    public enum Network: String, Codable, CaseIterable, Sendable {
        case tcp = "TCP"
        case udp = "UDP"
    }

    public var destination = ""
    public var network = Network.tcp
    public var port = ""
    public var expectedPolicy = ""
    public var id: String { "\(network.rawValue)|\(port)|\(destination)" }

    public init(destination: String = "", network: Network = .tcp, port: String = "", expectedPolicy: String = "") {
        self.destination = destination
        self.network = network
        self.port = port
        self.expectedPolicy = expectedPolicy
    }
}

public struct RuleTestResult: Decodable, Sendable {
    public struct Location: Decodable, Sendable {
        public let position: Int
        public let module: Bool
        public let text: String
    }

    public struct Issue: Decodable, Sendable {
        public let rule: Location
        public let reason: String
    }

    public enum Verdict: Equatable, Sendable {
        case passed, failed, inconclusive, noExpectation
    }

    public let host: String
    public let port: Int
    public let mode: String
    public let policy: String
    public let group: Bool
    public let match: Location?
    public let issues: [Issue]
    public let error: String?
    public private(set) var selection: [String] = []
    public private(set) var uncertainRoute = false

    private enum CodingKeys: CodingKey {
        case host, port, mode, policy, group, match, issues, error
    }

    public var isConclusive: Bool { error == nil && issues.isEmpty && !uncertainRoute }

    public func verdict(expectedPolicy: String) -> Verdict {
        guard isConclusive else { return .inconclusive }
        let expected = expectedPolicy.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !expected.isEmpty else { return .noExpectation }
        return expected == policy ? .passed : .failed
    }

    // The selected child can change independently of the profile. Only display
    // the names reported by the running VPN and compare the rule's own target.
    mutating func attachSelection(from proxies: [String: Proxy], network: RuleTestCase.Network) {
        guard error == nil else { return }
        if network == .udp, mode == "rule", !["DIRECT", "REJECT", "REJECT-DROP", "PASS-RULE"].contains(policy) {
            // mihomo can skip a matching rule if the adapter cannot carry UDP.
            uncertainRoute = proxies[policy]?.udp != true
        }
        guard group else { return }
        var seen: Set<String> = [policy]
        var current = policy
        while let proxy = proxies[current], proxy.isSelectable, let next = proxy.now, !next.isEmpty {
            guard seen.insert(next).inserted else {
                uncertainRoute = true
                break
            }
            selection.append(next)
            if next == "PASS" || proxies[next]?.type == "Rematch" {
                uncertainRoute = true
                break
            }
            current = next
        }
    }
}

public enum RuleTester {
    /// Use the same local files as the extension. The only optional IPC is a
    /// read of current group selections. A disconnected VPN can still test rules.
    @MainActor
    public static func run(_ cases: [RuleTestCase], profile: Profile, controller: MihomoController?) async throws -> [RuleTestResult] {
        let yaml = try await ProfileStore.readYAML(of: profile)
        try Task.checkCancellation()
        var results = try await Task.detached(priority: .userInitiated) {
            let modules: Data
            do {
                let catalog = try Data(contentsOf: FilePath.moduleFilePath)
                guard !catalog.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
                modules = catalog
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                modules = Data()
            }
            return try evaluate(cases, yaml: yaml, modules: modules)
        }.value
        try Task.checkCancellation()
        var proxies: [String: Proxy] = [:]
        if let controller, results.contains(where: \.group) || cases.contains(where: { $0.network == .udp }) {
            proxies = (try? await controller.proxies()) ?? [:]
        }
        try Task.checkCancellation()
        for i in results.indices {
            results[i].attachSelection(from: proxies, network: cases[i].network)
        }
        return results
    }

    static func evaluate(_ cases: [RuleTestCase], yaml: String, modules: Data = Data()) throws -> [RuleTestResult] {
        let input = try JSONEncoder().encode(cases)
        let output = try LibmihomoBridge.call { LibmihomoRunRuleTests(yaml, modules, input, &$0) }
        guard let output else { throw CocoaError(.fileReadCorruptFile) }
        let results = try JSONDecoder().decode([RuleTestResult].self, from: output)
        guard results.count == cases.count else { throw CocoaError(.fileReadCorruptFile) }
        return results
    }
}

/// Reusable across profile changes. Only a normalized destination is persisted,
/// so paths, queries and fragments from a pasted URL never enter preferences.
@MainActor @Observable
public final class RuleTestCaseStore {
    public static let shared = RuleTestCaseStore(defaults: .standard)
    public private(set) var cases: [RuleTestCase]
    private let defaults: UserDefaults
    private static let key = "io.proxycat.ruleTest.cases"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        cases = defaults.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([RuleTestCase].self, from: $0)
        } ?? []
    }

    private func normalized(_ test: RuleTestCase, result: RuleTestResult) -> RuleTestCase {
        RuleTestCase(
            destination: result.host, network: test.network, port: String(result.port),
            expectedPolicy: test.expectedPolicy.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public func contains(_ test: RuleTestCase, result: RuleTestResult) -> Bool {
        cases.contains(normalized(test, result: result))
    }

    public func save(_ test: RuleTestCase, result: RuleTestResult) {
        guard result.error == nil else { return }
        let normalized = normalized(test, result: result)
        if let index = cases.firstIndex(where: { $0.id == normalized.id }) {
            cases[index] = normalized
        } else {
            cases.append(normalized)
        }
        persist()
    }

    public func remove(_ test: RuleTestCase) {
        cases.removeAll { $0.id == test.id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(cases) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
