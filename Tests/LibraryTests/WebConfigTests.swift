import Foundation
import Testing
@testable import Library

@Suite struct WebEditorSettingsTests {
    @Test func defaultsAreDisabledWithValidPort() {
        let settings = WebEditorSettings.defaults
        #expect(!settings.isEnabled)
        #expect(settings.port == 8_787)
        #expect(settings.hasValidPort)
    }

    @Test func portRangeRejectsPrivilegedAndInvalidPorts() {
        #expect(!WebEditorSettings(port: 80).hasValidPort)
        #expect(!WebEditorSettings(port: 1_023).hasValidPort)
        #expect(WebEditorSettings(port: 1_024).hasValidPort)
        #expect(WebEditorSettings(port: 65_535).hasValidPort)
        #expect(!WebEditorSettings(port: 65_536).hasValidPort)
    }

    @Test func parsePortAcceptsWhitespaceAndRejectsInvalidText() {
        #expect(WebEditorSettings.parsePort("8787") == 8_787)
        #expect(WebEditorSettings.parsePort(" 1024 \n") == 1_024)
        #expect(WebEditorSettings.parsePort("") == nil)
        #expect(WebEditorSettings.parsePort("   ") == nil)
        #expect(WebEditorSettings.parsePort("8080abc") == nil)
        #expect(WebEditorSettings.parsePort("1023") == nil)
        #expect(WebEditorSettings.parsePort("65536") == nil)
    }

    @Test func backupCopyDropsWebEditorButKeepsOtherSettings() {
        let settings = HostSettings(
            autoConnect: .defaults,
            logRetention: .last50,
            webEditor: WebEditorSettings(isEnabled: true, port: 9_000)
        )
        let backup = settings.backupCopy
        #expect(backup.webEditor == .defaults)
        #expect(backup.logRetention == .last50)
        #expect(settings.webEditor.isEnabled)
        #expect(settings.webEditor.port == 9_000)
    }

    @Test func hostSettingsRoundTripsWebEditor() throws {
        let settings = HostSettings(
            autoConnect: .defaults,
            logRetention: .last10,
            webEditor: WebEditorSettings(isEnabled: true, port: 9_090)
        )
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(HostSettings.self, from: data)
        #expect(decoded == settings)
        #expect(decoded.webEditor.isEnabled)
        #expect(decoded.webEditor.port == 9_090)
    }

    @Test func hostSettingsDecodesPreWebEditorJSON() throws {
        let legacy = """
        {
          "autoConnect": {
            "enabled": true,
            "ssidRules": [],
            "cellular": 1,
            "fallback": 0
          },
          "logRetention": 50
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(HostSettings.self, from: legacy)
        #expect(decoded.logRetention == .last50)
        #expect(decoded.webEditor == .defaults)
    }
}

/// Isolated App Group stand-in for settings tests.
private func makeDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

/// Guards the shipping posture that no browser-facing surface is exposed
/// until the user opts in: the LAN web editor stays off, and the
/// "Disable Web Controller" master switch starts on so meow-rs binds
/// neither its loopback HTTP controller nor the bundled Web UI.
@Suite struct WebSurfaceDefaultsTests {
    @Test @MainActor func runtimeChangesRollBackWhenTheFileCannotBeWritten() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RuntimeSettings(path: directory.appendingPathComponent("missing/runtime.json").path)
        settings.disableExternalController = false
        settings.hideVPNIcon = true
        settings.enableAutoLatencyTest = false
        settings.logLevel = .debug
        #expect(settings.snapshot == .defaults)
    }

    @Test func freshInstallExposesNoBrowserSurface() {
        #expect(!WebEditorSettings.defaults.isEnabled)
        #expect(!HostSettings.defaults.webEditor.isEnabled)
        #expect(RuntimeSettings.Snapshot.defaults.disableExternalController)
        #expect(!RuntimeSettings.Snapshot.defaults.enableLocalDevVPNLoopback)
    }

    @Test @MainActor func missingRuntimeSettingsFileDisablesWebController() throws {
        // The Rust core reads the same file and applies its own default
        // when the host app has not written it yet, so both layers must
        // agree on the disabled-controller posture.
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RuntimeSettings(
            path: directory.appendingPathComponent("runtime_settings.json").path
        )
        #expect(settings.disableExternalController)
    }

    @Test @MainActor func persistedChoiceWinsOverTheDefault() throws {
        // Only the default changed; an install that already turned the
        // controller on keeps its saved preference.
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runtime_settings.json")
        let json = #"{"activeProfileID":null,"disableExternalController":false,"logLevel":2}"#
        try Data(json.utf8).write(to: file)

        let settings = RuntimeSettings(path: file.path)
        #expect(!settings.disableExternalController)
    }

    @Test func oldRuntimeSettingsDefaultLocalDevVPNLoopbackToOff() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(!snapshot.enableLocalDevVPNLoopback)
    }

    @Test func runtimeSettingsDecodeLocalDevVPNOptIn() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"enableLocalDevVPNLoopback":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(snapshot.enableLocalDevVPNLoopback)
    }

    @Test @MainActor func restoredLegacyLoopbackRetainsPreviewScope() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        var old = settings.snapshot
        old.enableLocalDevVPNLoopback = true
        old.loopbackOnlyMode = true
        try settings.replace(with: old)
        #expect(RuntimeSettings(path: path).snapshot == old)
    }
}

/// The auto latency test switch keeps the shipping posture: meow-rs keeps
/// running the node latency checks the profile configures until the user
/// turns the switch off. A saved opt-out survives restarts, and a file
/// written before the switch existed decodes as enabled.
@Suite struct AutoLatencyTestDefaultsTests {
    @Test func freshInstallKeepsAutoLatencyTestOn() {
        #expect(RuntimeSettings.Snapshot.defaults.enableAutoLatencyTest)
    }

    @Test @MainActor func missingRuntimeSettingsFileKeepsAutoLatencyTestOn() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RuntimeSettings(
            path: directory.appendingPathComponent("runtime_settings.json").path
        )
        #expect(settings.enableAutoLatencyTest)
    }

    @Test func oldRuntimeSettingsDefaultAutoLatencyTestToOn() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(snapshot.enableAutoLatencyTest)
    }

    @Test func runtimeSettingsDecodeAutoLatencyTestOptOut() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"enableAutoLatencyTest":false,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(!snapshot.enableAutoLatencyTest)
    }

    @Test @MainActor func autoLatencyTestChoicePersists() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        settings.enableAutoLatencyTest = false

        #expect(!settings.enableAutoLatencyTest)
        #expect(!RuntimeSettings.loadSnapshot(at: path).enableAutoLatencyTest)
    }

    @Test @MainActor func replacingSnapshotCarriesAutoLatencyTestChoice() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        var snapshot = settings.snapshot
        snapshot.enableAutoLatencyTest = false
        try settings.replace(with: snapshot)

        #expect(!settings.enableAutoLatencyTest)
        #expect(!RuntimeSettings.loadSnapshot(at: path).enableAutoLatencyTest)
    }
}

/// The hide-VPN-icon switch is opt-in: a fresh install keeps showing the
/// status bar badge. When on, the tunnel provider excludes 0.0.0.0/31 and
/// ::/127 at startup, which makes iOS drop the badge. A file written
/// before the switch existed decodes as off.
@Suite struct HideVPNIconTests {
    @Test func freshInstallKeepsVPNIconShown() {
        #expect(!RuntimeSettings.Snapshot.defaults.hideVPNIcon)
    }

    @Test @MainActor func missingRuntimeSettingsFileKeepsVPNIconShown() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RuntimeSettings(
            path: directory.appendingPathComponent("runtime_settings.json").path
        )
        #expect(!settings.hideVPNIcon)
    }

    @Test func oldRuntimeSettingsDefaultHideVPNIconToOff() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(!snapshot.hideVPNIcon)
    }

    @Test func runtimeSettingsDecodeHideVPNIconOptIn() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"hideVPNIcon":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(snapshot.hideVPNIcon)
    }

    @Test @MainActor func hideVPNIconChoicePersists() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        settings.hideVPNIcon = true

        #expect(settings.hideVPNIcon)
        #expect(RuntimeSettings.loadSnapshot(at: path).hideVPNIcon)
    }

    @Test @MainActor func replacingSnapshotCarriesHideVPNIconChoice() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        var snapshot = settings.snapshot
        snapshot.hideVPNIcon = true
        try settings.replace(with: snapshot)

        #expect(settings.hideVPNIcon)
        #expect(RuntimeSettings.loadSnapshot(at: path).hideVPNIcon)
    }
}

@Suite struct WebConfigHTTPResponseTests {
    @Test func jsonResponseIsSerializedWithContentLength() throws {
        let response = WebConfigHTTPResponse.json(["ok": true], status: 200)
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Type: application/json; charset=utf-8"))
        #expect(text.contains("Content-Length: "))
        #expect(text.contains("Connection: close"))
        #expect(text.contains("{\"ok\":true}"))
    }

    @Test func errorResponseUsesRequestedStatus() throws {
        let response = WebConfigHTTPResponse.jsonError("Unauthorized", status: 401)
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        #expect(text.contains("{\"error\":\"Unauthorized\"}"))
    }

    @Test func noContentResponseOmitsContentLength() throws {
        let response = WebConfigHTTPResponse.empty(status: 204)
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.hasPrefix("HTTP/1.1 204 No Content\r\n"))
        #expect(!text.contains("Content-Length"))
    }

    @Test func htmlResponseCannotBeFramed() throws {
        let response = WebConfigHTTPResponse.html("<html></html>")
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.contains("frame-ancestors 'none'"))
        #expect(text.contains("X-Frame-Options: DENY"))
    }

    @Test func timeoutResponseUses408() throws {
        let response = WebConfigHTTPResponse.jsonError("Request timed out", status: 408)
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.hasPrefix("HTTP/1.1 408 Request Timeout\r\n"))
    }
}

@Suite struct LocalNetworkAddressRankTests {
    @Test func ranksLANInterfacesAndRejectsVirtualOnes() {
        #expect(LocalNetworkAddress.interfaceRank(for: "en0") == 4)
        #expect(LocalNetworkAddress.interfaceRank(for: "en1") == 3)
        #expect(LocalNetworkAddress.interfaceRank(for: "bridge100") == 2)
        #expect(LocalNetworkAddress.interfaceRank(for: "ap1") == 1)
        #expect(LocalNetworkAddress.interfaceRank(for: "utun3") == nil)
        #expect(LocalNetworkAddress.interfaceRank(for: "ipsec0") == nil)
        #expect(LocalNetworkAddress.interfaceRank(for: "pdp_ip0") == nil)
        #expect(LocalNetworkAddress.interfaceRank(for: "awdl0") == nil)
    }
}

@MainActor
@Suite struct WebConfigURLTests {
    @Test func baseURLDoesNotExposeToken() throws {
        let urls = WebConfigServer.makeURLs(
            host: "192.0.2.10",
            port: 8_787,
            token: "secret-token"
        )
        let base = try #require(urls.base)
        #expect(base.absoluteString == "http://192.0.2.10:8787/")
        #expect(base.query == nil)
        #expect(!base.absoluteString.contains("secret-token"))
    }

    @Test func accessURLIncludesTokenAndLocalURLUsesLoopback() throws {
        let urls = WebConfigServer.makeURLs(
            host: "192.0.2.10",
            port: 9_000,
            token: "secret-token"
        )
        let access = try #require(urls.access)
        let local = try #require(urls.local)
        let accessComponents = try #require(URLComponents(url: access, resolvingAgainstBaseURL: false))
        let localComponents = try #require(URLComponents(url: local, resolvingAgainstBaseURL: false))

        #expect(accessComponents.queryItems == [URLQueryItem(name: "token", value: "secret-token")])
        #expect(accessComponents.host == "192.0.2.10")
        #expect(accessComponents.port == 9_000)
        #expect(localComponents.host == "127.0.0.1")
        #expect(localComponents.port == 9_000)
        #expect(localComponents.queryItems == [URLQueryItem(name: "token", value: "secret-token")])
    }
}

@MainActor
@Suite struct WebConfigRouterTests {
    private let router = WebConfigRouter()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func makeStore() -> ProfileStore {
        ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime").path))
    }

    private func revision(of response: WebConfigHTTPResponse) throws -> String {
        struct Detail: Decodable { let revision: String }
        return try JSONDecoder().decode(Detail.self, from: response.body).revision
    }

    private func request(_ method: String, _ path: String) -> WebConfigHTTPRequest {
        WebConfigHTTPRequest(
            method: method,
            path: path,
            query: [:],
            headers: [:],
            body: Data()
        )
    }

    @Test func apiRequiresToken() async {
        let response = await router.respond(to: request("GET", "/api/profiles"), token: nil)
        #expect(response.status == 401)
    }

    @Test func unknownPathRequiresToken() async {
        let response = await router.respond(to: request("GET", "/not-a-route"), token: nil)
        #expect(response.status == 401)
    }

    @Test func faviconIsPublic() async {
        let response = await router.respond(to: request("GET", "/favicon.ico"), token: nil)
        #expect(response.status == 204)
    }

    @Test func rootDoesNotRequireToken() async {
        // With bundled assets available this is 200; in a source-only test
        // harness it is 500. Either way it must not be the API 401.
        let response = await router.respond(to: request("GET", "/"), token: nil)
        #expect(response.status != 401)
    }

    @Test func staticAssetsArePublic() async {
        let css = await router.respond(to: request("GET", "/app.css"), token: nil)
        let js = await router.respond(to: request("GET", "/app.js"), token: nil)
        #expect(css.status != 401)
        #expect(js.status != 401)
    }

    @Test func validationErrorsAreClientErrorsAndStorageErrorsAreServerErrors() {
        #expect(WebConfigRouter.status(for: ProfileValidationError(message: "bad yaml")) == 400)
        #expect(WebConfigRouter.status(for: CocoaError(.fileWriteNoPermission)) == 500)
        #expect(WebConfigRouter.status(for: ProfileError.profileDeleted) == 404)
        #expect(WebConfigRouter.status(for: ProfileError.contentChanged) == 409)
    }

    @Test func profileRoutesDistinguishInvalidPathsAndUnsupportedMethods() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let router = WebConfigRouter(store: store)
        let profile = try await store.importYAML(.init(content: "mixed-port: 7890\n"), name: "A")
        let path = "/api/profiles/\(profile.id)"
        for (method, route, expected) in [
            ("GET", "/api/profiles/", 400), ("GET", "/api/profiles/unknown", 404),
            ("POST", path, 405), ("GET", path + "/activate", 405),
            ("GET", path + "/", 404), ("POST", path + "/activate/other", 404),
            ("PUT", path, 400), ("POST", "/api/profiles", 400)
        ] {
            let request = WebConfigHTTPRequest(method: method, path: route, query: ["token": "test"],
                                               headers: [:], body: Data())
            let response = await router.respond(to: request, token: "test")
            #expect(response.status == expected, "\(method) \(route)")
        }
        #expect(store.profiles == [profile])
    }

    @Test func webEditsRequireTheRevisionOfBothYAMLAndName() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let router = WebConfigRouter(store: store)
        let yaml = "mixed-port: 7890\r\n"
        let profile = try await store.importYAML(.init(content: yaml), name: "A")
        func call(_ method: String, _ fields: [String: String] = [:]) async throws -> WebConfigHTTPResponse {
            let request = WebConfigHTTPRequest(
                method: method, path: "/api/profiles/\(profile.id)", query: ["token": "test"], headers: [:],
                body: try JSONEncoder().encode(fields)
            )
            return await router.respond(to: request, token: "test")
        }
        let opened = try await call("GET")
        let original = try revision(of: opened)
        let renamed = try await call("PUT", ["name": "B", "yaml": yaml, "revision": original])
        let next = try revision(of: renamed)
        #expect(next != original)
        let staleRename = try await call("PUT", ["name": "C", "yaml": yaml, "revision": original])
        #expect(staleRename.status == 409)
        let saved = try await call("PUT", ["name": "B", "yaml": "mixed-port: 7891\n", "revision": next])
        #expect(saved.status == 200)
        let staleContent = try await call("PUT", ["name": "C", "yaml": yaml, "revision": next])
        #expect(staleContent.status == 409)
        let missing = try await call("PUT", ["name": "D", "yaml": yaml])
        #expect(missing.status == 409)
        #expect(store.active?.name == "B")
        let file = root.appendingPathComponent("Profiles").appendingPathComponent(profile.fileName)
        #expect(try String(contentsOf: file, encoding: .utf8) == "mixed-port: 7891\n")
    }

    @Test func deletingFromAnOldBrowserTabPreservesTheNewerRevision() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let original = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let profile = try await store.importYAML(original, name: "Initial")
        let router = WebConfigRouter(store: store)
        func request(_ method: String, revision: String? = nil) async -> WebConfigHTTPResponse {
            let headers = revision.map { ["if-match": "\"\($0)\""] } ?? [:]
            let req = WebConfigHTTPRequest(method: method, path: "/api/profiles/\(profile.id)", query: ["token": "test"],
                                           headers: headers, body: Data())
            return await router.respond(to: req, token: "test")
        }
        func currentRevision() async throws -> String {
            try revision(of: await request("GET"))
        }
        let first = try await currentRevision()
        try await store.updateContent(of: profile, validatedYAML: original, name: "Renamed")
        #expect(await request("DELETE", revision: first).status == 409)
        #expect(await request("DELETE").status == 409)
        let second = try await currentRevision()
        let renamed = try #require(store.active)
        try await store.updateContent(of: renamed, validatedYAML: .init(content: "mixed-port: 7891\n"))
        #expect(await request("DELETE", revision: second).status == 409)
        #expect(store.active?.name == "Renamed")
        let latest = try await currentRevision()
        #expect(await request("DELETE", revision: latest).status == 204)
        #expect(store.profiles.isEmpty)
    }

    @Test func activationReportsReloadFailureAndCanRetryTheSelectedProfile() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        _ = try await store.importYAML(yaml, name: "A")
        let second = try await store.importYAML(yaml, name: "B")
        var attempts = 0
        let settings = SettingsChangeCoordinator(center: NotificationCenter(), availability: { .ready }, refreshLogLevel: {}) {
            attempts += 1
            if attempts == 1 { throw ReloadMemoryError() }
        }
        let router = WebConfigRouter(store: store, settings: settings)
        let request = WebConfigHTTPRequest(method: "POST", path: "/api/profiles/\(second.id)/activate",
                                           query: ["token": "test"], headers: [:], body: Data())
        struct Result: Decodable { let application: String }
        let failed = await router.respond(to: request, token: "test")
        #expect(store.active == second)
        #expect(try JSONDecoder().decode(Result.self, from: failed.body).application == "failed")
        let retried = await router.respond(to: request, token: "test")
        #expect(try JSONDecoder().decode(Result.self, from: retried.body).application == "applied")
        #expect(attempts == 2)
    }
}
