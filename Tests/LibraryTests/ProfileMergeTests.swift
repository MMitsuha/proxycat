import Foundation
import Testing
@testable import Library

@Suite struct ProfileMergeTests {
    private let proxyA = """
    mixed-port: 7890
    proxies:
      - name: Alpha
        type: ss
        server: a.example
        port: 8388
        cipher: aes-256-gcm
        password: "alpha-pass"
    proxy-groups:
      - name: Select
        type: select
        proxies: [Alpha, DIRECT]
    rules:
      - MATCH,Select
    """

    private let proxyB = """
    proxies:
      - name: Beta
        type: ss
        server: b.example
        port: 8389
        cipher: aes-256-gcm
        password: "beta-pass"
      - name: Alpha
        type: ss
        server: duplicate.example
        port: 8390
        cipher: aes-256-gcm
        password: "dup"
    proxy-groups:
      - name: Select
        type: select
        proxies: [Beta, Alpha]
    mitm:
      enable: true
      domain:
        - b.example
    """

    @Test func mergesNodesGroupsAndMITM() throws {
        let merged = try ProfileMerge.merge(sources: [proxyA, proxyB])

        // The base document supplies settings the merge does not combine.
        #expect(merged.contains("mixed-port: 7890"))
        // Both nodes survive; the duplicate keeps the first occurrence.
        #expect(merged.contains("name: Alpha"))
        #expect(merged.contains("name: Beta"))
        #expect(!merged.contains("duplicate.example"))
        // The repeated group keeps the first definition and gains the
        // later member; the flow style of the original list survives.
        #expect(merged.contains("proxies: [Alpha, DIRECT, Beta]"))
        // MITM interception moves over even though the base had none.
        #expect(merged.contains("mitm:"))
        #expect(merged.contains("enable: true"))
        #expect(merged.contains("b.example"))
    }

    @Test func mergedOutputPassesMihomoValidation() async throws {
        let merged = try ProfileMerge.merge(sources: [proxyA, proxyB])
        try await LibmihomoBridge.validateAsync(yaml: Data(merged.utf8))
    }

    @Test func rejectsWideningRewriteScopeAcrossTheGoBridge() {
        let a = "mitm: {enable: true, ports: [443], domain: [a.example], rules: [{url: '.*', action: reject}]}"
        let b = "mitm: {enable: true, ports: [443], domain: [b.example]}"
        #expect(throws: ProfileMergeError.ruleScope) { try ProfileMerge.merge(sources: [a, b]) }
    }

    @Test func specificRulesPrecedeFallbackAcrossTheGoBridge() throws {
        let merged = try ProfileMerge.merge(sources: ["rules: ['MATCH,DIRECT']", "rules: ['DOMAIN,example.org,REJECT']"])
        let specific = try #require(merged.range(of: "DOMAIN,example.org,REJECT"))
        let fallback = try #require(merged.range(of: "MATCH,DIRECT"))
        #expect(specific.lowerBound < fallback.lowerBound)
    }

    @Test func requiresTwoProfiles() async {
        await #expect(throws: ProfileMergeError.self) {
            _ = try ProfileMerge.merge(sources: [proxyA])
        }
    }

    @Test func rejectsAnchoredContent() async {
        let anchored = """
        proxies:
          - &node
            name: Anchored
            type: ss
            server: a.example
            port: 8388
            cipher: aes-256-gcm
            password: "x"
        """
        await #expect(throws: NSError.self) {
            _ = try ProfileMerge.merge(sources: [proxyA, anchored])
        }
    }
}
