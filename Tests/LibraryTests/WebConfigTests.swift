import Foundation
@preconcurrency import Network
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

    @Test func runtimeSnapshotContainsOnlyCurrentKernelSettings() throws {
        let data = try JSONEncoder().encode(RuntimeSettings.Snapshot.defaults)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["disableExternalController", "hideVPNIcon", "enableAutoLatencyTest", "logLevel"])
        #expect(try JSONDecoder().decode(RuntimeSettings.Snapshot.self, from: data) == .defaults)
    }
}

/// The auto latency test switch keeps the shipping posture: meow-rs keeps
/// running the node latency checks the profile configures until the user
/// turns the switch off. A saved opt-out survives restarts, and missing values default to enabled.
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
/// ::/127 at startup, which makes iOS drop the badge. Missing values default to off.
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

    @Test func notImplementedResponseUses501() throws {
        let response = WebConfigHTTPError.notImplemented("Transfer-Encoding is not supported").response
        let text = try #require(String(data: response.serialized, encoding: .utf8))
        #expect(text.hasPrefix("HTTP/1.1 501 Not Implemented\r\n"))
    }
}

@Suite struct WebConfigHTTPRequestParsingTests {
    @Test(arguments: [
        "Transfer-Encoding: chunked",
        "tRaNsFeR-eNcOdInG: gzip",
        "Transfer-Encoding: ",
    ])
    func rejectsAnyTransferEncodingHeaderWith501(_ header: String) {
        let raw = Data("POST /api/profiles HTTP/1.1\r\nHost: localhost\r\n\(header)".utf8)
        do {
            _ = try WebConfigHTTP.parseRequestHead(raw)
            Issue.record("Expected Transfer-Encoding to be rejected")
        } catch let error as WebConfigHTTPError {
            #expect(error.response.status == 501)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func rejectsDuplicateContentLengthWith400() {
        let raw = Data(
            "POST /api/profiles HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5".utf8
        )
        do {
            _ = try WebConfigHTTP.parseRequestHead(raw)
            Issue.record("Expected duplicate Content-Length to fail")
        } catch let error as WebConfigHTTPError {
            #expect(error.response.status == 400)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test(arguments: ["", "-1", "+5", "abc", "5, 5", "1 0", "5.0", "٣"])
    func rejectsMalformedContentLengthWith400(_ value: String) {
        let raw = Data("POST /api/profiles HTTP/1.1\r\nContent-Length: \(value)".utf8)
        do {
            _ = try WebConfigHTTP.parseRequestHead(raw)
            Issue.record("Expected malformed Content-Length '\(value)' to fail")
        } catch let error as WebConfigHTTPError {
            #expect(error.response.status == 400)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test(arguments: ["2097153", "99999999999999999999999999999"])
    func rejectsOversizedDigitContentLengthWith413(_ value: String) {
        let raw = Data("POST /api/profiles HTTP/1.1\r\nContent-Length: \(value)".utf8)
        do {
            _ = try WebConfigHTTP.parseRequestHead(raw)
            Issue.record("Expected oversized Content-Length '\(value)' to fail")
        } catch let error as WebConfigHTTPError {
            #expect(error == .tooLarge)
            #expect(error.response.status == 413)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    private func makeLoopbackPair() async throws -> (
        listener: NWListener,
        server: NWConnection,
        client: NWConnection,
        queue: DispatchQueue
    ) {
        let queue = DispatchQueue(label: "io.proxycat.webconfig.test.\(UUID().uuidString)")
        let listener = try NWListener(using: .tcp, on: .any)
        let accepted = AsyncStream<NWConnection>.makeStream()
        let ready = AsyncStream<NWEndpoint.Port>.makeStream()
        listener.newConnectionHandler = { connection in
            accepted.continuation.yield(connection)
            accepted.continuation.finish()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state, let port = listener.port {
                ready.continuation.yield(port)
                ready.continuation.finish()
            }
        }
        listener.start(queue: queue)
        var portIterator = ready.stream.makeAsyncIterator()
        let port = try #require(await portIterator.next())

        let client = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        let clientReady = AsyncStream<Void>.makeStream()
        client.stateUpdateHandler = { state in
            if case .ready = state {
                clientReady.continuation.yield(())
                clientReady.continuation.finish()
            }
        }
        client.start(queue: queue)

        var acceptIterator = accepted.stream.makeAsyncIterator()
        let server = try #require(await acceptIterator.next())
        server.start(queue: queue)

        var readyIterator = clientReady.stream.makeAsyncIterator()
        _ = await readyIterator.next()
        return (listener, server, client, queue)
    }

    private func writeRaw(_ data: Data, to connection: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    @Test func readsSplitDelimiterAcrossSingleByteChunksAndEnforcesStrictHeaderLimit() async throws {
        // 1. Split `\r\n\r\n` across single-byte chunks verifies incremental suffix scanning.
        do {
            let pair = try await makeLoopbackPair()
            defer {
                pair.client.cancel()
                pair.server.cancel()
                pair.listener.cancel()
            }
            let payload = "hello"
            let raw = "POST /api/profiles HTTP/1.1\r\nHost: localhost\r\nContent-Length: \(payload.utf8.count)\r\n\r\n\(payload)"
            let readerTask = Task {
                try await WebConfigHTTP.readRequest(from: pair.server, timeout: .seconds(5))
            }
            for byte in Data(raw.utf8) {
                try await writeRaw(Data([byte]), to: pair.client)
            }
            let request = try await readerTask.value
            #expect(request.method == "POST")
            #expect(request.path == "/api/profiles")
            #expect(String(decoding: request.body, as: UTF8.self) == payload)
        }

        // 2. Exact `maxHeaderBytes` succeeds, while `maxHeaderBytes + 1` fails with 413.
        let limit = 256
        do {
            let pair = try await makeLoopbackPair()
            defer {
                pair.client.cancel()
                pair.server.cancel()
                pair.listener.cancel()
            }
            let prefix = "GET /ok HTTP/1.1\r\nX-Pad: "
            let pad = String(repeating: "a", count: limit - prefix.utf8.count)
            let raw = prefix + pad + "\r\n\r\n"
            #expect((prefix + pad).utf8.count == limit)
            let readerTask = Task {
                try await WebConfigHTTP.readRequest(
                    from: pair.server,
                    timeout: .seconds(5),
                    maxHeaderBytes: limit
                )
            }
            try await writeRaw(Data(raw.utf8), to: pair.client)
            let request = try await readerTask.value
            #expect(request.path == "/ok")
        }

        do {
            let pair = try await makeLoopbackPair()
            defer {
                pair.client.cancel()
                pair.server.cancel()
                pair.listener.cancel()
            }
            let prefix = "GET /too-big HTTP/1.1\r\nX-Pad: "
            let pad = String(repeating: "a", count: limit + 1 - prefix.utf8.count)
            let raw = prefix + pad + "\r\n\r\n"
            let readerTask = Task {
                try await WebConfigHTTP.readRequest(
                    from: pair.server,
                    timeout: .seconds(5),
                    maxHeaderBytes: limit
                )
            }
            try await writeRaw(Data(raw.utf8), to: pair.client)
            do {
                _ = try await readerTask.value
                Issue.record("Expected 413 for header exceeding maxHeaderBytes by 1 byte")
            } catch let error as WebConfigHTTPError {
                #expect(error == .tooLarge)
            }
        }
    }

    @Test func singleConnectionDeadlineTimesOutIdleReadAndStalledSend() async throws {
        // 1. Stalled request read times out and cancels the connection.
        do {
            let pair = try await makeLoopbackPair()
            defer {
                pair.client.cancel()
                pair.server.cancel()
                pair.listener.cancel()
            }
            let deadline = WebConfigConnectionDeadline(
                connection: pair.server,
                timeout: .milliseconds(150),
                queue: pair.queue
            )
            defer { deadline.cancel() }
            try await writeRaw(Data("GET /slow HTTP/1.1\r\n".utf8), to: pair.client)
            do {
                _ = try await WebConfigHTTP.readRequest(from: pair.server, deadline: deadline)
                Issue.record("Expected readRequest to time out")
            } catch let error as WebConfigHTTPError {
                #expect(error == .timedOut)
                #expect(deadline.didTimeOut)
            }
        }

        // 2. Shared deadline also covers `send` when the timer fires before or during send.
        do {
            let pair = try await makeLoopbackPair()
            defer {
                pair.client.cancel()
                pair.server.cancel()
                pair.listener.cancel()
            }
            let deadline = WebConfigConnectionDeadline(
                connection: pair.server,
                timeout: .milliseconds(150),
                queue: pair.queue
            )
            defer { deadline.cancel() }
            // Send a large body to a peer that never reads so the TCP send buffer fills
            // (or the deadline elapses while sending).
            let huge = WebConfigHTTPResponse(
                status: 200,
                headers: ["Content-Type": "application/octet-stream"],
                body: Data(repeating: 0x42, count: 16 * 1024 * 1024)
            )
            let start = ContinuousClock.now
            do {
                try await WebConfigHTTP.send(huge, to: pair.server, deadline: deadline)
                // If loopback kernel buffers absorbed all 16 MiB instantaneously, also verify
                // an already-expired deadline immediately fails `send` with `.timedOut`.
                try await Task.sleep(for: .milliseconds(200))
                do {
                    try await WebConfigHTTP.send(WebConfigHTTPResponse.empty(status: 204), to: pair.server, deadline: deadline)
                    Issue.record("Expected send with expired shared deadline to time out")
                } catch let error as WebConfigHTTPError {
                    #expect(error == .timedOut)
                }
            } catch let error as WebConfigHTTPError {
                #expect(error == .timedOut)
                #expect(deadline.didTimeOut)
                #expect(ContinuousClock.now - start < .seconds(2))
            }
        }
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

    @Test func activationSucceedsWhenSameProfileMetadataRefreshesDuringReload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let yaml = ValidatedProfileYAML(content: "mixed-port: 7890\n")
        let first = try await store.importYAML(yaml, name: "A")
        let second = try await store.importYAML(yaml, name: "B")
        let settings = SettingsChangeCoordinator(center: NotificationCenter(), availability: { .ready }, refreshLogLevel: {}) {
            // Simulate metadata changing on the active profile while reload is in flight.
            if let current = store.active {
                try await store.updateContent(of: current, validatedYAML: yaml, name: "B (Refreshed)")
            }
        }
        let router = WebConfigRouter(store: store, settings: settings)
        let request = WebConfigHTTPRequest(method: "POST", path: "/api/profiles/\(second.id)/activate",
                                           query: ["token": "test"], headers: [:], body: Data())
        struct Summary: Decodable {
            let id: String
            let name: String
            let isActive: Bool
            let application: String
        }
        let response = await router.respond(to: request, token: "test")
        #expect(response.status == 200)
        let summary = try JSONDecoder().decode(Summary.self, from: response.body)
        #expect(summary.id == second.id.uuidString)
        #expect(summary.name == "B (Refreshed)")
        #expect(summary.isActive)
        #expect(summary.application == "applied")

        // Switching to a DIFFERENT profile mid-reload must still yield 409 Conflict.
        let switchingSettings = SettingsChangeCoordinator(center: NotificationCenter(), availability: { .ready }, refreshLogLevel: {}) {
            try store.select(first)
        }
        let switchingRouter = WebConfigRouter(store: store, settings: switchingSettings)
        let conflict = await switchingRouter.respond(to: request, token: "test")
        #expect(conflict.status == 409)
    }
}
