import Foundation
import Testing
@testable import Library

@Suite struct ICloudBackupTests {
    @Test(arguments: [
        "mode: rule\n'Ca-Passphrase': null", "{mode: rule, module: null}", "surge-mitm: {}",
        "modules: []", "proxies: [", "rules: ['MATCH,MissingPolicy']",
    ])
    func snapshotCreationRequiresCoreValidation(yaml: String) throws {
        let profile = Profile(name: "Profile", fileName: "profile.yaml")
        #expect(throws: ProfileValidationError.self) {
            try ICloudBackupSnapshot.make(
                profiles: [profile], contentsByID: [profile.id: yaml], runtimeSettings: .defaults,
                hostSettings: .defaults, sourceDeviceID: UUID(), appVersion: nil
            )
        }
    }

    @MainActor @Test(arguments: ["'MiTm': null", "rules: ['MATCH,MissingPolicy']", "proxies: ["])
    func invalidLocalProfileCannotReplaceBackup(yaml: String) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let profile = try await fixture.profiles.importYAML("mode: rule", name: "Local")
        let store = fixture.makeStore()
        await store.syncNow()
        let lastSync = try #require(store.lastSyncedAt)
        let cloud = try Data(contentsOf: fixture.cloudURL)
        let state = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        let file = fixture.profileDirectory.appendingPathComponent(profile.fileName)
        try Data(yaml.utf8).write(to: file)

        await store.syncNow()
        if case .error = store.phase {} else { Issue.record("Sync accepted invalid local YAML") }
        #expect(await store.backUpNow() == nil)
        if case .error = store.phase {} else { Issue.record("Manual backup accepted invalid local YAML") }
        #expect(store.lastSyncedAt == lastSync)
        #expect(try Data(contentsOf: fixture.cloudURL) == cloud)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == state)
        #expect(try Data(contentsOf: file) == Data(yaml.utf8))
    }

    @MainActor @Test(arguments: [1, 2])
    func rejectedCloudSnapshotCannotPublishOrReplaceData(version: Int) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mode: direct", name: "Local")
        let store = fixture.makeStore()
        await store.syncNow()
        let lastSync = try #require(store.lastSyncedAt)
        let previous = try #require(store.lastBackup)
        let state = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        let index = fixture.profileDirectory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        let oldIndex = try Data(contentsOf: index)
        let runtime = fixture.runtime.snapshot
        let host = fixture.host.snapshot
        var incoming = try fixture.writeCloudBackup(names: ["First", "Second"])
        incoming.schemaVersion = version
        if version == 2 { incoming.content.profiles[1].yaml = "{mode: rule, 'ScRiPt': null}" }
        let cloud = try ICloudBackupSnapshot.fileEncoder.encode(incoming)
        try cloud.write(to: fixture.cloudURL)

        if version == 1 {
            await #expect(throws: ICloudBackupError.unsupportedVersion(1)) {
                try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
            }
        } else {
            await #expect(throws: ProfileValidationError.self) {
                try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
            }
        }
        await store.refreshStatus()
        if case .error = store.phase {} else { Issue.record("Status accepted rejected backup") }
        await store.syncNow()
        if case .error = store.phase {} else { Issue.record("Sync accepted rejected backup") }
        #expect(await store.backUpNow() == nil)
        if case .error = store.phase {} else { Issue.record("Backup offered to overwrite rejected data") }
        await store.restoreNow()
        if case .error = store.phase {} else { Issue.record("Restore accepted rejected backup") }
        #expect(store.lastBackup == previous)
        #expect(store.lastSyncedAt == lastSync)
        #expect(fixture.runtime.snapshot == runtime)
        #expect(fixture.host.snapshot == host)
        #expect(fixture.profiles.profiles == [local])
        #expect(try await fixture.profiles.readCurrentYAML(of: local) == "mode: direct")
        #expect(try Data(contentsOf: index) == oldIndex)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == state)
        #expect(try Data(contentsOf: fixture.cloudURL) == cloud)
    }

    @MainActor @Test(arguments: ["directory", "index", "yaml"])
    func backupDoesNotFollowProfileLinksOutsideTheCatalog(target: String) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let profile = try await fixture.profiles.importYAML("mode: rule", name: "Local")
        let link = switch target {
        case "directory": fixture.profileDirectory
        case "index": fixture.profileDirectory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        default: fixture.profileDirectory.appendingPathComponent(profile.fileName)
        }
        let external = fixture.root.appendingPathComponent("other")
        let original = target == "directory" ? link.appendingPathComponent(profile.fileName) : link
        let bytes = try Data(contentsOf: original)
        try FileManager.default.moveItem(at: link, to: external)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        let store = fixture.makeStore()
        await store.backUpNow()
        #expect(store.phase == .error(ICloudBackupError.unreadableProfileCatalog.localizedDescription))
        #expect(store.lastSyncedAt == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.cloudURL.path))
        let moved = target == "directory" ? external.appendingPathComponent(profile.fileName) : external
        #expect(try Data(contentsOf: moved) == bytes)
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func interruptedUploadDoesNotCommitAfterWaitingForFileCoordination(cancelTask: Bool, manual: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let profile = try await fixture.profiles.importYAML("mode: rule", name: "Local")
        let store = fixture.makeStore()
        await store.syncNow()
        let baseline = try #require(store.lastSyncedAt)
        let original = try Data(contentsOf: fixture.cloudURL)
        try await fixture.profiles.updateContent(of: profile, yaml: "mode: direct")

        let presenter = PausedWriter(url: fixture.cloudURL)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }
        let upload = Task {
            if manual { await store.backUpNow() } else { await store.syncNow() }
        }
        let paused = await presenter.gate.waitUntilPaused()
        if cancelTask { upload.cancel() } else { store.isEnabled = false }
        await presenter.gate.resume()
        await upload.value

        #expect(paused)
        #expect(store.phase == (cancelTask ? .ready : .disabled))
        #expect(store.lastSyncedAt == baseline)
        #expect(fixture.makeStore().lastSyncedAt == baseline)
        #expect(try Data(contentsOf: fixture.cloudURL) == original)
    }

    @MainActor @Test(arguments: [false, true])
    func cancelledWriterHandsOffQueuedSyncUnlessDisabled(disableSync: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let profile = try await fixture.profiles.importYAML("mode: rule", name: "Local")
        let store = fixture.makeStore()
        await store.syncNow()
        let baseline = try #require(store.lastSyncedAt)
        let original = try Data(contentsOf: fixture.cloudURL)
        try await fixture.profiles.updateContent(of: profile, yaml: "mode: direct")

        let presenter = PausedWriter(url: fixture.cloudURL)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }
        let writer = Task { await store.syncNow() }
        let paused = await presenter.gate.waitUntilPaused()
        writer.cancel()
        if paused {
            fixture.runtime.hideVPNIcon.toggle()
            // Queue the replacement before the cancelled writer can release coordination.
            await store.syncNow()
            #expect(store.isSyncing)
            if disableSync { store.isEnabled = false }
        }
        await presenter.gate.resume()
        await writer.value
        try #require(paused)

        if disableSync {
            #expect(store.phase == .disabled)
            #expect(store.lastSyncedAt == baseline)
            #expect(try Data(contentsOf: fixture.cloudURL) == original)
        } else {
            try #require(await waitUntil { store.lastSyncedAt != baseline && !store.isSyncing })
            #expect(store.phase == .ready)
            let latest = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL))
            #expect(latest.content.profiles.first?.yaml == "mode: direct")
            #expect(latest.content.runtimeSettings.hideVPNIcon == fixture.runtime.hideVPNIcon)
            #expect(fixture.makeStore().lastSyncedAt == store.lastSyncedAt)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func rejectedSnapshotFromReaderOrConcurrentWriterNeverBecomesAConflict(concurrent: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mode: rule", name: "Local")
        let state = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        var rejected = try fixture.writeCloudBackup(names: ["Rejected"])
        rejected.content.profiles[0].yaml = "ca-p12: null"
        let bytes = try ICloudBackupSnapshot.fileEncoder.encode(rejected)
        try bytes.write(to: fixture.cloudURL)
        // Returning nil simulates an absent file that appeared immediately after the read.
        let store = fixture.makeStore(readSnapshot: { _ in concurrent ? nil : rejected })
        #expect(await store.backUpNow() == nil)
        if case .error = store.phase {} else { Issue.record("Rejected snapshot offered for replacement") }
        #expect(store.lastBackup == nil)
        #expect(store.lastSyncedAt == nil)
        #expect(fixture.profiles.profiles == [local])
        #expect(try Data(contentsOf: fixture.cloudURL) == bytes)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == state)
    }

    @MainActor @Test(arguments: [false, true])
    func firstSyncPreservesDifferentCloudBackup(restoreFromCloud: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Default")
        let cloud = try fixture.writeCloudBackup(names: ["Older", "Archive"])
        let store = fixture.makeStore()

        await store.syncNow()

        #expect(store.phase == .conflict)
        #expect(store.lastBackup?.profileCount == 2)
        #expect(store.lastSyncedAt == nil)
        #expect(fixture.profiles.profiles == [local])
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)

        if restoreFromCloud {
            await store.restoreNow()
            #expect(fixture.profiles.profiles == cloud.content.profiles.map(\.profile))
            #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)
        } else {
            let confirmation = try #require(await store.backUpNow())
            #expect(confirmation.backup.id == cloud.id)
            await store.backUpNow(replacing: confirmation)
            let uploaded = try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
            #expect(uploaded?.content.profiles.map(\.profile) == [local])
        }
        #expect(store.phase == .ready)
    }

    @MainActor @Test func automaticSyncPreservesProfileEditedDuringCloudRead() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        let initial = fixture.makeStore()
        await initial.backUpNow()
        try #require(initial.phase == .ready)
        let cloud = try fixture.writeCloudBackup(names: ["Cloud"])
        let gate = SyncGate()
        let store = fixture.makeStore(readSnapshot: { url in
            await gate.pause()
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })

        let editedYAML = "mixed-port: 7891\n"
        try await withPausedSync(store, at: gate) {
            try await fixture.profiles.updateContent(of: local, validatedYAML: .init(content: editedYAML))
        }

        #expect(store.phase == .conflict)
        #expect(fixture.profiles.active?.id == local.id)
        #expect(try String(contentsOf: fixture.profileDirectory.appendingPathComponent(local.fileName), encoding: .utf8) == editedYAML)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)
    }

    @MainActor @Test func automaticSyncPreservesSettingEditedDuringRestoreValidation() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        let initial = fixture.makeStore()
        await initial.backUpNow()
        try #require(initial.phase == .ready)
        let cloud = try fixture.writeCloudBackup(names: ["Cloud"])
        let gate = SyncGate()
        let store = fixture.makeStore(validateRestoreYAML: { yaml in
            await gate.pause()
            _ = try await ProfileStore.validateYAML(yaml)
        })

        try await withPausedSync(store, at: gate) {
            fixture.runtime.hideVPNIcon = true
        }

        #expect(store.phase == .conflict)
        #expect(fixture.runtime.hideVPNIcon)
        #expect(fixture.runtime.activeProfileID == local.id)
        #expect(fixture.profiles.profiles == [local])
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)
    }

    @MainActor @Test(arguments: [false, true])
    func unreadableLocalCatalogPreservesCloudBackup(coldStart: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        let initial = fixture.makeStore()
        await initial.backUpNow()
        try #require(initial.phase == .ready)
        let cloudData = try Data(contentsOf: fixture.cloudURL)
        let stateData = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        try Data("[".utf8).write(to: fixture.profileDirectory.appendingPathComponent(AppConfiguration.profileIndexFileName))
        let profiles = coldStart ? ProfileStore(root: fixture.root, runtime: fixture.runtime) : fixture.profiles
        let store = fixture.makeStore(profiles: profiles)

        await store.syncNow()
        #expect(store.phase == .error(ICloudBackupError.unreadableProfileCatalog.localizedDescription))
        #expect(try Data(contentsOf: fixture.cloudURL) == cloudData)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == stateData)

        #expect(await store.backUpNow() == nil)
        #expect(store.phase == .error(ICloudBackupError.unreadableProfileCatalog.localizedDescription))
        #expect(try Data(contentsOf: fixture.cloudURL) == cloudData)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == stateData)
    }

    @MainActor @Test(arguments: [false, true])
    func automaticUploadPreservesBackupWrittenAfterRead(initialBackup: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        if initialBackup {
            let initial = fixture.makeStore()
            await initial.backUpNow()
            try #require(initial.phase == .ready)
            try await fixture.profiles.updateContent(of: local, validatedYAML: .init(content: "mixed-port: 7891\n"))
        }
        let stateData = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        let gate = SyncGate()
        let store = fixture.makeStore(readSnapshot: { url in
            let snapshot = try await ICloudBackupStore.readSnapshotIfExists(at: url)
            await gate.pause()
            return snapshot
        })
        let other = try SyncFixture(cloudURL: fixture.cloudURL)
        defer { other.cleanUp() }
        _ = try await other.profiles.importYAML(.init(content: "mixed-port: 7900\n"), name: "Other")
        let otherStore = other.makeStore()
        var uploaded: ICloudBackupSnapshot?

        try await withPausedSync(store, at: gate) {
            if let confirmation = await otherStore.backUpNow() {
                await otherStore.backUpNow(replacing: confirmation)
            }
            try #require(otherStore.phase == .ready)
            uploaded = try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
            try #require(uploaded != nil)
        }

        #expect(store.phase == .conflict)
        #expect(store.lastBackup?.id == uploaded?.id)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == uploaded)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == stateData)
    }

    @MainActor @Test func manualBackupConfirmsTheObservedCloudVersion() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        let store = fixture.makeStore()
        await store.backUpNow()
        try #require(store.phase == .ready)
        let other = try fixture.writeCloudBackup(names: ["Other"])

        await store.refreshStatus()
        #expect(store.phase == .ready)
        #expect(store.lastBackup?.id == other.id)
        let confirmation = try #require(await store.backUpNow())
        #expect(confirmation.backup.id == other.id)
        #expect(store.phase == .conflict)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == other)

        let newer = try fixture.writeCloudBackup(names: ["Newer"])
        let updated = try #require(await store.backUpNow(replacing: confirmation))
        #expect(updated.backup.id == newer.id)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == newer)

        #expect(await store.backUpNow(replacing: updated) == nil)
        #expect(store.phase == .ready)
        let uploaded = try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
        #expect(uploaded?.content.profiles.map(\.profile) == [local])
    }

    @MainActor @Test(arguments: [false, true])
    func restoreRollsBackWhenSettingsCannotBeWritten(hostFailure: Bool) async throws {
        var pruned: [LogRetention] = []
        let fixture = try SyncFixture(pruneSavedLogs: { pruned.append($0) })
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        fixture.host.automaticallyUpdatesProfiles = true
        let oldHost = fixture.host.snapshot
        let oldRuntime = fixture.runtime.snapshot
        let store = fixture.makeStore()
        await store.backUpNow()
        try #require(store.phase == .ready)
        let stateData = try Data(contentsOf: URL(fileURLWithPath: fixture.statePath))
        let indexURL = fixture.profileDirectory.appendingPathComponent(AppConfiguration.profileIndexFileName)
        let oldIndex = try Data(contentsOf: indexURL)
        let blockedURL = hostFailure ? fixture.hostURL : fixture.runtimeURL
        let writableURL = hostFailure ? fixture.runtimeURL : fixture.hostURL
        let writableFile = try Data(contentsOf: writableURL)
        let previousFile = try Data(contentsOf: blockedURL)
        try FileManager.default.removeItem(at: blockedURL)
        try FileManager.default.createDirectory(at: blockedURL, withIntermediateDirectories: false)
        var host = HostSettings.defaults
        host.autoConnect.enabled = true
        host.logRetention = .last10
        let cloud = try fixture.writeCloudBackup(names: ["Restored"], host: host)

        await store.restoreNow()

        if case .error = store.phase {} else { Issue.record("Restore should report a settings write error") }
        #expect(fixture.profiles.profiles == [local])
        #expect(fixture.profiles.active?.id == local.id)
        #expect(fixture.runtime.snapshot == oldRuntime)
        #expect(fixture.host.snapshot == oldHost)
        #expect(pruned.isEmpty)
        #expect(try Data(contentsOf: indexURL) == oldIndex)
        #expect(try Data(contentsOf: writableURL) == writableFile)
        #expect(try blockedURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true)
        #expect(try Data(contentsOf: URL(fileURLWithPath: fixture.statePath)) == stateData)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)

        try FileManager.default.removeItem(at: blockedURL)
        try previousFile.write(to: blockedURL)
        #expect(RuntimeSettings.loadSnapshot(at: fixture.runtimeURL.path) == oldRuntime)
        #expect(HostSettingsStore(path: fixture.hostURL.path).snapshot == oldHost)

        await store.restoreNow()
        #expect(store.phase == .ready)
        #expect(RuntimeSettings.loadSnapshot(at: fixture.runtimeURL.path) == cloud.content.runtimeSettings)
        var restoredHost = host
        restoredHost.automaticallyUpdatesProfiles = oldHost.automaticallyUpdatesProfiles
        #expect(HostSettingsStore(path: fixture.hostURL.path).snapshot == restoredHost)
        #expect(pruned == [.last10])
    }

    @MainActor @Test func changingHideVPNIconSchedulesBackupWithoutReload() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.profiles.importYAML(.init(content: "mixed-port: 7890\n"), name: "Local")
        let store = fixture.makeStore()
        store.startAutoSync()
        defer { store.isEnabled = false }
        try #require(await waitUntil { store.lastSyncedAt != nil && !store.isSyncing })
        let initialID = try #require(store.lastBackup?.id)
        let reloads = NotificationCounter()
        let token = NotificationCenter.default.addObserver(forName: AppConfiguration.runtimeSettingsDidChange, object: nil, queue: nil) { _ in
            reloads.record()
        }
        fixture.runtime.hideVPNIcon = true
        NotificationCenter.default.removeObserver(token)
        #expect(reloads.count == 0)

        try #require(await waitUntil { store.lastBackup?.id != initialID && !store.isSyncing })
        let uploaded = try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
        #expect(uploaded?.content.runtimeSettings.hideVPNIcon == true)
    }

    @Test func waitingForSyncGateEndsWhenOperationFinishesEarly() async {
        let gate = SyncGate()
        await gate.resume()
        #expect(await gate.waitUntilPaused() == false)
    }

    @Test func coordinatedReadWaitsForPresentedBackup() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let snapshot = ICloudBackupSnapshot(
            sourceDeviceID: UUID(), appVersion: nil,
            content: .init(runtimeSettings: .defaults, hostSettings: .defaults, profiles: [])
        )
        // The file becomes available when Foundation asks the presenter to save.
        let presenter = PendingBackup(url: url, data: try ICloudBackupSnapshot.fileEncoder.encode(snapshot))
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        let downloaded = try await ICloudBackupStore.readSnapshotIfExists(at: url)
        #expect(downloaded == snapshot)
    }

    @Test func absentBackupAllowsFirstUpload() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let snapshot = try await ICloudBackupStore.readSnapshotIfExists(at: url)
        #expect(snapshot == nil)
    }

    @Test func duplicateProfileIDIsReportedBeforeRestore() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let first = Profile(name: "One", fileName: "one.yaml")
        let second = Profile(id: first.id, name: "Two", fileName: "two.yaml")
        let snapshot = ICloudBackupSnapshot(
            sourceDeviceID: UUID(), appVersion: nil,
            content: .init(runtimeSettings: .defaults, hostSettings: .defaults, profiles: [
                .init(profile: first, yaml: "mode: rule"),
                .init(profile: second, yaml: "mode: direct"),
            ])
        )
        try ICloudBackupSnapshot.fileEncoder.encode(snapshot).write(to: url)

        await #expect(throws: ProfileRestoreError.duplicateProfileID(first.id)) {
            _ = try await ICloudBackupStore.readSnapshotIfExists(at: url)
        }
    }

    @Test func snapshotRoundTripsProfileAndSettings() throws {
        let id = UUID()
        let profile = Profile(
            id: id,
            name: "中文配置",
            fileName: "\(id.uuidString).yaml",
            remoteURL: URL(string: "https://example.com/sub.yaml"),
            lastUpdated: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let runtime = RuntimeSettings.Snapshot(
            activeProfileID: id,
            disableExternalController: true,
            hideVPNIcon: false,
            enableAutoLatencyTest: true,
            logLevel: .debug
        )
        let host = HostSettings(
            autoConnect: AutoConnectConfig(
                enabled: true,
                ssidRules: [SSIDRule(ssid: "Home", action: .connect)],
                cellular: .disconnect,
                fallback: .ignore
            ),
            logRetention: .last50
        )

        let snapshot = try ICloudBackupSnapshot.make(
            profiles: [profile],
            contentsByID: [id: "mixed-port: 7890\n# 中文日志\n"],
            runtimeSettings: runtime,
            hostSettings: host,
            sourceDeviceID: UUID(),
            appVersion: "1.2.3",
            createdAt: Date(timeIntervalSince1970: 1_800_000_100)
        )

        let data = try ICloudBackupSnapshot.fileEncoder.encode(snapshot)
        let decoded = try ICloudBackupSnapshot.decoder.decode(ICloudBackupSnapshot.self, from: data)

        #expect(decoded == snapshot)
        #expect(decoded.content.profiles.first?.yaml.contains("中文日志") == true)
        #expect(decoded.content.runtimeSettings == runtime)
        #expect(decoded.content.hostSettings == host)
    }

    @Test func defaultWebEditorIsOmittedFromEncodedHostSettings() throws {
        let data = try ICloudBackupSnapshot.canonicalEncoder.encode(HostSettings.defaults)
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        // Older builds hashed this exact shape; emitting an extra
        // "webEditor" key would change every backup checksum.
        #expect(object["webEditor"] == nil)
        #expect(object["autoConnect"] != nil)
        #expect(object["logRetention"] != nil)
    }

    @Test func enabledWebEditorIsPersistedInHostSettings() throws {
        let settings = HostSettings(
            autoConnect: .defaults,
            webEditor: WebEditorSettings(isEnabled: true, port: 9_000)
        )
        let data = try ICloudBackupSnapshot.canonicalEncoder.encode(settings)
        let object = try #require(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let webEditor = try #require(object["webEditor"] as? [String: Any])
        #expect(webEditor["isEnabled"] as? Bool == true)
        #expect(webEditor["port"] as? Int == 9_000)
    }

    @Test func checksumIncludesAllRuntimeSettings() throws {
        let content = ICloudBackupContent(runtimeSettings: .defaults, hostSettings: .defaults, profiles: [])
        let baseline = try ICloudBackupSnapshot.checksum(for: content)
        for key in [\RuntimeSettings.Snapshot.disableExternalController, \.hideVPNIcon, \.enableAutoLatencyTest] {
            var updated = content
            updated.runtimeSettings[keyPath: key].toggle()
            #expect(try ICloudBackupSnapshot.checksum(for: updated) != baseline)
        }
    }

    @MainActor @Test func unrecognizedSyncBaselineCannotOverwriteLocalOrCloudEdits() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let profile = try await fixture.profiles.importYAML(
            .init(content: "mode: rule\n"), name: "Subscription", remoteURL: URL(string: "https://example.org")
        )
        await fixture.makeStore().backUpNow()
        let original = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL))
        try Data("""
        {"isEnabled":true,"deviceID":"\(UUID().uuidString)","lastSyncedChecksum":"unrecognized"}
        """.utf8).write(to: URL(fileURLWithPath: fixture.statePath))
        try await fixture.profiles.updateContent(of: profile, validatedYAML: .init(content: "mode: direct\n"))
        let store = fixture.makeStore()
        await store.syncNow()
        #expect(store.phase == .conflict)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == original)
        let local = try #require(fixture.profiles.profiles.first { $0.id == profile.id })
        #expect(try await fixture.profiles.readCurrentYAML(of: local) == "mode: direct\n")
    }

    @MainActor @Test func simultaneousSubscriptionChecksDoNotConflictOrRewriteBackup() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let yaml = "mode: rule\n"
        let profile = try await fixture.profiles.importYAML(
            .init(content: yaml), name: "Subscription", remoteURL: URL(string: "https://example.org")
        )
        let store = fixture.makeStore()
        await store.syncNow()
        var cloud = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL))
        cloud.content.profiles[0].profile.lastUpdated = Date(timeIntervalSince1970: 1_700_000_000)
        try ICloudBackupSnapshot.fileEncoder.encode(cloud).write(to: fixture.cloudURL)
        try await fixture.profiles.updateContent(of: profile, validatedYAML: .init(content: yaml))
        await store.syncNow()
        #expect(store.phase == .ready)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == cloud)
        #expect(fixture.profiles.active?.lastUpdated != cloud.content.profiles.first?.profile.lastUpdated)
        cloud.content.profiles[0].yaml = "mode: global\n"
        try ICloudBackupSnapshot.fileEncoder.encode(cloud).write(to: fixture.cloudURL)
        try await fixture.profiles.updateContent(of: profile, validatedYAML: .init(content: "mode: direct\n"))
        await store.syncNow()
        #expect(store.phase == .conflict)
    }

    @Test func checksumTracksContentOnly() throws {
        let id = UUID()
        let profile = Profile(id: id, name: "Local", fileName: "\(id.uuidString).yaml")
        let content = ICloudBackupContent(
            runtimeSettings: RuntimeSettings.Snapshot.defaults,
            hostSettings: .defaults,
            profiles: [ICloudBackupProfile(profile: profile, yaml: "mixed-port: 7890\n")]
        )
        let sameContent = ICloudBackupContent(
            runtimeSettings: RuntimeSettings.Snapshot.defaults,
            hostSettings: .defaults,
            profiles: [ICloudBackupProfile(profile: profile, yaml: "mixed-port: 7890\n")]
        )
        let changedContent = ICloudBackupContent(
            runtimeSettings: RuntimeSettings.Snapshot.defaults,
            hostSettings: .defaults,
            profiles: [ICloudBackupProfile(profile: profile, yaml: "mixed-port: 7891\n")]
        )

        #expect(try ICloudBackupSnapshot.checksum(for: content) == ICloudBackupSnapshot.checksum(for: sameContent))
        #expect(try ICloudBackupSnapshot.checksum(for: content) != ICloudBackupSnapshot.checksum(for: changedContent))
    }

    @Test func restoreValidationRejectsUnsafeProfileFileName() throws {
        let id = UUID()
        let profile = Profile(id: id, name: "Bad", fileName: "../bad.yaml")

        do {
            _ = try ProfileStore.validatedRestoreProfiles([profile], contentsByID: [id: "mixed-port: 7890\n"])
            Issue.record("Expected path traversal file name to be rejected")
        } catch let error as ProfileRestoreError {
            #expect(error == .invalidFileName("../bad.yaml"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test func restoreValidationRejectsDuplicateProfileFileNames() throws {
        let fileName = "same.yaml"
        let first = Profile(id: UUID(), name: "First", fileName: fileName)
        let second = Profile(id: UUID(), name: "Second", fileName: fileName)

        do {
            _ = try ProfileStore.validatedRestoreProfiles(
                [first, second],
                contentsByID: [
                    first.id: "mixed-port: 7890\n",
                    second.id: "mixed-port: 7891\n",
                ]
            )
            Issue.record("Expected duplicate file names to be rejected")
        } catch let error as ProfileRestoreError {
            #expect(error == .duplicateFileName(fileName))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @MainActor @Test func restoreNowDuringActiveSyncExecutesRestoreWithoutOverwritingCloud() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")
        let initial = fixture.makeStore()
        await initial.syncNow()
        try #require(initial.phase == .ready)
        let originalCloud = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL))

        // Local edits alone would normally push over cloud if reconcile() ran.
        try await fixture.profiles.updateContent(of: local, yaml: "mixed-port: 7899\n")

        let gate = SyncGate()
        var firstRead = true
        let store = fixture.makeStore(readSnapshot: { url in
            if firstRead {
                firstRead = false
                await gate.pause()
            }
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })

        // Start an automatic sync (via startAutoSync) that pauses mid-read.
        store.startAutoSync()
        defer { store.isEnabled = false }
        try #require(await gate.waitUntilPaused())

        // User confirms Restore while the automatic sync is active.
        let restore = Task { await store.restoreNow() }
        await Task.yield()
        await gate.resume()
        await restore.value

        #expect(store.phase == .ready)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == originalCloud)
        let active = try #require(fixture.profiles.active)
        #expect(try await fixture.profiles.readCurrentYAML(of: active) == "mixed-port: 7890\n")
    }

    @MainActor @Test(arguments: [false, true])
    func backUpNowReplacingDuringActiveSyncRunsUploadOrReturnsFreshConfirmation(cloudChangesDuringWait: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")
        let cloud = try fixture.writeCloudBackup(names: ["Cloud"])

        let gate = SyncGate()
        var pauseNextRead = false
        let store = fixture.makeStore(readSnapshot: { url in
            if pauseNextRead {
                pauseNextRead = false
                await gate.pause()
            }
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })

        let confirmation = try #require(await store.backUpNow())
        #expect(confirmation.backup.id == cloud.id)

        pauseNextRead = true
        let activeSync = Task { await store.syncNow() }
        try #require(await gate.waitUntilPaused())

        let manualBackup = Task { await store.backUpNow(replacing: confirmation) }
        await Task.yield()
        var newer: ICloudBackupSnapshot?
        if cloudChangesDuringWait {
            newer = try fixture.writeCloudBackup(names: ["NewerCloud"])
        }
        await gate.resume()
        await activeSync.value
        let result = await manualBackup.value

        if cloudChangesDuringWait {
            // Upload did not run because cloud changed: must NOT return nil.
            let fresh = try #require(result)
            #expect(fresh.backup.id == newer?.id)
            #expect(store.phase == .conflict)
            #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) == newer)
        } else {
            #expect(result == nil)
            #expect(store.phase == .ready)
            let uploaded = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL))
            #expect(uploaded.content.profiles.map(\.profile) == [local])
        }
    }

    @MainActor @Test(arguments: [false, true])
    func disableAndReEnableDuringErrorOrCloudChangePreservesStateAndRunsQueuedSync(reEnable: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")

        let gate = SyncGate()
        var failFirstRead = true
        let store = fixture.makeStore(readSnapshot: { url in
            if failFirstRead {
                failFirstRead = false
                await gate.pause()
                throw CocoaError(.fileReadUnknown)
            }
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })

        let sync = Task { await store.syncNow() }
        try #require(await gate.waitUntilPaused())
        store.isEnabled = false
        if reEnable {
            store.isEnabled = true
            // Give the re-enable Task a chance to queue needsSync = true while the first sync is paused.
            await Task.yield()
        }
        await gate.resume()
        await sync.value

        if reEnable {
            try #require(await waitUntil { !store.isSyncing && store.lastSyncedAt != nil })
            #expect(store.phase == .ready)
            #expect(store.lastError == nil)
            #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) != nil)
        } else {
            #expect(store.phase == .disabled)
            #expect(store.lastError == nil)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func disableAndReEnableDuringCloudBackupChangedPreservesStateAndRunsQueuedSync(reEnable: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")
        let initial = fixture.makeStore()
        await initial.syncNow()
        try #require(initial.phase == .ready)
        try await fixture.profiles.updateContent(of: local, yaml: "mixed-port: 7891\n")

        let gate = SyncGate()
        var pauseFirstRead = true
        let store = fixture.makeStore(readSnapshot: { url in
            let snapshot = try await ICloudBackupStore.readSnapshotIfExists(at: url)
            if pauseFirstRead {
                pauseFirstRead = false
                await gate.pause()
            }
            return snapshot
        })

        let sync = Task { await store.syncNow() }
        try #require(await gate.waitUntilPaused())
        // Change the cloud backup so writeSnapshot throws SyncInterruption.cloudBackupChanged.
        _ = try fixture.writeCloudBackup(names: ["Concurrent"])
        store.isEnabled = false
        if reEnable {
            store.isEnabled = true
            await Task.yield()
        }
        await gate.resume()
        await sync.value

        if reEnable {
            try #require(await waitUntil { !store.isSyncing && store.phase != .syncing })
            // The queued re-enable reconcile ran and detected the real conflict instead of hanging or dropping.
            #expect(store.phase == .conflict)
        } else {
            #expect(store.phase == .disabled)
            #expect(store.lastError == nil)
        }
    }

    @MainActor @Test(arguments: [false, true])
    func cancelledReadHandsOffQueuedSyncWithoutSettingError(useURLError: Bool) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")

        let gate = SyncGate()
        var cancelFirstRead = true
        let store = fixture.makeStore(readSnapshot: { url in
            if cancelFirstRead {
                cancelFirstRead = false
                await gate.pause()
                throw useURLError ? URLError(.cancelled) : CancellationError()
            }
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })

        let first = Task { await store.syncNow() }
        try #require(await gate.waitUntilPaused())
        first.cancel()
        await store.syncNow()
        await gate.resume()
        await first.value

        try #require(await waitUntil { !store.isSyncing && store.lastSyncedAt != nil })
        #expect(store.phase == .ready)
        #expect(store.lastError == nil)
        #expect(try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL) != nil)
    }

    @MainActor @Test(arguments: [
        "file:///etc/passwd",
        "data:text/plain,mode:rule",
        "ftp://example.com/sub.yaml",
        "http:///missing-host",
    ])
    func nonHTTPSubscriptionURLsAreRejectedAcrossBackupDecodeValidationAndRestore(rawURL: String) async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        let local = try await fixture.profiles.importYAML("mode: direct\n", name: "Local")
        let badURL = try #require(URL(string: rawURL))
        let badProfile = Profile(name: "Tampered", fileName: "tampered.yaml", remoteURL: badURL)

        // 1. ICloudBackupSnapshot.make rejects non-HTTP(S) remoteURL.
        #expect(throws: ProfileError.invalidURL) {
            try ICloudBackupSnapshot.make(
                profiles: [badProfile],
                contentsByID: [badProfile.id: "mode: rule\n"],
                runtimeSettings: .defaults,
                hostSettings: .defaults,
                sourceDeviceID: UUID(),
                appVersion: nil
            )
        }

        // 2. Tampered JSON snapshot is rejected on decode and coordinated read.
        let tampered = ICloudBackupSnapshot(
            sourceDeviceID: UUID(),
            appVersion: nil,
            content: .init(
                runtimeSettings: .defaults,
                hostSettings: .defaults,
                profiles: [ICloudBackupProfile(profile: badProfile, yaml: "mode: rule\n")]
            )
        )
        let data = try ICloudBackupSnapshot.fileEncoder.encode(tampered)
        try data.write(to: fixture.cloudURL)

        #expect(throws: ProfileError.invalidURL) {
            _ = try ICloudBackupSnapshot.decoder.decode(ICloudBackupSnapshot.self, from: data)
        }
        await #expect(throws: ProfileError.invalidURL) {
            _ = try await ICloudBackupStore.readSnapshotIfExists(at: fixture.cloudURL)
        }

        // 3. Both disk-backed and in-memory injected snapshots are rejected during restore/sync/status.
        for injected in [false, true] {
            let store = injected
                ? fixture.makeStore(readSnapshot: { _ in tampered })
                : fixture.makeStore()
            await store.refreshStatus()
            if case .error = store.phase {} else { Issue.record("refreshStatus accepted bad remoteURL") }
            await store.restoreNow()
            if case .error = store.phase {} else { Issue.record("restoreNow accepted bad remoteURL") }
            #expect(fixture.profiles.profiles == [local])
        }

        // 4. ProfileStore.replaceAll also rejects non-HTTP(S) remoteURL.
        await #expect(throws: ProfileError.invalidURL) {
            try await fixture.profiles.replaceAll(
                with: [badProfile],
                contentsByID: [badProfile.id: "mode: rule\n"],
                activeProfileID: badProfile.id
            )
        }
        #expect(fixture.profiles.profiles == [local])
    }

    @MainActor @Test func refreshStatusPreservesActiveErrorAndDiscardsInterleavedSyncResults() async throws {
        let fixture = try SyncFixture()
        defer { fixture.cleanUp() }
        _ = try await fixture.profiles.importYAML("mixed-port: 7890\n", name: "Local")
        let cloud = try fixture.writeCloudBackup(names: ["Cloud"])

        // 1. Existing .error phase must not be overwritten with .ready by refreshStatus().
        try Data("[".utf8).write(to: fixture.profileDirectory.appendingPathComponent(AppConfiguration.profileIndexFileName))
        let brokenProfiles = ProfileStore(root: fixture.root, runtime: fixture.runtime)
        let storeWithError = fixture.makeStore(profiles: brokenProfiles)
        await storeWithError.syncNow()
        let expectedError = ICloudBackupError.unreadableProfileCatalog.localizedDescription
        #expect(storeWithError.phase == .error(expectedError))
        #expect(storeWithError.lastError == expectedError)

        await storeWithError.refreshStatus()
        #expect(storeWithError.phase == .error(expectedError))
        #expect(storeWithError.lastError == expectedError)
        #expect(storeWithError.lastBackup?.id == cloud.id)

        // 2. Interleaved failed sync while refreshStatus() is awaiting must not be overwritten.
        let gate = SyncGate()
        var pauseRefresh = true
        let raceStore = fixture.makeStore(profiles: brokenProfiles, readSnapshot: { url in
            if pauseRefresh {
                pauseRefresh = false
                await gate.pause()
            }
            return try await ICloudBackupStore.readSnapshotIfExists(at: url)
        })
        let statusTask = Task { await raceStore.refreshStatus() }
        try #require(await gate.waitUntilPaused())

        await raceStore.syncNow()
        #expect(raceStore.phase == .error(expectedError))
        #expect(raceStore.lastError == expectedError)
        #expect(!raceStore.isSyncing)

        await gate.resume()
        await statusTask.value
        #expect(raceStore.phase == .error(expectedError))
        #expect(raceStore.lastError == expectedError)
    }
}

@MainActor private struct SyncFixture {
    let root: URL
    let runtime: RuntimeSettings
    let profiles: ProfileStore
    let host: HostSettingsStore
    let cloudURL: URL
    let statePath: String
    var profileDirectory: URL { root.appendingPathComponent("Profiles", isDirectory: true) }
    var hostURL: URL { root.appendingPathComponent("host.json") }
    var runtimeURL: URL { root.appendingPathComponent("runtime.json") }

    init(cloudURL: URL? = nil, pruneSavedLogs: @escaping @MainActor (LogRetention) -> Void = { _ in }) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        runtime = RuntimeSettings(path: root.appendingPathComponent("runtime.json").path)
        profiles = ProfileStore(root: root, runtime: runtime)
        host = HostSettingsStore(path: root.appendingPathComponent("host.json").path, pruneSavedLogs: pruneSavedLogs)
        self.cloudURL = cloudURL ?? root.appendingPathComponent("backup.json")
        statePath = root.appendingPathComponent("sync.json").path
        try Data("""
        {"isEnabled": true, "deviceID": "\(UUID().uuidString)"}
        """.utf8).write(to: URL(fileURLWithPath: statePath))
    }

    func makeStore(
        profiles: ProfileStore? = nil,
        readSnapshot: (@MainActor (URL) async throws -> ICloudBackupSnapshot?)? = nil,
        validateRestoreYAML: @escaping @Sendable (String) async throws -> Void = { _ = try await ProfileStore.validateYAML($0) }
    ) -> ICloudBackupStore {
        ICloudBackupStore(
            statePath: statePath, profileDirectory: profileDirectory, profiles: profiles ?? self.profiles,
            runtime: runtime, host: host, backupURL: { cloudURL }, readSnapshot: readSnapshot,
            validateRestoreYAML: validateRestoreYAML
        )
    }

    func writeCloudBackup(names: [String], host: HostSettings = .defaults) throws -> ICloudBackupSnapshot {
        let entries = names.map { name in
            ICloudBackupProfile(profile: Profile(name: name, fileName: "\(name).yaml"), yaml: "mixed-port: 7900\n")
        }
        var runtime = RuntimeSettings.Snapshot.defaults
        runtime.activeProfileID = entries.first?.profile.id
        let snapshot = ICloudBackupSnapshot(
            createdAt: Date(timeIntervalSince1970: 1_700_000_000), sourceDeviceID: UUID(), appVersion: nil,
            content: .init(runtimeSettings: runtime, hostSettings: host, profiles: entries)
        )
        try ICloudBackupSnapshot.fileEncoder.encode(snapshot).write(to: cloudURL)
        return snapshot
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor private func withPausedSync(
    _ store: ICloudBackupStore,
    at gate: SyncGate,
    _ whilePaused: () async throws -> Void
) async throws {
    let sync = Task {
        await store.syncNow()
        await gate.resume()
    }
    do {
        try #require(await gate.waitUntilPaused())
        try await whilePaused()
    } catch {
        sync.cancel()
        await gate.resume()
        await sync.value
        throw error
    }
    await gate.resume()
    await sync.value
}

@MainActor private func waitUntil(_ predicate: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(5)
    while !predicate() {
        guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}

private actor SyncGate {
    private var paused: CheckedContinuation<Void, Never>?
    private var released = false

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            paused = continuation
        }
    }

    func waitUntilPaused() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while paused == nil, !released {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return paused != nil
    }

    func resume() {
        released = true
        paused?.resume()
        paused = nil
    }
}

private final class NotificationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var total = 0

    var count: Int { lock.withLock { total } }

    func record() {
        lock.withLock { total += 1 }
    }
}

private final class PausedWriter: NSObject, NSFilePresenter {
    let gate = SyncGate()
    let presentedItemURL: URL?
    let presentedItemOperationQueue = OperationQueue()

    init(url: URL) { presentedItemURL = url }

    func relinquishPresentedItem(toWriter writer: @escaping @Sendable ((@Sendable () -> Void)?) -> Void) {
        Task { [gate] in
            await gate.pause()
            writer(nil)
        }
    }
}

private final class PendingBackup: NSObject, NSFilePresenter {
    let url: URL
    let data: Data
    var presentedItemURL: URL? { url }
    let presentedItemOperationQueue = OperationQueue()

    init(url: URL, data: Data) {
        self.url = url
        self.data = data
    }

    func savePresentedItemChanges(completionHandler: @escaping @Sendable (Error?) -> Void) {
        do {
            try data.write(to: url, options: .atomic)
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}
