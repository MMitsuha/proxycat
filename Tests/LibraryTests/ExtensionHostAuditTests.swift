import Foundation
import NetworkExtension
import Testing
@testable import Library

@MainActor
@Suite struct ExtensionHostAuditTests {
    private final class MockConnection: NEVPNConnection {
        var systemStatus: NEVPNStatus = .connected
        var onStart: ((MockConnection) -> Void)?
        var onStop: ((MockConnection) -> Void)?
        override var status: NEVPNStatus { systemStatus }

        override func startVPNTunnel(options: [String: NSObject]? = nil) throws {
            onStart?(self)
        }

        override func stopVPNTunnel() {
            onStop?(self)
            systemStatus = .disconnected
        }
    }

    private final class MockManager: NETunnelProviderManager {
        let mockConnection = MockConnection()
        override var connection: NEVPNConnection { mockConnection }
    }

    // MARK: - Item 3: Manual disconnect disables on-demand; manual connect restores it

    @Test func manualDisconnectDisablesOnDemandBeforeStoppingTunnel() async throws {
        let manager = MockManager()
        manager.isEnabled = true
        manager.isOnDemandEnabled = true
        manager.mockConnection.systemStatus = .connected

        var events: [String] = []
        manager.mockConnection.onStop = { _ in
            events.append("stop(onDemand=\(manager.isOnDemandEnabled))")
        }

        let autoConnect = AutoConnectConfig(
            enabled: true,
            ssidRules: [SSIDRule(ssid: "Office", action: .connect)],
            cellular: .connect,
            fallback: .connect
        )
        let profile = ExtensionProfile(
            loadManagers: { [manager] },
            persist: { saved in
                events.append("persist(onDemand=\(saved.isOnDemandEnabled))")
            },
            hasActiveProfile: { true },
            autoConnectConfig: { autoConnect },
            transitionTimeout: .seconds(1)
        )

        try await profile.setControlEnabled(false)
        #expect(!manager.isOnDemandEnabled)
        #expect(events == ["persist(onDemand=false)", "stop(onDemand=false)"])
    }

    @Test func manualDisconnectSkipsPersistWhenOnDemandAlreadyOff() async throws {
        let manager = MockManager()
        manager.isEnabled = true
        manager.isOnDemandEnabled = false
        manager.mockConnection.systemStatus = .connected

        var saves = 0
        var stops = 0
        manager.mockConnection.onStop = { _ in stops += 1 }

        let profile = ExtensionProfile(
            loadManagers: { [manager] },
            persist: { _ in saves += 1 },
            hasActiveProfile: { true },
            autoConnectConfig: { .defaults },
            transitionTimeout: .seconds(1)
        )

        try await profile.setControlEnabled(false)
        #expect(saves == 0)
        #expect(stops == 1)
    }

    @Test func manualConnectRestoresAutoConnectRulesAfterManualDisconnect() async throws {
        let manager = MockManager()
        manager.isEnabled = true
        manager.isOnDemandEnabled = true
        manager.mockConnection.systemStatus = .connected

        var events: [String] = []
        manager.mockConnection.onStop = { _ in
            events.append("stop(onDemand=\(manager.isOnDemandEnabled))")
        }
        manager.mockConnection.onStart = { conn in
            events.append("start(onDemand=\(manager.isOnDemandEnabled),rules=\(manager.onDemandRules?.count ?? 0))")
            conn.systemStatus = .connected
        }

        let autoConnect = AutoConnectConfig(
            enabled: true,
            ssidRules: [SSIDRule(ssid: "Cafe", action: .disconnect)],
            cellular: .connect,
            fallback: .connect
        )
        let profile = ExtensionProfile(
            loadManagers: { [manager] },
            persist: { saved in
                events.append("persist(onDemand=\(saved.isOnDemandEnabled))")
            },
            hasActiveProfile: { true },
            autoConnectConfig: { autoConnect },
            transitionTimeout: .seconds(1)
        )

        // Manual disconnect suspends on-demand before stopping.
        try await profile.setControlEnabled(false)
        #expect(!manager.isOnDemandEnabled)

        // Manual connect restores on-demand and rules before starting.
        try await profile.start()
        #expect(manager.isOnDemandEnabled)
        #expect(manager.onDemandRules?.first is NEOnDemandRuleDisconnect)
        #expect(manager.onDemandRules?.first?.ssidMatch == ["Cafe"])
        #expect(manager.onDemandRules?.last is NEOnDemandRuleConnect)
        #expect(events == [
            "persist(onDemand=false)",
            "stop(onDemand=false)",
            "persist(onDemand=true)",
            "start(onDemand=true,rules=\(manager.onDemandRules?.count ?? 0))",
        ])

        // Disconnecting and reconnecting via Control Center also restores rules.
        try await profile.setControlEnabled(false)
        #expect(!manager.isOnDemandEnabled)
        try await profile.setControlEnabled(true)
        #expect(manager.isOnDemandEnabled)
    }

    @Test func manualConnectSkipsPersistWhenAutoConnectAlreadyMatches() async throws {
        let autoConnect = AutoConnectConfig(
            enabled: true,
            ssidRules: [],
            cellular: .ignore,
            fallback: .connect
        )
        let manager = MockManager()
        manager.isEnabled = true
        manager.mockConnection.systemStatus = .disconnected
        manager.mockConnection.onStart = { $0.systemStatus = .connected }

        var saves = 0
        let profile = ExtensionProfile(
            loadManagers: { [manager] },
            persist: { _ in saves += 1 },
            hasActiveProfile: { true },
            autoConnectConfig: { autoConnect },
            transitionTimeout: .seconds(1)
        )

        try await profile.applyAutoConnect(autoConnect)
        #expect(saves == 1)

        // Rules and isOnDemandEnabled already match; connect should not rewrite preferences.
        try await profile.start()
        #expect(saves == 1)
        #expect(manager.isOnDemandEnabled)
    }

    // MARK: - Item 4: Repeated identical reload errors increment reloadErrorRevision

    @Test func repeatedIdenticalReloadErrorsIncrementRevision() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostStore = HostSettingsStore(
            path: tempDir.appendingPathComponent("host_settings.json").path,
            pruneSavedLogs: { _ in }
        )
        let usageStore = DailyUsageStore(
            loadingFrom: tempDir.appendingPathComponent("daily_usage.json").path
        )
        let profile = ExtensionProfile(loadManagers: { [] }, persist: { _ in })
        let client = CommandClient()
        defer { client.disconnect() }

        var reloadAttempts = 0
        let coordinator = SettingsChangeCoordinator(
            center: NotificationCenter(),
            availability: { .ready },
            refreshLogLevel: {},
            reload: {
                reloadAttempts += 1
                throw ReloadMemoryError()
            }
        )
        let env = ExtensionEnvironment(
            profile: profile,
            commandClient: client,
            settings: coordinator,
            autoConnectStore: hostStore,
            usageStore: usageStore,
            supportsVPN: false,
            installBundledAssets: {},
            seedDefaultProfile: {},
            observeWebEditor: false
        )
        await env.bootstrap()

        #expect(env.reloadError == nil)
        #expect(env.reloadErrorRevision == 0)

        await env.reloadSelection()
        #expect(reloadAttempts == 1)
        #expect(env.reloadError == ReloadMemoryError().localizedDescription)
        #expect(env.reloadErrorRevision == 1)

        // Main window is closed, so reloadError is NOT cleared before retrying.
        await env.reloadSelection()
        #expect(reloadAttempts == 2)
        #expect(env.reloadError == ReloadMemoryError().localizedDescription)
        #expect(env.reloadErrorRevision == 2)

        // Dismissing an alert clears reloadError without bumping reloadErrorRevision.
        env.reloadError = nil
        #expect(env.reloadErrorRevision == 2)

        await env.reloadSelection()
        #expect(reloadAttempts == 3)
        #expect(env.reloadErrorRevision == 3)
    }

    // MARK: - Item 5: ExtensionEnvironment.bootstrap() is strictly idempotent

    @Test func bootstrapIsIdempotentAcrossConcurrentAndRepeatedCalls() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let hostStore = HostSettingsStore(
            path: tempDir.appendingPathComponent("host_settings.json").path,
            pruneSavedLogs: { _ in }
        )
        let usageStore = DailyUsageStore(
            loadingFrom: tempDir.appendingPathComponent("daily_usage.json").path
        )

        let loadEntered = AsyncOneShot()
        let releaseLoad = AsyncOneShot()
        var loadCalls = 0
        let profile = ExtensionProfile(
            loadManagers: {
                loadCalls += 1
                loadEntered.signal()
                await releaseLoad.wait()
                return []
            },
            persist: { _ in }
        )
        let client = CommandClient()
        defer { client.disconnect() }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            var count: Int { lock.withLock { value } }
        }
        let assetInstalls = Counter()
        var defaultProfileSeeds = 0

        let reloadStarted = AsyncOneShot()
        let releaseReload = AsyncOneShot()
        let reloadCancelled = Counter()
        var reloadCompleted = false
        let center = NotificationCenter()
        let coordinator = SettingsChangeCoordinator(
            center: center,
            availability: { .ready },
            refreshLogLevel: {},
            reload: {
                reloadStarted.signal()
                await withTaskCancellationHandler {
                    await releaseReload.wait()
                } onCancel: {
                    reloadCancelled.increment()
                }
                if Task.isCancelled {
                    reloadCancelled.increment()
                    throw CancellationError()
                }
                reloadCompleted = true
            }
        )

        let env = ExtensionEnvironment(
            profile: profile,
            commandClient: client,
            settings: coordinator,
            autoConnectStore: hostStore,
            usageStore: usageStore,
            supportsVPN: true,
            installBundledAssets: { assetInstalls.increment() },
            seedDefaultProfile: { defaultProfileSeeds += 1 },
            observeWebEditor: false
        )

        // Start two concurrent callers; cancelling one must not abort the shared bootstrap.
        let first = Task { await env.bootstrap() }
        let second = Task { await env.bootstrap() }
        await loadEntered.wait()
        first.cancel()
        releaseLoad.signal()
        await first.value
        await second.value

        // A single bootstrap pass loads managers twice: profile.load() + initial autoConnect.applyFromStore().
        #expect(loadCalls == 2)

        // Trigger a reload and call bootstrap() again (simulating closing/reopening the main window).
        center.post(name: ProfileStore.activeContentDidChange, object: nil)
        await reloadStarted.wait()
        await env.bootstrap()
        releaseReload.signal()

        let deadline = ContinuousClock.now + .seconds(2)
        while !reloadCompleted, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(loadCalls == 2)
        #expect(assetInstalls.count == 1)
        #expect(defaultProfileSeeds == 1)
        #expect(reloadCancelled.count == 0)
        #expect(reloadCompleted)
    }

    // MARK: - Item 1 & Item 8: Detached teardown avoids watch deadlock; setup logs before persistence stops

    @Test func detachedApprovalTeardownJoinsWatchWithoutDeadlock() async throws {
        let lifecycle = TunnelLifecycle()
        let watchStarted = AsyncOneShot()
        let finished = AsyncOneShot()

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var watch: Task<Void, Never>?
            private var recorded: [String] = []
            func append(_ event: String) { lock.withLock { recorded.append(event) } }
            var events: [String] { lock.withLock { recorded } }
        }
        let box = Box()

        try await lifecycle.start { session in
            box.watch = Task.detached(priority: .utility) {
                watchStarted.signal()
                guard session.ifActive({}) else { return }
                Task.detached(priority: .utility) {
                    guard session.ifActive({}) else { return }
                    await lifecycle.stop()
                    box.append("cancelledTunnel")
                    finished.signal()
                }
            }
        } cleanup: {
            let watch = box.watch
            box.watch = nil
            watch?.cancel()
            await watch?.value
            box.append("cleanedUp")
        }

        await watchStarted.wait()
        await finished.wait()
        #expect(box.events == ["cleanedUp", "cancelledTunnel"])
    }

    @Test func startFailureLoggedInsideSetupPersistsBeforeLogFileCloses() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        final class PathBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = ""
            func set(_ path: String) { lock.withLock { value = path } }
            func get() -> String { lock.withLock { value } }
        }

        let persistence = ProxyCatLogPersistence(minimumLevel: { .info })
        let lifecycle = TunnelLifecycle()
        let logPath = PathBox()

        struct StartBoom: LocalizedError {
            var errorDescription: String? { "boom during prepare" }
        }

        await #expect(throws: StartBoom.self) {
            try await lifecycle.start { _ in
                logPath.set(try persistence.start(directory: dir))
                do {
                    throw StartBoom()
                } catch {
                    persistence.append(level: .error, category: "PTP", message: "startTunnel failed: \(error.localizedDescription)")
                    throw error
                }
            } cleanup: {
                persistence.stop()
            }
        }

        let contents = try String(contentsOfFile: logPath.get(), encoding: .utf8)
        #expect(contents.contains("startTunnel failed: boom during prepare"))
    }
}
