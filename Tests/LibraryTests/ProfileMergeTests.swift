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
    """

    @Test func mergesNodesAndGroups() throws {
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
    }

    @Test func mergedOutputPassesCoreValidation() async throws {
        let merged = try ProfileMerge.merge(sources: [proxyA, proxyB])
        try await CoreBridge.validateAsync(yaml: Data(merged.utf8))
    }

    @Test func specificRulesPrecedeFallback() throws {
        let merged = try ProfileMerge.merge(sources: ["rules: ['MATCH,DIRECT']", "rules: ['DOMAIN,example.org,REJECT']"])
        let specific = try #require(merged.range(of: "DOMAIN,example.org,REJECT"))
        let fallback = try #require(merged.range(of: "MATCH,DIRECT"))
        #expect(specific.lowerBound < fallback.lowerBound)
    }

    @Test func requiresTwoProfiles() {
        #expect(throws: ProfileMergeError.self) {
            _ = try ProfileMerge.merge(sources: [proxyA])
        }
    }

    @Test func rejectsAnchoredContent() {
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
        #expect(throws: NSError.self) {
            _ = try ProfileMerge.merge(sources: [proxyA, anchored])
        }
    }

    @Test func editsOnlyNodeAndReferences() throws {
        let source = """
        # user settings
        proxies:
          - {name: "A", type: socks5, server: 192.0.2.1, port: 1080, username: demo, password: "000123", custom: true}
        proxy-groups:
          - {name: "选组", type: select, proxies: [A, DIRECT]}
        rules:
          - DOMAIN,api.example.test,选组
          - DOMAIN,A,A # keep
          - MATCH,DIRECT
        """
        let edited = try ProxyNodeYAML.applying(
            ["name": "B", "port": "1081", "custom": nil], to: source, originalName: "A", template: nil, group: nil
        )
        let catalog = try ProxyNodeYAML.catalog(in: edited)
        #expect(catalog.nodes.first?["password"] == "000123")
        #expect(catalog.nodes.first?["port"] == "1081")
        #expect(catalog.nodes.first?["custom"] == nil)
        #expect(edited.hasPrefix("# user settings"))
        #expect(edited.contains("proxies: [B, DIRECT]"))
        #expect(edited.contains("DOMAIN,A,B # keep"))
        #expect(edited.contains("DOMAIN,api.example.test,选组"))
        try CoreBridge.validate(yaml: Data(edited.utf8))
    }

    @Test func importsShadowrocketVLESS() throws {
        let id = "17ca6a90-a74a-4c9b-b210-114056d92304"
        let authority = Data("auto:\(id)@[2001:db8::1]:443".utf8).base64EncodedString()
        let link = "vless\\://\(authority)?remarks=HK-Reality+Example&tls=1&peer=front.example&udp=1&xtls=2"
            + "&pbk=ppQ9FwLrLIa0AOrp1WvcyiaQ37vg2WSy_CD4bIdiTUw&sid=001122334455"
        let node = try ProxyNodeYAML.parse(link: link)
        #expect(node.fields["name"] == "HK-Reality Example")
        #expect(node.fields["server"] == "2001:db8::1")
        #expect(node.fields["uuid"] == id)
        #expect(node.fields["flow"] == "xtls-rprx-vision")
        #expect(node.fields["servername"] == "front.example")
        let yaml = try ProxyNodeYAML.applying([:], to: "mode: rule", originalName: nil, template: node.template, group: nil)
        #expect(try ProxyNodeYAML.catalog(in: yaml).nodes.first == node.fields)
        try CoreBridge.validate(yaml: Data(yaml.utf8))
    }

    @Test func keepsRuleAndProviderDependencies() throws {
        let extra = """
        proxy-providers:
          overseas: {type: inline, payload: [{name: C, type: direct}]}
        proxy-groups:
          - {name: Select, type: select, use: [overseas]}
        rule-providers:
          sites: {type: inline, behavior: domain, payload: [example.org]}
        sub-rules:
          filtered: ['RULE-SET,sites,Select', 'MATCH,DIRECT']
        rules:
          - SUB-RULE,(NETWORK,tcp),filtered
        """
        let merged = try ProfileMerge.merge(sources: [proxyA, extra])
        for key in ["proxy-providers", "rule-providers", "sub-rules", "overseas", "RULE-SET,sites,Select"] {
            #expect(merged.contains(key))
        }
    }
}
