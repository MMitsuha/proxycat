import Foundation
import Testing
@testable import Library

@MainActor
@Suite(.serialized)
struct ProfileLifecycleE2ETests {
    private let fm = FileManager.default

    private func makeTempDirectory() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("proxycat-profile-e2e-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDefaults() throws -> (suite: String, defaults: UserDefaults) {
        let suite = "io.proxycat.e2e.profile.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (suite, defaults)
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return true
    }

    @Test func fullProfileLifecycleValidateEditMergeDiagnoseTestAndReload() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let runtimePath = root.appendingPathComponent("runtime_settings.json").path
        let runtime = RuntimeSettings(path: runtimePath)
        let savedCases = RuleTestCaseStore(defaults: defaults)
        let comparisons = RuleComparisonStore(defaults: defaults, saved: savedCases) { cases, before, after, id in
            try (
                RuleTester.evaluate(cases, yaml: before, modules: Data(), profileID: id),
                RuleTester.evaluate(cases, yaml: after, modules: Data(), profileID: id)
            )
        }
        let store = ProfileStore(root: root, runtime: runtime, comparisons: comparisons)

        // 1. Invalid YAML is rejected by real Libmihomo validation and leaves no files behind.
        await #expect(throws: ProfileValidationError.self) {
            try await store.importYAML("proxies: [not-a-valid-map]\n", name: "Broken")
        }
        #expect(store.profiles.isEmpty)

        // 2. Import primary profile from YAML string and secondary profile from an on-disk .yaml file.
        let primaryYAML = """
        mode: rule
        mixed-port: 7890
        proxies:
          - { name: Tokyo, type: ss, server: tokyo.example, port: 443, cipher: aes-128-gcm, password: secret }
        proxy-groups:
          - { name: Proxy, type: select, proxies: [Tokyo, DIRECT] }
        rules:
          - DOMAIN-SUFFIX,app.example,Proxy
          - MATCH,DIRECT
        """
        let primary = try await store.importYAML(primaryYAML, name: "Primary")
        #expect(store.active == primary)

        let secondaryFile = root.appendingPathComponent("Secondary.yaml")
        let secondaryYAML = """
        mode: rule
        mixed-port: 7891
        proxies:
          - { name: UnusedBackup, type: ss, server: backup.example, port: 8443, cipher: aes-128-gcm, password: secret }
        mitm:
          enable: true
          domain: [api.example.org]
          ports: [443]
          encrypted-sni-policy: skip
          rules:
            - url: '^https://api[.]example[.]org/ads$'
              action: reject
        rules:
          - DOMAIN,ads.example.org,REJECT
          - DOMAIN,ads.example.org,REJECT
          - MATCH,DIRECT
        """
        try Data(secondaryYAML.utf8).write(to: secondaryFile)
        let secondary = try await store.importYAML(from: secondaryFile)
        #expect(secondary.name == "Secondary")
        #expect(store.profiles.count == 2)

        // 3. Proxy node schema inspection, link import, and node patch on primary profile.
        let schema = try ProxyNodeYAML.optionSchema()
        #expect(schema["trojan"]?.isEmpty == false)

        let importedNode = try ProxyNodeYAML.parse(link: "trojan://demo@edge.example:443?type=ws&path=%2Fedge#EdgeNode")
        #expect(importedNode.fields["name"] == "EdgeNode")
        #expect(importedNode.fields["server"] == "edge.example")

        let currentPrimaryYAML = try await store.readCurrentYAML(of: primary)
        let withAddedNode = try ProxyNodeYAML.applying(
            ["name": "Edge-HK"],
            to: currentPrimaryYAML,
            originalName: nil,
            template: importedNode.template,
            group: "Proxy"
        )
        let editedNodeYAML = try ProxyNodeYAML.applying(
            ["port": "8443"],
            to: withAddedNode,
            originalName: "Edge-HK",
            template: nil,
            group: nil
        )
        let nodeCatalog = try ProxyNodeYAML.catalog(in: editedNodeYAML)
        #expect(nodeCatalog.nodes.map { $0["name"] } == ["Tokyo", "Edge-HK"])
        #expect(nodeCatalog.nodes.last?["port"] == "8443")
        #expect(nodeCatalog.groups == ["Proxy"])

        // 4. MITM structured edits (ports, domains, validated JS rewrite rule) persisted to primary profile.
        let mitmConfig = MitmProfileConfig(
            isEnabled: true,
            domains: MitmProfileConfigYAML.parseDomainsText("api.example.org\n+.service.example"),
            ports: try MitmProfileConfigYAML.parsePortsText("443, 8443"),
            encryptedSNIPolicy: .skip,
            rules: [
                MitmRewriteRule(
                    url: "^https://service[.]example/config$",
                    action: .responseJS,
                    script: "function rewrite(message) { return message }",
                    description: "Identity check"
                )
            ]
        )
        let primaryWithMitm = try MitmProfileConfigYAML.replacingConfig(in: editedNodeYAML, with: mitmConfig)
        try await store.updateContent(
            of: primary,
            yaml: primaryWithMitm,
            name: "Primary Edited",
            expectedYAML: currentPrimaryYAML
        )
        let updatedPrimary = try #require(store.profiles.first { $0.id == primary.id })
        #expect(updatedPrimary.name == "Primary Edited")

        // 5. Merging mismatched MITM scopes is rejected by Libmihomo, while aligned scopes merge cleanly.
        await #expect(throws: ProfileMergeError.ruleScope) {
            try await store.importMerged([updatedPrimary, secondary], name: "Blocked Merge")
        }

        var alignedSecondaryMitm = try MitmProfileConfigYAML.editableConfig(from: secondaryYAML)
        alignedSecondaryMitm.domains = mitmConfig.domains
        alignedSecondaryMitm.ports = mitmConfig.ports
        let alignedSecondaryYAML = try MitmProfileConfigYAML.replacingConfig(in: secondaryYAML, with: alignedSecondaryMitm)
        try await store.updateContent(of: secondary, yaml: alignedSecondaryYAML)
        let alignedSecondary = try #require(store.profiles.first { $0.id == secondary.id })

        let merged = try await store.importMerged([updatedPrimary, alignedSecondary], name: "Merged Production")
        let mergedYAML = try await store.readCurrentYAML(of: merged)
        let mergedNodes = try ProxyNodeYAML.catalog(in: mergedYAML)
        #expect(Set(mergedNodes.nodes.compactMap { $0["name"] }) == ["Tokyo", "Edge-HK", "UnusedBackup"])
        let mergedMitm = try MitmProfileConfigYAML.editableConfig(from: mergedYAML)
        #expect(mergedMitm.isEnabled)
        #expect(mergedMitm.ports == [443, 8443])
        #expect(mergedMitm.domains.contains("api.example.org"))
        #expect(mergedMitm.domains.contains("+.service.example"))
        #expect(mergedMitm.rules.count == 2)

        // 6. ProfileDoctor diagnoses duplicate rule on secondary before merge and unused node on merged profile.
        let secondaryFindings = try await ProfileDoctor.check(alignedSecondary, in: store, settings: runtime.snapshot)
        #expect(secondaryFindings.contains { $0.code == .duplicateRule && $0.severity == .warning })

        let mergedFindings = try await ProfileDoctor.check(merged, in: store, settings: runtime.snapshot)
        #expect(!mergedFindings.contains { $0.code == .duplicateRule })
        #expect(mergedFindings.contains { $0.code == .unusedNode && $0.subject == "UnusedBackup" && $0.severity == .info })

        // 7. RuleTester + RuleTestCaseStore + RuleLocationDraft safe policy edit + RuleComparison replay.
        let appCase = RuleTestCase(destination: "https://sub.app.example/v1", expectedPolicy: "Proxy")
        let adsCase = RuleTestCase(destination: "ads.example.org", expectedPolicy: "REJECT")
        let initialResults = try RuleTester.evaluate([appCase, adsCase], yaml: mergedYAML, trace: true)
        #expect(initialResults.map(\.policy) == ["Proxy", "REJECT"])
        #expect(initialResults[0].verdict(expectedPolicy: appCase.expectedPolicy) == .passed)
        #expect(initialResults[1].verdict(expectedPolicy: adsCase.expectedPolicy) == .passed)
        for (test, result) in zip([appCase, adsCase], initialResults) {
            savedCases.save(test, result: result)
        }
        #expect(savedCases.cases.count == 2)

        let matchedRule = try #require(initialResults[0].match)
        let draft = try await store.ruleDraft(for: merged, rule: matchedRule)
        #expect(draft.policy == "Proxy")
        #expect(draft.choices.contains("DIRECT"))
        let preview = try await draft.preview(target: "DIRECT", test: appCase)
        #expect(preview.before.policy == "Proxy")
        #expect(preview.after.policy == "DIRECT")
        try await store.saveRulePolicy("DIRECT", in: draft)

        try #require(await waitUntil { comparisons.running.isEmpty && !comparisons.reports.isEmpty })
        let report = try #require(comparisons.reports.first { $0.id == merged.id })
        #expect(report.total == 2)
        #expect(report.changed == 1)
        #expect(report.failed == 1)
        #expect(report.isCurrent(for: savedCases.cases))
        let changedEntry = try #require(report.entries.first { $0.changed })
        #expect(changedEntry.before?.verdict == .passed)
        #expect(changedEntry.after.verdict == .failed)
        #expect(changedEntry.after.policy == "DIRECT")

        // 8. Switch active profile and reload all state from completely fresh store instances.
        let currentMerged = try #require(store.profiles.first { $0.id == merged.id })
        try store.setActive(currentMerged)

        let freshRuntime = RuntimeSettings(path: runtimePath)
        let freshCases = RuleTestCaseStore(defaults: defaults)
        let freshComparisons = RuleComparisonStore(defaults: defaults, saved: freshCases)
        let freshStore = ProfileStore(root: root, runtime: freshRuntime, comparisons: freshComparisons)

        #expect(freshRuntime.activeProfileID == merged.id)
        #expect(freshStore.active?.id == merged.id)
        #expect(freshStore.profiles.map(\.name) == ["Primary Edited", "Secondary", "Merged Production"])
        #expect(freshCases.cases.count == 2)
        #expect(freshComparisons.reports.first?.id == merged.id)
        #expect(freshComparisons.reports.first?.failed == 1)

        let reloadedMergedYAML = try await freshStore.readCurrentYAML(of: try #require(freshStore.active))
        let postEditEval = try RuleTester.evaluate([appCase, adsCase], yaml: reloadedMergedYAML)
        #expect(postEditEval.map(\.policy) == ["DIRECT", "REJECT"])
        let reloadedMitm = try MitmProfileConfigYAML.editableConfig(from: reloadedMergedYAML)
        #expect(reloadedMitm == mergedMitm)
    }

    @Test func webConfigRouterEndToEndCRUDAndActivationPersistence() async throws {
        let root = try makeTempDirectory()
        defer { try? fm.removeItem(at: root) }

        let runtimePath = root.appendingPathComponent("runtime_settings.json").path
        let runtime = RuntimeSettings(path: runtimePath)
        let store = ProfileStore(root: root, runtime: runtime)
        var appliedReloads = 0
        let settings = SettingsChangeCoordinator(
            center: NotificationCenter(),
            availability: { .ready },
            settings: runtime,
            readAppliedProfile: { store.activeProfileID },
            refreshLogLevel: {},
            reload: { appliedReloads += 1 }
        )
        let router = WebConfigRouter(store: store, settings: settings)
        let token = "e2e-web-token"

        func send(
            _ method: String,
            _ path: String,
            headers: [String: String] = [:],
            body: Data = Data()
        ) async -> WebConfigHTTPResponse {
            var allHeaders = headers
            allHeaders["authorization"] = "Bearer \(token)"
            let request = WebConfigHTTPRequest(method: method, path: path, query: [:], headers: allHeaders, body: body)
            return await router.respond(to: request, token: token)
        }

        // Create two profiles via HTTP API (validated by real Libmihomo).
        let yamlA = "mode: rule\nmixed-port: 7890\nrules:\n  - MATCH,DIRECT\n"
        let yamlB = "mode: rule\nmixed-port: 7892\nrules:\n  - DOMAIN,blocked.example,REJECT\n  - MATCH,DIRECT\n"
        struct Summary: Decodable { let id, name: String; let isActive: Bool; let revision: String?; let application: String? }

        let createBad = await send("POST", "/api/profiles", body: try JSONEncoder().encode(["name": "Bad", "yaml": "proxies: [1]"]))
        #expect(createBad.status == 400)

        let createA = await send("POST", "/api/profiles", body: try JSONEncoder().encode(["name": "Web A", "yaml": yamlA]))
        #expect(createA.status == 201)
        let summaryA = try JSONDecoder().decode(Summary.self, from: createA.body)

        let createB = await send("POST", "/api/profiles", body: try JSONEncoder().encode(["name": "Web B", "yaml": yamlB]))
        #expect(createB.status == 201)
        let summaryB = try JSONDecoder().decode(Summary.self, from: createB.body)
        let revisionB = try #require(summaryB.revision)

        // Update profile B using valid revision, then verify stale revision is rejected.
        let updatedYAMLB = "mode: rule\nmixed-port: 7893\nrules:\n  - MATCH,DIRECT\n"
        let putB = await send(
            "PUT",
            "/api/profiles/\(summaryB.id)",
            body: try JSONEncoder().encode(["name": "Web B Updated", "yaml": updatedYAMLB, "revision": revisionB])
        )
        #expect(putB.status == 200)
        let updatedSummaryB = try JSONDecoder().decode(Summary.self, from: putB.body)
        #expect(updatedSummaryB.name == "Web B Updated")

        let stalePutB = await send(
            "PUT",
            "/api/profiles/\(summaryB.id)",
            body: try JSONEncoder().encode(["name": "Stale", "yaml": yamlB, "revision": revisionB])
        )
        #expect(stalePutB.status == 409)

        // Activate profile B and confirm SettingsChangeCoordinator triggers reload.
        let activateB = await send("POST", "/api/profiles/\(summaryB.id)/activate")
        #expect(activateB.status == 200)
        let activated = try JSONDecoder().decode(Summary.self, from: activateB.body)
        #expect(activated.isActive)
        #expect(activated.application == "applied")
        #expect(appliedReloads == 1)

        // Delete profile A with matching If-Match revision.
        let revisionA = try #require(summaryA.revision)
        let deleteA = await send("DELETE", "/api/profiles/\(summaryA.id)", headers: ["if-match": "\"\(revisionA)\""])
        #expect(deleteA.status == 204)

        // Reload fresh store from disk and verify final persisted state.
        let reloaded = ProfileStore(root: root, runtime: RuntimeSettings(path: runtimePath))
        #expect(reloaded.profiles.count == 1)
        #expect(reloaded.active?.name == "Web B Updated")
        #expect(try await reloaded.readCurrentYAML(of: try #require(reloaded.active)) == updatedYAMLB)
    }
}
