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
        #expect(profile.requiresActiveProfile)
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
        var stopCalls = 0
        var systemStatus: NEVPNStatus = .connected
        var onStart: (Connected) -> Void = { _ in }
        override var status: NEVPNStatus { systemStatus }

        override func startVPNTunnel(options: [String: NSObject]? = nil) throws {
            startCalls += 1
            onStart(self)
        }

        override func stopVPNTunnel() {
            stopCalls += 1
            systemStatus = .disconnected
        }

        func publishStatus(_ status: NEVPNStatus) {
            systemStatus = status
            NotificationCenter.default.post(name: .NEVPNStatusDidChange, object: self)
        }
    }

    private final class Installed: NETunnelProviderManager {
        let connected = Connected()
        override var connection: NEVPNConnection { connected }
    }

    @MainActor private final class ManagerList {
        var managers: [NETunnelProviderManager]

        init(_ managers: [NETunnelProviderManager]) {
            self.managers = managers
        }
    }

    @Test func controlRefreshesOnFirstLoadAndOnSystemStatusChanges() async throws {
        let manager = Installed()
        let installed = ManagerList([])
        var refreshes = 0
        let profile = ExtensionProfile(loadManagers: { installed.managers }, persist: { _ in },
                                       reloadControl: { refreshes += 1 })

        // A previous session may have left the control showing "on".
        try await profile.load()
        #expect(refreshes == 1)
        installed.managers = [manager]
        try await profile.load()
        #expect(refreshes == 2)
        try await profile.load()
        #expect(refreshes == 2)

        // Simulate a disconnect without a stopTunnel callback from the provider.
        manager.connected.systemStatus = .disconnected
        NotificationCenter.default.post(name: .NEVPNStatusDidChange, object: manager.connected)
        let deadline = ContinuousClock.now + .seconds(1)
        while profile.status != .disconnected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(profile.status == .disconnected)
        #expect(refreshes == 3)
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

    @Test func connectCanRetryAfterSystemStatusNotificationsCoalesce() async throws {
        let manager = Installed()
        manager.isEnabled = true
        manager.connected.systemStatus = .disconnected
        manager.connected.onStart = { connection in
            if connection.startCalls == 1 {
                connection.publishStatus(.connecting)
                connection.publishStatus(.disconnected)
            } else {
                connection.publishStatus(.connected)
            }
        }
        let profile = ExtensionProfile(loadManagers: { [manager] }, persist: { _ in },
                                       transitionTimeout: .milliseconds(20))

        await #expect(throws: ExtensionProfileError.transitionTimedOut) { try await profile.start() }
        #expect(profile.status == .disconnected)
        try await profile.start()
        #expect(profile.isConnected)
        #expect(manager.connected.startCalls == 2)
    }

    @Test(arguments: [NEVPNStatus.connecting, .disconnected])
    func controlCanCancelAStartBeforeTheTunnelConnects(statusAfterStart: NEVPNStatus) async throws {
        let manager = Installed()
        manager.isEnabled = true
        manager.connected.systemStatus = .disconnected
        let (submissions, submitted) = AsyncStream<Void>.makeStream()
        manager.connected.onStart = { connection in
            connection.systemStatus = statusAfterStart
            submitted.yield()
        }
        let profile = ExtensionProfile(loadManagers: { [manager] }, persist: { _ in },
                                       hasActiveProfile: { true }, transitionTimeout: .seconds(1))
        var publications: [NEVPNStatus] = []
        let publish: (NEVPNStatus) -> Void = { publications.append($0) }
        let connect = Task {
            defer { submitted.finish() }
            try await profile.setControlEnabled(true, publishStatus: publish)
        }
        for await _ in submissions { break }
        #expect(profile.requiresActiveProfile)

        try await profile.setControlEnabled(false, publishStatus: publish)
        await #expect(throws: CancellationError.self) { try await connect.value }
        #expect(publications == [.connecting, .disconnecting, .disconnected])
        #expect(manager.connected.startCalls == 1)
        #expect(manager.connected.stopCalls == 1)
        #expect(profile.currentStatus == .disconnected)
        #expect(!profile.requiresActiveProfile)
    }

    @Test func cancellingTheOnlyControlRequestPublishesCurrentSystemStatus() async throws {
        let manager = Installed()
        manager.isEnabled = true
        manager.connected.systemStatus = .disconnected
        let (submissions, submitted) = AsyncStream<Void>.makeStream()
        manager.connected.onStart = { _ in submitted.yield() }
        let profile = ExtensionProfile(loadManagers: { [manager] }, persist: { _ in },
                                       hasActiveProfile: { true }, transitionTimeout: .seconds(1))
        var publications: [NEVPNStatus] = []
        let connect = Task {
            defer { submitted.finish() }
            try await profile.setControlEnabled(true) { publications.append($0) }
        }
        for await _ in submissions { break }
        #expect(publications == [.connecting])

        connect.cancel()
        await #expect(throws: CancellationError.self) { try await connect.value }
        #expect(publications == [.connecting, .disconnected])
        #expect(!profile.requiresActiveProfile)
    }

    @Test func cancellingControlDuringPreferenceLoadPreventsTheConnect() async throws {
        let manager = Installed()
        manager.isEnabled = true
        manager.connected.systemStatus = .disconnected
        let (loads, loadStarted) = AsyncStream<Void>.makeStream()
        let (release, finishLoad) = AsyncStream<Void>.makeStream()
        let profile = ExtensionProfile(loadManagers: {
            loadStarted.yield()
            for await _ in release { break }
            return [manager]
        }, persist: { _ in }, hasActiveProfile: { true })
        var publications: [NEVPNStatus] = []
        let connect = Task {
            defer { loadStarted.finish() }
            try await profile.setControlEnabled(true) { publications.append($0) }
        }
        for await _ in loads { break }

        connect.cancel()
        finishLoad.finish()
        await #expect(throws: CancellationError.self) { try await connect.value }
        #expect(manager.connected.startCalls == 0)
        #expect(publications == [.connecting, .disconnected])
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
        let installed = ManagerList([Installed()])
        let profile = ExtensionProfile(loadManagers: { installed.managers }, persist: { _ in throw Permission.denied })
        try await profile.load()
        #expect(profile.isConnected)
        installed.managers = []
        await #expect(throws: Permission.denied) { try await profile.start() }
        #expect(profile.manager == nil)
        #expect(profile.status == .invalid)
    }

    @Test func systemRemovalNotificationRefreshesDashboardWithoutInstalling() async throws {
        let installed = ManagerList([Installed()])
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { installed.managers }, persist: { _ in saves += 1 })
        try await profile.load()
        installed.managers = []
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
        let installed = ManagerList([Installed()])
        var saves = 0
        let profile = ExtensionProfile(loadManagers: { installed.managers }, persist: { _ in saves += 1 })
        try await profile.load()
        installed.managers = []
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

    @Test func onlyAppliedConfigurationsAdvanceTheRevision() async {
        let session = Session()
        let coordinator = SettingsChangeCoordinator(
            center: NotificationCenter(), availability: { session.availability }, refreshLogLevel: {}
        ) {
            session.reloads += 1
            if session.reloads == 1 { throw ReloadMemoryError() }
        }
        let initial = coordinator.configurationRevision
        #expect(await coordinator.applySelection() == .pending)
        #expect(coordinator.configurationRevision == initial)
        session.availability = .ready
        #expect(await coordinator.applySelection() == .failed)
        #expect(coordinator.configurationRevision == initial)
        #expect(await coordinator.applySelection() == .applied)
        let applied = coordinator.configurationRevision
        #expect(applied != initial)
        // Editing the active profile leaves its selection unchanged.
        #expect(await coordinator.applySelection() == .applied)
        #expect(coordinator.configurationRevision != applied)
    }

    @Test func recordingLevelRefreshesOnConnectAndEditWithoutReloadingProfile() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let settings = RuntimeSettings(path: file.path)
        let session = Session()
        var received: [LogLevel] = []
        let coordinator = SettingsChangeCoordinator(
            center: NotificationCenter(), availability: { session.availability }, settings: settings,
            refreshLogLevel: { received.append(RuntimeSettings(path: file.path).logLevel) },
            reload: { session.reloads += 1 }
        )
        coordinator.start()
        settings.logLevel = .debug
        session.availability = .ready
        for level in [LogLevel.debug, .silent] {
            settings.logLevel = level
            let deadline = ContinuousClock.now + .seconds(2)
            while received.last != level, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(received.last == level)
        }
        #expect(session.reloads == 0)
        withExtendedLifetime(coordinator) {}
    }

    @Test func memoryRefusalDuringReconnectIsReportedWithoutRetry() async throws {
        let session = Session()
        session.availability = .ready
        let center = NotificationCenter()
        let coordinator = SettingsChangeCoordinator(center: center, availability: { session.availability }, refreshLogLevel: {}) {
            session.reloads += 1
            session.availability = .waitingForClient
            throw ReloadMemoryError()
        }
        var messages: [String] = []
        coordinator.onError = { messages.append($0) }
        coordinator.start()
        center.post(name: ProfileStore.activeContentDidChange, object: nil)
        let deadline = ContinuousClock.now + .seconds(1)
        while session.reloads == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(messages == [ReloadMemoryError().localizedDescription])
        session.availability = .ready
        try await Task.sleep(for: .milliseconds(25))
        #expect(session.reloads == 1)
        withExtendedLifetime(coordinator) {}
    }

    @Test func editsWhileCommandClientReconnectsReloadLatestSettingsOnce() async throws {
        let session = Session()
        let center = NotificationCenter()
        let coordinator = SettingsChangeCoordinator(center: center, availability: { session.availability },
                                                   refreshLogLevel: {}, reload: { session.reloads += 1 })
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
