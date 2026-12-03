import Foundation
import NetworkExtension
import Observation
import Testing
@testable import Library

@Suite struct AutoConnectTests {
    @Test func defaultsAreOff() {
        let c = AutoConnectConfig.defaults
        #expect(!c.enabled)
        #expect(c.ssidRules.isEmpty)
        #expect(c.cellular == .ignore)
        #expect(c.fallback == .ignore)
    }

    @Test func settingsCodableRoundTrip() throws {
        let original = HostSettings(
            autoConnect: AutoConnectConfig(
                enabled: true,
                ssidRules: [
                    SSIDRule(ssid: "Home", action: .connect),
                    SSIDRule(ssid: "Office", action: .disconnect),
                ],
                cellular: .connect,
                fallback: .ignore
            )
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(HostSettings.self, from: data)
        #expect(decoded == original)
    }

    @Test func actionRawValuesMatchPersistedSchema() {
        // Persisted JSON keys depend on raw Int values — bumping these
        // would silently invalidate every user's stored host_settings.json.
        #expect(AutoConnectAction.ignore.rawValue == 0)
        #expect(AutoConnectAction.connect.rawValue == 1)
        #expect(AutoConnectAction.disconnect.rawValue == 2)
    }

    @Test func ssidRuleHasUniqueID() {
        let a = SSIDRule(ssid: "Home", action: .connect)
        let b = SSIDRule(ssid: "Home", action: .connect)
        #expect(a.id != b.id, "Each SSIDRule must mint its own UUID so List/ForEach can distinguish duplicate-name rules")
    }

    @Test func hostSettingsDecodesPreLogRetentionJSON() throws {
        // Old host_settings.json files predate logRetention. Decoding
        // must succeed and default the new field to .keepAll, instead
        // of throwing and forcing HostSettingsStore to fall back to
        // .defaults — which would wipe the user's autoConnect config.
        let legacy = """
        {
          "autoConnect": {
            "enabled": true,
            "ssidRules": [],
            "cellular": 1,
            "fallback": 0
          }
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(HostSettings.self, from: legacy)
        #expect(decoded.autoConnect.enabled)
        #expect(decoded.autoConnect.cellular == .connect)
        #expect(decoded.logRetention == .keepAll)
    }

    @Test func logRetentionRawValuesMatchPersistedSchema() {
        // Persisted as Int — bumping these silently invalidates every
        // user's stored selection.
        #expect(LogRetention.keepAll.rawValue == 0)
        #expect(LogRetention.last10.rawValue == 10)
        #expect(LogRetention.last50.rawValue == 50)
        #expect(LogRetention.last100.rawValue == 100)
    }
}

@MainActor
@Suite struct TunnelInstallationTests {
    private enum Permission: Error { case denied }

    @Test func loadingOnFirstLaunchDoesNotInstallTheVPNConfiguration() async throws {
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { [] }, persist: { _ in saves += 1 })
        try await profile.load()
        #expect(saves == 0)
        #expect(profile.manager == nil)
        #expect(profile.status == .invalid)
    }

    @Test func controlCannotInstallVPNInBackground() async throws {
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { [] }, persist: { _ in saves += 1 })
        await #expect(throws: ExtensionProfileError.setupRequired) {
            try await profile.setControlEnabled(true)
        }
        try await profile.setControlEnabled(false)
        #expect(saves == 0)
    }

    @Test func connectRetriesPermissionAfterDenial() async {
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { [] }, persist: { _ in
            saves += 1
            throw Permission.denied
        })
        for _ in 0..<2 {
            await #expect(throws: Permission.denied) { try await profile.start() }
        }
        #expect(saves == 2)
        #expect(profile.manager == nil)
    }

    @Test func restoredOrEditedRulesWaitForFirstConnect() async throws {
        var saves = 0
        var config = AutoConnectConfig.defaults
        config.enabled = true
        let profile = ExtensionProfile(loadManagers: { [] }, persist: { _ in saves += 1 })
        try await profile.applyAutoConnect(config)
        #expect(saves == 0)
        #expect(profile.manager == nil)
    }

    @Test func enablingAutoConnectUpdatesAndEnablesAnInstalledManager() async throws {
        let existing = NETunnelProviderManager()
        existing.isEnabled = false
        var saves = 0
        var config = AutoConnectConfig.defaults
        config.enabled = true
        #if os(macOS)
        config.fallback = .connect
        #else
        config.cellular = .connect
        #endif
        let profile = ExtensionProfile(loadManagers: { [existing] }, persist: { _ in saves += 1 })
        try await profile.applyAutoConnect(config)
        #expect(saves == 1)
        #expect(existing.isEnabled)
        #expect(existing.isOnDemandEnabled)
        #expect(existing.onDemandRules?.first is NEOnDemandRuleConnect)
    }

    @Test func ruleEditWhileFirstConnectAwaitsApprovalReachesNewManager() async throws {
        var installed: NETunnelProviderManager?
        var saves = 0
        let (entered, signalEntry) = AsyncStream<Void>.makeStream()
        let (release, signalRelease) = AsyncStream<Void>.makeStream()
        let profile = ExtensionProfile(loadManagers: { installed.map { [$0] } ?? [] }, persist: { manager in
            if installed == nil {
                signalEntry.yield()
                for await _ in release { break }
                installed = manager
            }
            saves += 1
        })
        let connect = Task { try await profile.start() }
        for await _ in entered { break }
        var config = AutoConnectConfig.defaults
        config.enabled = true
        #if os(macOS)
        config.fallback = .connect
        #else
        config.cellular = .connect
        #endif
        let edit = Task { try await profile.applyAutoConnect(config) }
        signalRelease.finish()
        // The unregistered simulator manager can reject the tunnel start.
        _ = await connect.result
        try await edit.value
        #expect(saves == 2)
        #expect(installed?.isOnDemandEnabled == true)
        #expect(installed?.onDemandRules?.first is NEOnDemandRuleConnect)
    }
}

@MainActor
@Suite struct VPNLifecycleTests {
    private final class Connected: NEVPNConnection {
        var startCalls = 0
        override var status: NEVPNStatus { .connected }

        override func startVPNTunnel(options: [String: NSObject]? = nil) throws {
            startCalls += 1
        }
    }

    private final class Installed: NETunnelProviderManager {
        let connected = Connected()
        override var connection: NEVPNConnection { connected }
    }

    @Test func statusChangeDuringObserverStartupConnectsCommandClient() async throws {
        let installed = Installed()
        var coordinator: VPNLifecycleCoordinator?
        let profile = ExtensionProfile(loadManagers: {
            coordinator?.start()
            return [installed]
        }, persist: { _ in })
        let client = CommandClient()
        defer { client.disconnect() }
        coordinator = VPNLifecycleCoordinator(profile: profile, commandClient: client)
        try await profile.load()
        let deadline = ContinuousClock.now + .seconds(1)
        while client.connectionState == .disconnected, client.lastDisconnectMessage == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(client.connectionState != .disconnected || client.lastDisconnectMessage != nil)
        coordinator = nil
    }

    @Test func startRecognizesAnAlreadyRunningSystemTunnel() async throws {
        let installed = Installed()
        installed.isEnabled = true
        let profile = ExtensionProfile(loadManagers: { [installed] }, persist: { _ in })
        try await profile.start()
        #expect(profile.isConnected)
        #expect(installed.connected.startCalls == 0)
    }

    @Test func stalePreferencesAreReloadedOnceBeforeRetryingASave() async throws {
        let old = NETunnelProviderManager()
        let replacement = NETunnelProviderManager()
        var loads = 0
        var saves = 0
        let profile = ExtensionProfile(loadManagers: {
            loads += 1
            return [loads == 1 ? old : replacement]
        }, persist: { manager in
            saves += 1
            if manager === old { throw NEVPNError(.configurationStale) }
        })
        try await profile.applyAutoConnect(.defaults)
        #expect(loads == 2)
        #expect(saves == 2)
        #expect(profile.manager === replacement)
    }

    @Test func deletingAnInstalledManagerClearsStatusEvenIfReinstallFails() async throws {
        enum Permission: Error { case denied }
        var installed: [NETunnelProviderManager] = [Installed()]
        let profile = ExtensionProfile(loadManagers: { installed }, persist: { _ in throw Permission.denied })
        try await profile.load()
        #expect(profile.isConnected)
        installed = []
        await #expect(throws: Permission.denied) { try await profile.start() }
        #expect(profile.manager == nil)
        #expect(profile.status == .invalid)
    }

    @Test func systemRemovalNotificationRefreshesDashboardWithoutInstalling() async throws {
        var installed: [NETunnelProviderManager] = [Installed()]
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { installed }, persist: { _ in saves += 1 })
        try await profile.load()
        installed = []
        NotificationCenter.default.post(name: .NEVPNConfigurationChange, object: profile.manager)
        let deadline = ContinuousClock.now + .seconds(1)
        while profile.manager != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(profile.manager == nil)
        #expect(profile.status == .invalid)
        #expect(saves == 0)
    }

    @Test func syncAfterSystemRemovalDropsTheOldConnection() async throws {
        var installed: [NETunnelProviderManager] = [Installed()]
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { installed }, persist: { _ in saves += 1 })
        try await profile.load()
        installed = []
        try await profile.applyAutoConnect(.defaults)
        #expect(profile.manager == nil)
        #expect(profile.status == .invalid)
        #expect(saves == 0)
    }
}

@MainActor
@Suite struct SettingsReloadTests {
    @Observable final class Session {
        var availability = SettingsChangeCoordinator.Availability.waitingForClient
        var reloads = 0
    }

    @Test func editsWhileCommandClientReconnectsReloadLatestSettingsOnce() async throws {
        let session = Session()
        let center = NotificationCenter()
        let coordinator = SettingsChangeCoordinator(center: center, availability: { session.availability },
                                                   reload: { session.reloads += 1 })
        coordinator.start()
        center.post(name: ProfileStore.activeContentDidChange, object: nil)
        center.post(name: AppConfiguration.runtimeSettingsDidChange, object: nil)
        try await Task.sleep(for: .milliseconds(25))
        #expect(session.reloads == 0)
        session.availability = .ready
        let deadline = ContinuousClock.now + .seconds(1)
        while session.reloads == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(session.reloads == 1)
        withExtendedLifetime(coordinator) {}
    }
}

@MainActor
@Suite struct TunnelRecoveryTests {
    private final class Connection: NEVPNConnection {
        var reportedStatus: NEVPNStatus = .disconnected
        var starts: [[String: NSObject]] = []
        override var status: NEVPNStatus { reportedStatus }

        override func startVPNTunnel(options: [String: NSObject]? = nil) throws {
            starts.append(options ?? [:])
        }

        override func stopVPNTunnel() {}
    }

    private final class Manager: NETunnelProviderManager {
        let tunnel = Connection()
        override var connection: NEVPNConnection { tunnel }
    }

    private let manager: Manager
    private let marker: TunnelRecoveryMarker
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    init() {
        marker = TunnelRecoveryMarker(url: url)
        manager = Manager()
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = AppConfiguration.extensionBundleID
        manager.protocolConfiguration = proto
        manager.isEnabled = true
    }

    private static var pluginFailed: NSError {
        NSError(domain: NEVPNConnectionErrorDomain, code: NEVPNConnectionError.pluginFailed.rawValue)
    }

    private func makeProfile(
        error: @escaping @MainActor (NEVPNConnection) async -> NSError? = { _ in Self.pluginFailed }
    ) -> ExtensionProfile {
        ExtensionProfile(
            loadManagers: { [manager] in [manager] },
            persist: { _ in Issue.record("Recovery attempted to change VPN preferences") },
            recoveryMarker: marker,
            lastDisconnectError: error
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    @Test(arguments: [true, false])
    func pluginFailureRecoversOnceOnNotificationOrForegroundLoad(useNotification: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try marker.arm()
        let profile = makeProfile()
        if useNotification {
            manager.tunnel.reportedStatus = .connected
            try await profile.load()
            manager.tunnel.reportedStatus = .disconnected
            NotificationCenter.default.post(name: .NEVPNStatusDidChange, object: manager.tunnel)
        } else {
            // The tunnel died while the host was suspended.
            try await profile.load()
        }
        try await waitUntil { !manager.tunnel.starts.isEmpty }
        #expect(manager.tunnel.starts.first?[TunnelRecoveryMarker.restartOption] != nil)
        #expect(marker.session == nil)
        try await profile.load()
        #expect(manager.tunnel.starts.count == 1)
    }

    @Test(arguments: [nil, NEVPNConnectionErrorDomain, "provider.error"] as [String?])
    func cleanDisconnectsAndOtherErrorsStayDisconnected(domain: String?) async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try marker.arm()
        var fetched = false
        let profile = makeProfile { _ in
            fetched = true
            guard let domain else { return nil }
            let code = domain == NEVPNConnectionErrorDomain
                ? NEVPNConnectionError.noNetworkAvailable.rawValue : NEVPNConnectionError.pluginFailed.rawValue
            return NSError(domain: domain, code: code)
        }
        try await profile.load()
        try await waitUntil { fetched }
        #expect(manager.tunnel.starts.isEmpty)
    }

    @Test(arguments: [false, true])
    func respectsDisabledAndOnDemandConfigurations(onDemand: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try marker.arm()
        manager.isEnabled = onDemand
        manager.isOnDemandEnabled = onDemand
        let profile = makeProfile()
        try await profile.load()
        #expect(manager.tunnel.starts.isEmpty)
        #expect(manager.isEnabled == onDemand)
        #expect(manager.isOnDemandEnabled == onDemand)
    }

    @Test func stopDuringDisconnectErrorLookupCancelsRecovery() async throws {
        defer { try? FileManager.default.removeItem(at: url) }
        try marker.arm()
        var fetching = false
        let (release, signal) = AsyncStream<Void>.makeStream()
        defer { signal.finish() }
        let profile = makeProfile { _ in
            fetching = true
            for await _ in release { break }
            return Self.pluginFailed
        }
        let load = Task { try await profile.load() }
        try await waitUntil { fetching }
        profile.stop()
        signal.finish()
        try await load.value
        try await profile.load()
        #expect(marker.session == nil)
        #expect(manager.tunnel.starts.isEmpty)
    }
}
