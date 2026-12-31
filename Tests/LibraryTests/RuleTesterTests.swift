import Foundation
import Testing
@testable import Library

struct RuleTesterTests {
    private let yaml = """
    proxy-groups:
      - { name: Outer, type: select, proxies: [Inner] }
      - { name: Inner, type: select, proxies: [DIRECT] }
    rules:
      - DOMAIN-SUFFIX,example.org,Outer
      - IP-CIDR,192.0.2.0/24,REJECT
      - MATCH,DIRECT
    """

    @Test func batchKeepsInputOrderAndRequiresAConclusivePolicy() throws {
        let results = try RuleTester.evaluate([
            .init(destination: "https://www.example.org:8443/path"),
            .init(destination: "192.0.2.1", network: .udp, port: "53"),
            .init(destination: "other.example"),
            .init(destination: "bad host")
        ], yaml: yaml)
        #expect(results.count == 4)
        #expect(results[0].match?.position == 1)
        #expect(results[0].port == 8443)
        #expect(results[0].verdict(expectedPolicy: " Outer ") == .passed)
        #expect(results[0].verdict(expectedPolicy: "outer") == .failed)
        #expect(results[1].policy == "REJECT")
        #expect(results[1].verdict(expectedPolicy: "") == .noExpectation)
        #expect(results[2].policy == "DIRECT")
        #expect(results[2].issues.first?.rule.position == 2)
        #expect(results[2].verdict(expectedPolicy: "DIRECT") == .inconclusive)
        #expect(results[2].verdict(expectedPolicy: "REJECT") == .inconclusive)
        #expect(results[3].error == "destination")
        #expect(results[3].verdict(expectedPolicy: "DIRECT") == .inconclusive)
    }

    @Test func groupSelectionsAreInformationalAndDoNotLoop() throws {
        let data = Data("""
        {
          "Outer": {"type":"Selector","name":"Outer","now":"Inner","all":["Inner"],"history":[],"udp":true},
          "Inner": {"type":"Fallback","name":"Inner","now":"DIRECT","all":["DIRECT"],"history":[]}
        }
        """.utf8)
        var proxies = try JSONDecoder().decode([String: Proxy].self, from: data)
        let matches = try RuleTester.evaluate([.init(destination: "example.org")], yaml: yaml)
        var result = try #require(matches.first)
        result.attachSelection(from: proxies, network: .tcp)
        #expect(result.selection == ["Inner", "DIRECT"])
        #expect(result.verdict(expectedPolicy: "Outer") == .passed)
        #expect(result.verdict(expectedPolicy: "DIRECT") == .failed)

        var cycle = try #require(matches.first)
        proxies["Inner"] = proxies["Outer"]
        cycle.attachSelection(from: proxies, network: .tcp)
        #expect(cycle.selection == ["Inner"])
        #expect(cycle.verdict(expectedPolicy: "Outer") == .inconclusive)

        var missing = try #require(matches.first)
        missing.attachSelection(from: [:], network: .udp)
        #expect(missing.selection.isEmpty)
        #expect(missing.verdict(expectedPolicy: "Outer") == .inconclusive)
    }

    @MainActor
    @Test func savedCasesStripURLDetailsAndUpdateByEndpoint() throws {
        let suite = "RuleTesterTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RuleTestCaseStore(defaults: defaults)
        var test = RuleTestCase(destination: "https://example.org/private?key=secret#fragment", expectedPolicy: "Outer")
        let results = try RuleTester.evaluate([test], yaml: yaml)
        let result = try #require(results.first)
        store.save(test, result: result)
        test.expectedPolicy = " DIRECT "
        store.save(test, result: result)
        let reopened = RuleTestCaseStore(defaults: defaults)
        let expected = RuleTestCase(destination: "example.org", port: "443", expectedPolicy: "DIRECT")
        #expect(reopened.cases == [expected])
        reopened.remove(expected)
        #expect(RuleTestCaseStore(defaults: defaults).cases.isEmpty)
    }
}

extension RuleTesterTests {
    @Test func simulationFieldsAndMinimalCases() throws {
        let json = #"{"destination":"example.org","network":"TCP","port":"443","expectedPolicy":"DIRECT"}"#
        var input = try JSONDecoder().decode(RuleTestCase.self, from: Data(json.utf8))
        let previous = input.id
        input[.sourceIP] = "192.0.2.19"
        input[.processPath] = "/tmp/Browser"
        input[.inboundType] = "TUN"
        #expect(input.id != previous && !input.id.contains("Browser"))
        let output = try RuleTester.evaluate([input], yaml: """
        rules:
          - IN-TYPE,SOCKS5,DIRECT
          - AND,((PROCESS-NAME,Browser),(SRC-IP-CIDR,192.0.2.0/24)),REJECT
          - MATCH,DIRECT
        """, trace: true)
        let result = try #require(output.first)
        #expect(result.match?.line == 3)
        #expect(result.policy == "REJECT")
        #expect(result.trace?.map(\.reason) == ["contextMismatch", "match"])
        #expect(try JSONDecoder().decode(RuleTestCase.self, from: JSONEncoder().encode(input)) == input)
    }

    @Test func resolvedAddressesAreRetestedIndividually() async throws {
        let cases = [RuleTestCase(destination: "https://other.example/path?key=test")]
        let evaluated = try await RuleTester.simulate(cases, yaml: yaml, modules: Data(), profileID: UUID(),
                                                       trace: true, resolveDNS: true) { name in
            #expect(name == "other.example")
            return ["192.0.2.8", "2001:db8::1"]
        }
        let result = try #require(evaluated.first)
        #expect(result.answers.map(\.policy) == ["REJECT", "DIRECT"])
        #expect(result.address == "192.0.2.8")
        #expect(!result.isConclusive)
        #expect(result.trace?.count == 2)
        let failed = try await RuleTester.simulate(cases, yaml: yaml, modules: Data(), profileID: UUID(),
                                                  trace: true, resolveDNS: true) { _ in throw URLError(.cannotFindHost) }
        #expect(failed.first?.lookupFailed == true && failed.first?.isConclusive == false)
    }

    @Test func explicitDNSIsNeverUsedByOfflineOrNoResolveTests() async throws {
        for (source, enabled) in [(yaml, false), ("rules: ['IP-CIDR,192.0.2.0/24,REJECT,no-resolve','MATCH,DIRECT']", true)] {
            _ = try await RuleTester.simulate([.init(destination: "other.example")], yaml: source, modules: Data(),
                                              profileID: UUID(), trace: true, resolveDNS: enabled) { _ in
                Issue.record("Unexpected DNS request")
                return []
            }
        }
    }

    @Test func comparisonUsesActualBeforeAndAfterRules() async throws {
        let id = UUID()
        let results = try await RuleTester.compareInputs([.init(destination: "other.example")],
                                                          before: "rules: ['MATCH,REJECT']",
                                                          after: "rules: ['MATCH,DIRECT']", profileID: id)
        #expect(results.before.first?.policy == "REJECT")
        #expect(results.after.first?.policy == "DIRECT")
    }
}
