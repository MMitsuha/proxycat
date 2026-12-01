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

    @Test func legacySettingsLeaveAutomaticUpdatesOff() throws {
        let legacy = Data("""
        {"autoConnect":{"enabled":true,"ssidRules":[],"cellular":1,"fallback":0},"logRetention":50}
        """.utf8)
        var settings = try JSONDecoder().decode(HostSettings.self, from: legacy)
        #expect(!settings.automaticallyUpdatesProfiles)
        #expect(settings.logRetention == .last50)

        settings.automaticallyUpdatesProfiles = true
        let saved = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(HostSettings.self, from: saved).automaticallyUpdatesProfiles)
        #expect(!settings.backupCopy.automaticallyUpdatesProfiles)
    }

    @MainActor @Test func automaticUpdateChoicePersistsAndStillAllowsManualUpdates() async throws {
        URLProtocol.registerClass(SubscriptionProtocol.self)
        defer { URLProtocol.unregisterClass(SubscriptionProtocol.self) }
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
        URLProtocol.registerClass(SubscriptionProtocol.self)
        defer { URLProtocol.unregisterClass(SubscriptionProtocol.self) }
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

    @MainActor @Test func staleSubscriptionCannotOverwriteReassignedYAML() async throws {
        URLProtocol.registerClass(SubscriptionProtocol.self)
        defer { URLProtocol.unregisterClass(SubscriptionProtocol.self) }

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
        URLProtocol.registerClass(SubscriptionProtocol.self)
        defer { URLProtocol.unregisterClass(SubscriptionProtocol.self) }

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
