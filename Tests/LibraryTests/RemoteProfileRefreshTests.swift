import Foundation
import Testing
@testable import Library

@Suite(.serialized) struct RemoteProfileRefreshTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    @MainActor private func makeStore() -> ProfileStore {
        ProfileStore(root: root, runtime: RuntimeSettings(path: root.appendingPathComponent("runtime.json").path))
    }

    private func fileURL(for profile: Profile) -> URL {
        root.appendingPathComponent("Profiles").appendingPathComponent(profile.fileName)
    }

    @Test func automaticUpdatesDefaultOffAndStayExcludedFromBackup() throws {
        var settings = HostSettings(autoConnect: .defaults, logRetention: .last50)
        #expect(!settings.automaticallyUpdatesProfiles)
        #expect(settings.logRetention == .last50)

        settings.automaticallyUpdatesProfiles = true
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(HostSettings.self, from: saved).automaticallyUpdatesProfiles)
        #expect(!settings.backupCopy.automaticallyUpdatesProfiles)
    }

    @MainActor @Test func automaticUpdateChoicePersistsAndStillAllowsManualUpdates() async throws {
        RemoteProfileFetcher.registerProtocolClass(SubscriptionProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(SubscriptionProtocol.self) }
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let url = try #require(URL(string: "https://refresh-test.invalid/subscription"))
        let profile = try await store.importRemote(from: url, name: "Subscription", automaticallyUpdates: false)
        store.reload()
        #expect(store.active?.automaticallyUpdates == false)

        try await store.refreshRemote(profile)
        #expect(store.active?.automaticallyUpdates == false)
        try store.setAutomaticUpdates(true, for: profile)
        store.reload()
        #expect(store.active?.automaticallyUpdates == true)
    }

    @MainActor @Test func automaticUpdatesRefreshOnlyEligibleProfilesAndContinueAfterFailure() async throws {
        RemoteProfileFetcher.registerProtocolClass(SubscriptionProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(SubscriptionProtocol.self) }
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let url = try #require(URL(string: "https://refresh-test.invalid/subscription"))
        let badURL = url.appendingPathComponent("unavailable")
        let now = Date.now
        let originalYAML = "mixed-port: 7891\n"
        let failed = Profile(name: "Unavailable", fileName: "unavailable.yaml", remoteURL: badURL)
        let legacy = Profile(name: "Legacy", fileName: "legacy.yaml", remoteURL: url)
        let due = Profile(
            name: "Due", fileName: "due.yaml", remoteURL: url,
            lastUpdated: now.addingTimeInterval(-86_400)
        )
        let recent = Profile(name: "Recent", fileName: "recent.yaml", remoteURL: url, lastUpdated: now)
        let disabled = Profile(name: "Disabled", fileName: "disabled.yaml", remoteURL: url, automaticallyUpdates: false)
        let local = Profile(name: "Local", fileName: "local.yaml")
        let profiles = [failed, legacy, due, recent, disabled, local]
        let contents = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, originalYAML) })
        try await store.replaceAll(with: profiles, contentsByID: contents, activeProfileID: due.id)
        store.reload()

        await store.refreshDueRemoteProfiles(at: now)

        for profile in [legacy, due] {
            #expect(try String(contentsOf: fileURL(for: profile), encoding: .utf8) == SubscriptionProtocol.yaml)
        }
        for profile in [failed, recent, disabled, local] {
            #expect(try String(contentsOf: fileURL(for: profile), encoding: .utf8) == originalYAML)
            #expect(store.profiles.first { $0.id == profile.id }?.lastUpdated == profile.lastUpdated)
        }
    }

    @MainActor @Test func refreshRemoteProfilesReportsCountsFirstErrorAndRespectsPredicate() async throws {
        RemoteProfileFetcher.registerProtocolClass(SubscriptionProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(SubscriptionProtocol.self) }
        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let url = try #require(URL(string: "https://refresh-test.invalid/subscription"))
        let badURL = url.appendingPathComponent("unavailable")
        let originalYAML = "mixed-port: 7891\n"
        let okA = Profile(name: "A", fileName: "a.yaml", remoteURL: url)
        let bad = Profile(name: "Bad", fileName: "bad.yaml", remoteURL: badURL)
        let okB = Profile(name: "B", fileName: "b.yaml", remoteURL: url, automaticallyUpdates: false)
        let local = Profile(name: "Local", fileName: "local.yaml")
        let profiles = [okA, bad, okB, local]
        let contents = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, originalYAML) })
        try await store.replaceAll(with: profiles, contentsByID: contents, activeProfileID: okA.id)

        let filtered = await store.refreshRemoteProfiles { $0.name == "A" }
        #expect(filtered == ProfileStore.RemoteRefreshResult(updated: 1, failed: 0, firstError: nil))
        #expect(try String(contentsOf: fileURL(for: okA), encoding: .utf8) == SubscriptionProtocol.yaml)
        #expect(try String(contentsOf: fileURL(for: okB), encoding: .utf8) == originalYAML)

        let all = await store.refreshRemoteProfiles()
        #expect(all.updated == 2)
        #expect(all.failed == 1)
        #expect(all.firstError == ProfileError.httpStatus(503).localizedDescription)
        #expect(try String(contentsOf: fileURL(for: okB), encoding: .utf8) == SubscriptionProtocol.yaml)
        #expect(try String(contentsOf: fileURL(for: local), encoding: .utf8) == originalYAML)
    }

    @MainActor @Test func staleSubscriptionCannotOverwriteReassignedYAML() async throws {
        RemoteProfileFetcher.registerProtocolClass(SubscriptionProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(SubscriptionProtocol.self) }

        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let url = try #require(URL(string: "https://refresh-test.invalid/subscription"))
        let original = try await store.importYAML("mixed-port: 7891\n", name: "Subscription", remoteURL: url)
        let otherContent = "mixed-port: 7892\n"
        let other = try await store.importYAML(otherContent, name: "Other")

        // A restore can reuse a profile UUID and assign its previous filename to another entry.
        var stale = original
        stale.fileName = other.fileName
        do {
            try await store.refreshRemote(stale)
            Issue.record("A stale subscription was accepted")
        } catch is CancellationError {}
        let saved = try String(contentsOf: fileURL(for: other), encoding: .utf8)
        #expect(saved == otherContent)
        let current = store.profiles.first { $0.id == original.id }
        #expect(current?.lastUpdated == original.lastUpdated)
    }

    @MainActor @Test func unchangedDownloadRecordsCheckWithoutRewritingOrReloading() async throws {
        RemoteProfileFetcher.registerProtocolClass(SubscriptionProtocol.self)
        defer { RemoteProfileFetcher.unregisterProtocolClass(SubscriptionProtocol.self) }

        defer { try? FileManager.default.removeItem(at: root) }
        let store = makeStore()
        let url = try #require(URL(string: "https://refresh-test.invalid/subscription"))
        let profile = try await store.importYAML("mixed-port: 7891\n", name: "Refresh test", remoteURL: url)

        // The same observer must see a real content change and stay silent on the next refresh.
        try await confirmation(expectedCount: 1) { reloaded in
            let observer = NotificationCenter.default.addObserver(
                forName: ProfileStore.activeContentDidChange, object: nil, queue: nil
            ) { notification in
                if notification.object as? ProfileStore === store { reloaded() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }

            try await store.refreshRemote(profile)
            let saved = try String(contentsOf: fileURL(for: profile), encoding: .utf8)
            #expect(saved == SubscriptionProtocol.yaml)
            let firstCheck = try #require(store.active?.lastUpdated)
            let file = fileURL(for: profile)
            let oldDate = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: file.path)

            try await store.refreshRemote(profile)
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            #expect(attributes[.modificationDate] as? Date == oldDate)
            store.reload()
            let lastCheck = try #require(store.active?.lastUpdated)
            #expect(lastCheck > firstCheck)
        }
    }

    @Test(arguments: [
        "file:///etc/hosts",
        "data:text/plain,mixed-port%3A%207890",
        "ftp://example.invalid/profile.yaml",
        "https:///missing-host",
    ])
    func rejectsDisallowedSchemesAndHostlessURLs(_ raw: String) async throws {
        let url = try #require(URL(string: raw))
        do {
            _ = try await RemoteProfileFetcher.download(url)
            Issue.record("Expected \(raw) to be rejected")
        } catch ProfileError.invalidURL {}
    }

    @Test func rejectsNonHTTPURLResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeralNoStorage(requestTimeout: 5)
        configuration.protocolClasses = [HardeningProtocol.self]
        let url = try #require(URL(string: "https://hardening-test.invalid/non-http"))
        do {
            _ = try await RemoteProfileFetcher.download(url, configuration: configuration)
            Issue.record("Expected non-HTTPURLResponse to fail")
        } catch let error as URLError {
            #expect(error.code == .badServerResponse)
        }
    }

    @Test func enforcesResponseByteCapForDeclaredAndStreamedBodies() async throws {
        let configuration = URLSessionConfiguration.ephemeralNoStorage(requestTimeout: 5)
        configuration.protocolClasses = [HardeningProtocol.self]

        let exactURL = try #require(URL(string: "https://hardening-test.invalid/exact-16"))
        let exact = try await RemoteProfileFetcher.download(exactURL, maxBytes: 16, configuration: configuration)
        #expect(exact.yaml.utf8.count == 16)

        for path in ["declared-too-large", "streamed-too-large"] {
            let url = try #require(URL(string: "https://hardening-test.invalid/\(path)"))
            do {
                _ = try await RemoteProfileFetcher.download(url, maxBytes: 16, configuration: configuration)
                Issue.record("Expected \(path) to fail byte cap")
            } catch let error as URLError {
                #expect(error.code == .dataLengthExceedsMaximum)
            }
        }
    }

    @Test func allowsSafeRedirectsAndRejectsDowngradesAndNonHTTPTargets() async throws {
        let configuration = URLSessionConfiguration.ephemeralNoStorage(requestTimeout: 5)
        configuration.protocolClasses = [HardeningProtocol.self]

        // HTTPS -> HTTPS is allowed.
        let httpsToHTTPS = try #require(URL(string: "https://hardening-test.invalid/redirect-https"))
        let ok = try await RemoteProfileFetcher.download(httpsToHTTPS, configuration: configuration)
        #expect(ok.yaml == SubscriptionProtocol.yaml)

        // HTTP -> HTTPS upgrade is allowed.
        let httpToHTTPS = try #require(URL(string: "http://hardening-test.invalid/redirect-https"))
        let upgraded = try await RemoteProfileFetcher.download(httpToHTTPS, configuration: configuration)
        #expect(upgraded.yaml == SubscriptionProtocol.yaml)

        // HTTPS -> HTTP downgrade must be rejected without contacting the HTTP target.
        HardeningProtocol.resetForbiddenHit()
        let downgrade = try #require(URL(string: "https://hardening-test.invalid/redirect-http"))
        do {
            _ = try await RemoteProfileFetcher.download(downgrade, configuration: configuration)
            Issue.record("Expected HTTPS->HTTP downgrade to fail")
        } catch ProfileError.invalidURL {}
        #expect(!HardeningProtocol.sawForbiddenTarget)

        // HTTP -> HTTPS -> HTTP chained downgrade must also be rejected.
        HardeningProtocol.resetForbiddenHit()
        let chained = try #require(URL(string: "http://hardening-test.invalid/redirect-chain-downgrade"))
        do {
            _ = try await RemoteProfileFetcher.download(chained, configuration: configuration)
            Issue.record("Expected chained HTTPS->HTTP downgrade to fail")
        } catch ProfileError.invalidURL {}
        #expect(!HardeningProtocol.sawForbiddenTarget)

        // Redirect to file:// must be rejected.
        let toFile = try #require(URL(string: "https://hardening-test.invalid/redirect-file"))
        do {
            _ = try await RemoteProfileFetcher.download(toFile, configuration: configuration)
            Issue.record("Expected file:// redirect to fail")
        } catch ProfileError.invalidURL {}
    }
}

private final class SubscriptionProtocol: URLProtocol {
    static let yaml = "mixed-port: 7890\n"

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "refresh-test.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let statusCode = url.lastPathComponent == "unavailable" ? 503 : 200
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.yaml.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class HardeningProtocol: URLProtocol {
    private static let lock = NSLock()
    private nonisolated(unsafe) static var forbiddenHit = false

    static var sawForbiddenTarget: Bool {
        lock.withLock { forbiddenHit }
    }

    static func resetForbiddenHit() {
        lock.withLock { forbiddenHit = false }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "hardening-test.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        switch url.path {
        case "/non-http":
            let response = URLResponse(
                url: url,
                mimeType: "text/plain",
                expectedContentLength: 10,
                textEncodingName: "utf-8"
            )
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("mixed-port: 7890\n".utf8))
            client?.urlProtocolDidFinishLoading(self)

        case "/exact-16":
            let payload = Data(repeating: UInt8(ascii: "a"), count: 16)
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "16"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: payload)
            client?.urlProtocolDidFinishLoading(self)

        case "/declared-too-large":
            let response = HTTPURLResponse(
                url: url,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Length": "1024"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: UInt8(ascii: "a"), count: 32))
            client?.urlProtocolDidFinishLoading(self)

        case "/streamed-too-large":
            // No Content-Length header so expectedContentLength is unknown (-1) and
            // the streaming loop must enforce the cap incrementally.
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(repeating: UInt8(ascii: "b"), count: 10))
            client?.urlProtocol(self, didLoad: Data(repeating: UInt8(ascii: "c"), count: 10))
            client?.urlProtocolDidFinishLoading(self)

        case "/redirect-https":
            let target = URL(string: "https://hardening-test.invalid/final")!
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)

        case "/redirect-http":
            let target = URL(string: "http://hardening-test.invalid/forbidden")!
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)

        case "/redirect-chain-downgrade":
            let target = URL(string: "https://hardening-test.invalid/redirect-http")!
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)

        case "/redirect-file":
            let target = URL(string: "file:///etc/hosts")!
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)

        case "/forbidden":
            Self.lock.withLock { Self.forbiddenHit = true }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(SubscriptionProtocol.yaml.utf8))
            client?.urlProtocolDidFinishLoading(self)

        default:
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(SubscriptionProtocol.yaml.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}
