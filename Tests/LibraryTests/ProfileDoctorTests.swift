import Foundation
import Testing
@testable import Library

@Suite struct ProfileDoctorTests {
    @Test func reportsLocationsAndSeverityAcrossBridge() throws {
        let findings = try ProfileDoctor.inspect(yaml: """
        dns: {enhanced-mode: fake-ip}
        rules:
          - DOMAIN,example.org,DIRECT
          - DOMAIN,example.org,DIRECT
          - MATCH,Unknown
        """)

        #expect(findings.map(\.code) == [.override, .duplicateRule, .missingTarget])
        #expect(findings.map(\.severity) == [.info, .warning, .error])
        #expect(findings.map(\.line) == [1, 4, 5])
        #expect(findings.first?.value == "redir-host")
        #expect(findings.first { $0.code == .duplicateRule }?.relatedLine == 3)
        #expect(findings.last?.subject == "Unknown")
    }

    @Test func comparesCurrentSettingsWithoutEchoingSecret() throws {
        let yaml = "log-level: debug\nsecret: private-value\n"
        var settings = RuntimeSettings.Snapshot.defaults
        settings.logLevel = .debug
        let findings = try ProfileDoctor.inspect(yaml: yaml, settings: settings)
        #expect(findings.map(\.code) == [.controller])
        #expect(findings.first?.subject == "secret")
        #expect(findings.first?.value == nil)
    }

    @Test func scopedRoutesDependOnPlatform() throws {
        let findings = try ProfileDoctor.inspect(yaml: """
        proxycat-ios-route-mode: profile
        tun: {route-address: [192.0.2.1/32]}
        """)
        #expect(findings.map(\.code) == [.scopedRoutes])
        #if os(macOS)
        #expect(findings.first?.severity == .error)
        #else
        #expect(findings.first?.severity == .info)
        #endif
    }

    @MainActor @Test func checkingSavedSubscriptionLeavesSelectionAndFilesUnchanged() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let settings = RuntimeSettings(path: root.appendingPathComponent("runtime_settings.json").path)
        let store = ProfileStore(root: root, runtime: settings)
        let local = try await store.importYAML(ValidatedProfileYAML(content: "mode: rule"), name: "Local")
        let yaml = "rules:\n  - MATCH,DIRECT\n  - MATCH,REJECT\n"
        let remote = try await store.importYAML(
            ValidatedProfileYAML(content: yaml), name: "Subscription",
            remoteURL: URL(string: "https://example.invalid/subscription")
        )
        let before = settings.snapshot
        let findings = try await ProfileDoctor.check(remote, in: store, settings: before)
        #expect(findings.map(\.code) == [.shadowedRule])
        #expect(store.active == local)
        #expect(store.profiles == [local, remote])
        #expect(settings.snapshot == before)
        #expect(try await store.readCurrentYAML(of: remote) == yaml)
    }
}
