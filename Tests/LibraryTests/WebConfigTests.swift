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

/// Guards the shipping posture that no browser-facing surface is exposed
/// until the user opts in: the LAN web editor stays off, and the
/// "Disable Web Controller" master switch starts on so mihomo binds
/// neither its loopback HTTP controller nor the bundled Web UI.
@Suite struct WebSurfaceDefaultsTests {
    /// Isolated App Group stand-in so a test never touches the real
    /// runtime_settings.json of the machine running the suite.
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func freshInstallExposesNoBrowserSurface() {
        #expect(!WebEditorSettings.defaults.isEnabled)
        #expect(!HostSettings.defaults.webEditor.isEnabled)
        #expect(RuntimeSettings.Snapshot.defaults.disableExternalController)
        #expect(!RuntimeSettings.Snapshot.defaults.enableLocalDevVPNLoopback)
    }

    @Test @MainActor func missingRuntimeSettingsFileDisablesWebController() throws {
        // The Go core reads the same file and applies its own default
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

    @Test @MainActor func localDevVPNLoopbackChoicePersists() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        settings.enableLocalDevVPNLoopback = true

        #expect(settings.enableLocalDevVPNLoopback)
        #expect(RuntimeSettings.loadSnapshot(at: path).enableLocalDevVPNLoopback)
    }
}

/// The auto latency test switch keeps the shipping posture: mihomo keeps
/// running the node latency checks the profile configures until the user
/// turns the switch off. A saved opt-out survives restarts, and a file
/// written before the switch existed decodes as enabled.
@Suite struct AutoLatencyTestDefaultsTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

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
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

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

/// Loopback-only mode is a sub-option of the LocalDevVPN route: it keeps
/// the default route, IPv6 and DNS with the system, so it only means
/// anything while the address is routed. A fresh install has both off, and
/// a file written before the switch existed decodes as off.
@Suite struct LoopbackOnlyModeTests {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func freshInstallKeepsLoopbackOnlyModeOff() {
        #expect(!RuntimeSettings.Snapshot.defaults.loopbackOnlyMode)
    }

    @Test @MainActor func missingRuntimeSettingsFileKeepsLoopbackOnlyModeOff() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let settings = RuntimeSettings(
            path: directory.appendingPathComponent("runtime_settings.json").path
        )

        #expect(!settings.loopbackOnlyMode)
        #expect(!settings.enableLocalDevVPNLoopback)
    }

    @Test func oldRuntimeSettingsDefaultLoopbackOnlyModeToOff() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(!snapshot.loopbackOnlyMode)
    }

    @Test func runtimeSettingsDecodeLoopbackOnlyOptIn() throws {
        let json = #"{"activeProfileID":null,"disableExternalController":true,"enableLocalDevVPNLoopback":true,"loopbackOnlyMode":true,"logLevel":2}"#
        let snapshot = try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: Data(json.utf8))
        #expect(snapshot.loopbackOnlyMode)
    }

    @Test @MainActor func loopbackOnlyChoicePersistsWithItsRoute() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        settings.loopbackOnlyMode = true

        // Routing the address is the whole point of the mode, so the two
        // switches always travel together and land in one write.
        #expect(settings.loopbackOnlyMode)
        #expect(settings.enableLocalDevVPNLoopback)
        let stored = RuntimeSettings.loadSnapshot(at: path)
        #expect(stored.loopbackOnlyMode)
        #expect(stored.enableLocalDevVPNLoopback)
    }

    @Test @MainActor func droppingTheLoopbackRouteDropsTheMode() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        settings.loopbackOnlyMode = true
        settings.enableLocalDevVPNLoopback = false

        #expect(!settings.loopbackOnlyMode)
        #expect(!settings.enableLocalDevVPNLoopback)
        #expect(!RuntimeSettings.loadSnapshot(at: path).loopbackOnlyMode)
    }

    @Test @MainActor func handEditedFileCannotHoldTheModeWithoutItsRoute() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("runtime_settings.json")
        let json = #"{"activeProfileID":null,"disableExternalController":true,"enableLocalDevVPNLoopback":false,"loopbackOnlyMode":true,"logLevel":2}"#
        try Data(json.utf8).write(to: file)

        let settings = RuntimeSettings(path: file.path)

        #expect(settings.loopbackOnlyMode)
        #expect(settings.enableLocalDevVPNLoopback)
    }

    /// iCloud restore goes through `replace(with:)`, so a backup can't be
    /// the one place that holds the mode without its route either.
    @Test @MainActor func restoringABackupKeepsTheModeWithItsRoute() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("runtime_settings.json").path
        let settings = RuntimeSettings(path: path)

        var snapshot = settings.snapshot
        snapshot.loopbackOnlyMode = true
        try settings.replace(with: snapshot)

        #expect(settings.loopbackOnlyMode)
        #expect(settings.enableLocalDevVPNLoopback)
        let stored = RuntimeSettings.loadSnapshot(at: path)
        #expect(stored.loopbackOnlyMode)
        #expect(stored.enableLocalDevVPNLoopback)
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
    }
}
