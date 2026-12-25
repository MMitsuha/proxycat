import CryptoKit
import Foundation
import Libmihomo
import Observation

public struct RuleTestCase: Codable, Equatable, Identifiable, Sendable {
    public enum Network: String, Codable, CaseIterable, Sendable {
        case tcp = "TCP"
        case udp = "UDP"
        case quic = "QUIC"
    }

    public var destination = ""
    public var network = Network.tcp
    public var port = ""
    public var expectedPolicy = ""

    public enum Field: String, CaseIterable, Sendable {
        case destinationIP, sourceIP, sourcePort, process, processPath, uid
        case inboundType, inboundName, inboundIP, inboundPort, inboundUser, dscp, rematchName, sniffHost
    }

    // Optional so cases saved before simulation metadata was introduced still decode.
    private var metadata: [String: String]?
    public subscript(_ field: Field) -> String {
        get { metadata?[field.rawValue] ?? "" }
        set {
            var values = metadata ?? [:]
            values[field.rawValue] = newValue.isEmpty ? nil : newValue
            metadata = values.isEmpty ? nil : values
        }
    }

    public var hasMetadata: Bool { metadata != nil }
    public var id: String {
        let endpoint = "\(network.rawValue)|\(port)|\(destination)"
        guard let metadata else { return endpoint }
        // Identifiers can be exposed by SwiftUI. Keep paths and users out of them.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(metadata)) ?? Data()
        return endpoint + "|" + Data(SHA256.hash(data: data)).base64EncodedString()
    }

    public init(destination: String = "", network: Network = .tcp, port: String = "", expectedPolicy: String = "") {
        self.destination = destination
        self.network = network
        self.port = port
        self.expectedPolicy = expectedPolicy
    }
}

public struct RuleTestResult: Decodable, Sendable {
    public struct Location: Decodable, Sendable {
        public let line: Int
        public let scope: String?
        public let position: Int
        public let module: Bool
        public let text: String
    }

    public struct Step: Decodable, Sendable {
        public let rule: Location
        public let reason: String
    }

    public enum Verdict: Equatable, Sendable {
        case passed, failed, inconclusive, noExpectation
    }

    public struct AddressResult: Sendable {
        public let address: String
        public let policy: String
        public let conclusive: Bool
    }

    public let trace: [Step]?
    public let address: String?
    public fileprivate(set) var answers = [AddressResult]()
    public fileprivate(set) var lookupFailed = false
    public let host: String
    public let port: Int
    public let mode: String
    public let policy: String
    public let group: Bool
    public let match: Location?
    public let issues: [Step]
    public let error: String?
    public private(set) var selection: [String] = []
    public private(set) var uncertainRoute = false

    private enum CodingKeys: CodingKey {
        case host, port, mode, policy, group, match, issues, error, trace, address
    }

    public var isConclusive: Bool {
        error == nil && issues.isEmpty && !uncertainRoute &&
            answers.allSatisfy { $0.conclusive && $0.policy == policy }
    }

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
        if network != .tcp, mode == "rule", !["DIRECT", "REJECT", "REJECT-DROP", "PASS-RULE"].contains(policy) {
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
    private struct Batch: Encodable {
        let cases: [RuleTestCase]
        let profileID: String
        let trace: Bool
        let resolvedIPs: [String]
    }

    // Serialize bulk replays so simultaneous subscription updates cannot
    // each hold a separate copy of the GEO databases in memory.
    private static let comparisons = OfflineComparisons()

    private actor OfflineComparisons {
        func run(_ cases: [RuleTestCase], before: String, after: String, profileID: UUID) throws
            -> (before: [RuleTestResult], after: [RuleTestResult]) {
            try Task.checkCancellation()
            let modules = try moduleSnapshot()
            func compare(_ source: String) throws -> [RuleTestResult] {
                var results = try evaluate(cases, yaml: source, modules: modules, profileID: profileID)
                for i in results.indices where cases[i].network != .tcp {
                    // A dry run cannot confirm UDP support of a selected node.
                    results[i].attachSelection(from: [:], network: cases[i].network)
                }
                return results
            }
            let previous = try compare(before)
            try Task.checkCancellation()
            let current = before.utf8.elementsEqual(after.utf8) ? previous : try compare(after)
            return (previous, current)
        }
    }

    public static func compareInputs(
        _ cases: [RuleTestCase], before: String, after: String, profileID: UUID
    ) async throws -> (before: [RuleTestResult], after: [RuleTestResult]) {
        try await comparisons.run(cases, before: before, after: after, profileID: profileID)
    }

    private static func moduleSnapshot() throws -> Data {
        do {
            let catalog = try Data(contentsOf: FilePath.moduleFilePath)
            guard !catalog.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            return catalog
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Data()
        }
    }

    @MainActor
    public static func run(
        _ cases: [RuleTestCase], profile: Profile, controller: MihomoController?,
        trace: Bool = false, resolveDNS: Bool = false
    ) async throws -> [RuleTestResult] {
        let yaml = try await ProfileStore.readYAML(of: profile)
        try Task.checkCancellation()
        let modules = try await Task.detached(priority: .userInitiated) { try moduleSnapshot() }.value
        var results = try await simulate(cases, yaml: yaml, modules: modules, profileID: profile.id,
                                         trace: trace, resolveDNS: resolveDNS) { name in
            guard let controller else { return try await DNSLookup.system(name) }
            // Use the running core when connected, avoiding synthetic Fake-IP
            // results. Never silently send a failed VPN lookup to another resolver.
            var addresses = [String]()
            for type in [DNSRecordType.a, .aaaa] {
                try Task.checkCancellation()
                guard let response = try? await controller.queryDNS(name: name, type: type),
                      response.status == 0 else { continue }
                for record in response.answers ?? [] where record.type == 1 || record.type == 28 {
                    if DNSLookup.isAddress(record.data) && !addresses.contains(record.data) {
                        addresses.append(record.data)
                    }
                }
            }
            return addresses
        }
        try Task.checkCancellation()
        var proxies: [String: Proxy] = [:]
        if let controller, results.contains(where: \.group) || cases.contains(where: { $0.network != .tcp }) {
            proxies = (try? await controller.proxies()) ?? [:]
        }
        try Task.checkCancellation()
        for i in results.indices {
            results[i].attachSelection(from: proxies, network: cases[i].network)
        }
        return results
    }

    // Only a user-initiated, single-case test may send a DNS query. Re-run
    // every returned address; the first trace is representative, not a vote.
    static func simulate(
        _ cases: [RuleTestCase], yaml: String, modules: Data, profileID: UUID, trace: Bool, resolveDNS: Bool,
        resolve: @Sendable (String) async throws -> [String]
    ) async throws -> [RuleTestResult] {
        var results = try evaluate(cases, yaml: yaml, modules: modules, profileID: profileID, trace: trace)
        try Task.checkCancellation()
        guard resolveDNS, cases.count == 1, results[0].issues.contains(where: { $0.reason == "dns" }) else {
            return results
        }
        let addresses = (try? await resolve(results[0].host)) ?? []
        try Task.checkCancellation()
        guard !addresses.isEmpty else {
            results[0].lookupFailed = true
            return results
        }
        let reports = try evaluate(Array(repeating: cases[0], count: addresses.count), yaml: yaml,
                                   modules: modules, profileID: profileID, trace: trace, resolvedIPs: addresses)
        var result = reports[0]
        result.answers = zip(addresses, reports).map {
            .init(address: $0, policy: $1.policy, conclusive: $1.isConclusive)
        }
        return [result]
    }

    static func evaluate(
        _ cases: [RuleTestCase], yaml: String, modules: Data = Data(), profileID: UUID? = nil,
        trace: Bool = false, resolvedIPs: [String] = []
    ) throws -> [RuleTestResult] {
        let query = Batch(cases: cases, profileID: profileID?.uuidString ?? "", trace: trace, resolvedIPs: resolvedIPs)
        let input = try JSONEncoder().encode(query)
        let output = try LibmihomoBridge.call { LibmihomoRunRuleTests(yaml, modules, input, &$0) }
        guard let output else { throw CocoaError(.fileReadCorruptFile) }
        let results = try JSONDecoder().decode([RuleTestResult].self, from: output)
        guard results.count == cases.count else { throw CocoaError(.fileReadCorruptFile) }
        return results
    }
}

/// Only a normalized destination is persisted. DNS responses are never saved.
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
        var saved = test
        saved.destination = result.host
        saved.port = String(result.port)
        saved.expectedPolicy = test.expectedPolicy.trimmingCharacters(in: .whitespacesAndNewlines)
        for field in RuleTestCase.Field.allCases {
            saved[field] = test[field].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return saved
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
