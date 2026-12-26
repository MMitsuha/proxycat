import Foundation
import Testing
@testable import Library

@Suite(.serialized)
struct BackupLogsTrafficStateE2ETests {
    private let fm = FileManager.default

    private func makeTempDirectory(_ label: String) throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("proxycat-\(label)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return true
    }

    @MainActor
    @Test func iCloudBackupArchiveAndRestoreRoundTripAcrossFreshDevicesE2E() async throws {
        let workspace = try makeTempDirectory("backup-e2e")
        defer { try? fm.removeItem(at: workspace) }

        let cloudBackupFile = workspace.appendingPathComponent("cloud/profile-settings-backup.json")
        try fm.createDirectory(at: cloudBackupFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Device A setup.
        let deviceARoot = workspace.appendingPathComponent("deviceA", isDirectory: true)
        try fm.createDirectory(at: deviceARoot, withIntermediateDirectories: true)
        let runtimeA = RuntimeSettings(path: deviceARoot.appendingPathComponent("runtime_settings.json").path)
        let hostA = HostSettingsStore(path: deviceARoot.appendingPathComponent("host_settings.json").path, pruneSavedLogs: { _ in })
        let profilesA = ProfileStore(root: deviceARoot, runtime: runtimeA)
        let stateAPath = deviceARoot.appendingPathComponent("icloud_sync_state.json").path
        try Data(#"{"isEnabled":true,"deviceID":"\#(UUID().uuidString)"}"#.utf8).write(to: URL(fileURLWithPath: stateAPath))

        let yamlOne = """
        mode: rule
        mixed-port: 7890
        proxies:
          - { name: JP-1, type: ss, server: jp.example, port: 443, cipher: aes-128-gcm, password: pass }
        proxy-groups:
          - { name: Main, type: select, proxies: [JP-1, DIRECT] }
        rules:
          - DOMAIN-SUFFIX,example.org,Main
          - MATCH,DIRECT
        """
        let yamlTwo = """
        mode: rule
        mixed-port: 7895
        mitm:
          enable: true
          domain: [api.example.net]
          ports: [443]
          rules:
            - url: '^https://api[.]example[.]net/ad$'
              action: reject
        rules:
          - MATCH,DIRECT
        """
        _ = try await profilesA.importYAML(yamlOne, name: "主力节点")
        let secondA = try await profilesA.importYAML(yamlTwo, name: "MITM 配置", remoteURL: URL(string: "https://sub.example.invalid/profile.yaml"))
        try profilesA.setActive(secondA)

        runtimeA.disableExternalController = false
        runtimeA.hideVPNIcon = true
        runtimeA.enableAutoLatencyTest = false
        runtimeA.logLevel = .info

        hostA.autoConnect = AutoConnectConfig(
            enabled: true,
            ssidRules: [SSIDRule(ssid: "HomeWiFi", action: .disconnect)],
            cellular: .connect,
            fallback: .ignore
        )
        hostA.logRetention = .last50
        // Device-local settings that must NOT leak into iCloud backups.
        hostA.webEditor = WebEditorSettings(isEnabled: true, port: 9_091)
        hostA.automaticallyUpdatesProfiles = true

        let backupStoreA = ICloudBackupStore(
            statePath: stateAPath,
            profileDirectory: deviceARoot.appendingPathComponent("Profiles", isDirectory: true),
            profiles: profilesA,
            runtime: runtimeA,
            host: hostA,
            backupURL: { cloudBackupFile }
        )
        #expect(await backupStoreA.backUpNow() == nil)
        #expect(backupStoreA.phase == .ready)
        #expect(backupStoreA.lastBackup?.profileCount == 2)

        let archivedSnapshot = try #require(try await ICloudBackupStore.readSnapshotIfExists(at: cloudBackupFile))
        #expect(archivedSnapshot.content.hostSettings.webEditor == .defaults)
        #expect(archivedSnapshot.content.hostSettings.automaticallyUpdatesProfiles == false)
        #expect(archivedSnapshot.content.hostSettings.logRetention == .last50)

        // Device B: brand-new isolated storage with its own local profile & device-local preferences.
        let deviceBRoot = workspace.appendingPathComponent("deviceB", isDirectory: true)
        try fm.createDirectory(at: deviceBRoot, withIntermediateDirectories: true)
        var prunedOnB: [LogRetention] = []
        let runtimeB = RuntimeSettings(path: deviceBRoot.appendingPathComponent("runtime_settings.json").path)
        let hostB = HostSettingsStore(
            path: deviceBRoot.appendingPathComponent("host_settings.json").path,
            pruneSavedLogs: { prunedOnB.append($0) }
        )
        let profilesB = ProfileStore(root: deviceBRoot, runtime: runtimeB)
        let stateBPath = deviceBRoot.appendingPathComponent("icloud_sync_state.json").path
        try Data(#"{"isEnabled":true,"deviceID":"\#(UUID().uuidString)"}"#.utf8).write(to: URL(fileURLWithPath: stateBPath))

        _ = try await profilesB.importYAML("mode: rule\nrules: ['MATCH,DIRECT']\n", name: "Local Stub")
        hostB.webEditor = WebEditorSettings(isEnabled: true, port: 9_123)
        hostB.automaticallyUpdatesProfiles = false

        let backupStoreB = ICloudBackupStore(
            statePath: stateBPath,
            profileDirectory: deviceBRoot.appendingPathComponent("Profiles", isDirectory: true),
            profiles: profilesB,
            runtime: runtimeB,
            host: hostB,
            backupURL: { cloudBackupFile }
        )

        // Initial sync sees divergent local & cloud data -> conflict; explicit restore applies cloud archive via real Libmihomo validation.
        await backupStoreB.syncNow()
        #expect(backupStoreB.phase == .conflict)
        await backupStoreB.restoreNow()
        #expect(backupStoreB.phase == .ready)
        #expect(prunedOnB == [.last50])

        // Reopen completely fresh stores on Device B and verify every restored artifact and preserved local preference.
        let reopenedRuntimeB = RuntimeSettings(path: deviceBRoot.appendingPathComponent("runtime_settings.json").path)
        let reopenedHostB = HostSettingsStore(path: deviceBRoot.appendingPathComponent("host_settings.json").path, pruneSavedLogs: { _ in })
        let reopenedProfilesB = ProfileStore(root: deviceBRoot, runtime: reopenedRuntimeB)

        #expect(reopenedProfilesB.profiles.map(\.name) == ["主力节点", "MITM 配置"])
        #expect(reopenedProfilesB.active?.id == secondA.id)
        #expect(try await reopenedProfilesB.readCurrentYAML(of: try #require(reopenedProfilesB.active)) == yamlTwo)
        #expect(reopenedRuntimeB.snapshot == runtimeA.snapshot)
        #expect(reopenedHostB.autoConnect == hostA.autoConnect)
        #expect(reopenedHostB.logRetention == .last50)
        #expect(reopenedHostB.webEditor == WebEditorSettings(isEnabled: true, port: 9_123))
        #expect(reopenedHostB.automaticallyUpdatesProfiles == false)

        // Subsequent edit on Device A syncs up and Device B auto-pulls without conflict.
        let updatedYAMLTwo = yamlTwo.replacingOccurrences(of: "7895", with: "7896")
        try await profilesA.updateContent(of: try #require(profilesA.active), yaml: updatedYAMLTwo)
        await backupStoreA.syncNow()
        #expect(backupStoreA.phase == .ready)

        await backupStoreB.syncNow()
        #expect(backupStoreB.phase == .ready)
        #expect(try await profilesB.readCurrentYAML(of: try #require(profilesB.active)) == updatedYAMLTwo)
    }

    @Test func savedLogsPersistenceRetentionAndDisplayE2E() throws {
        let logsDir = try makeTempDirectory("logs-e2e")
        defer { try? fm.removeItem(at: logsDir) }

        // 1. Live ProxyCat session log persistence with level filtering and active marker lifecycle.
        let persistence = ProxyCatLogPersistence(minimumLevel: { .info })
        let livePath = try persistence.start(directory: logsDir)
        let markerFile = logsDir.appendingPathComponent(AppConfiguration.activeProxyCatLogMarkerFileName)
        #expect(try String(contentsOf: markerFile, encoding: .utf8).trimmed == livePath)

        // Verify stale-container-UUID marker resolution falls back to current logsDir by filename.
        let staleAbsolute = "/var/mobile/Containers/Shared/AppGroup/OLD-UUID/Logs/" + URL(fileURLWithPath: livePath).lastPathComponent
        #expect(FilePath.resolvedActiveLogPath(storedPath: staleAbsolute, logsDirectory: logsDir) == livePath)

        persistence.append(level: .debug, category: "Tunnel", message: "suppressed debug")
        persistence.append(level: .info, category: "Tunnel", message: "tunnel ready 中文")
        persistence.append(level: .error, category: "Tunnel", message: "transient failure")
        persistence.stop()
        #expect(!fm.fileExists(atPath: markerFile.path))

        let liveDocument = try SavedLogFileReader.load(path: livePath)
        #expect(!liveDocument.replacedInvalidUTF8)
        #expect(liveDocument.lines.first?.text.hasPrefix("=== proxycat session started ") == true)
        #expect(liveDocument.lines.last?.text.hasPrefix("=== proxycat session ended ") == true)
        #expect(!liveDocument.lines.contains { $0.text.contains("suppressed debug") })
        #expect(liveDocument.lines.contains { $0.text.contains("[INFO] [Tunnel] tunnel ready 中文") })
        #expect(liveDocument.lines.contains { $0.text.contains("[ERROR] [Tunnel] transient failure") })

        // 2. Seed historical mihomo logs (12 files), one active mihomo file, and one unmanaged note.
        var mihomoFiles: [URL] = []
        for second in 10..<22 {
            let file = logsDir.appendingPathComponent("mihomo-20260511-1200\(second)+0000.log")
            let body = "=== mihomo session started 2026-05-11T12:00:\(second)Z ===\n2026-05-11T12:00:\(second).250Z [INFO] line \(second)\n"
            try Data(body.utf8).write(to: file)
            mihomoFiles.append(file)
        }
        let unmanaged = logsDir.appendingPathComponent("readme.log")
        try Data("keep me\n".utf8).write(to: unmanaged)

        let allBeforePrune = StorageMaintenance.savedLogs(in: logsDir, activePaths: [], policy: .keepAll)
        #expect(allBeforePrune.count == mihomoFiles.count + 1)
        let activeMihomo = try #require(allBeforePrune.first { $0.fileName == mihomoFiles[0].lastPathComponent })
        let retained = StorageMaintenance.savedLogs(
            in: logsDir,
            activePaths: [activeMihomo.url.path],
            policy: .last10
        )

        #expect(retained.filter { $0.kind == .proxycat }.map(\.fileName) == [URL(fileURLWithPath: livePath).lastPathComponent])
        #expect(retained.filter(\.isActive).map(\.fileName) == [activeMihomo.fileName])
        let finishedMihomo = retained.filter { $0.kind == .mihomo && !$0.isActive }
        #expect(finishedMihomo.count == 10)
        #expect(finishedMihomo.first?.fileName == mihomoFiles.last?.lastPathComponent)
        // Second oldest non-active mihomo file was pruned; unmanaged file remained intact.
        #expect(!fm.fileExists(atPath: mihomoFiles[1].path))
        #expect(fm.fileExists(atPath: unmanaged.path))

        // 3. Read a retained mihomo log and verify viewer timezone display conversion.
        let mihomoDoc = try SavedLogFileReader.load(path: try #require(finishedMihomo.first?.url.path))
        let tokyo = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(mihomoDoc.lines[1].displayText(kind: .mihomo, timeZone: tokyo) == "2026-05-11T21:00:21.250+09:00 [INFO] line 21")
        #expect(liveDocument.lines[1].displayText(kind: .proxycat, timeZone: tokyo) == liveDocument.lines[1].text)
    }

    @MainActor
    @Test func trafficAnalysisDailyUsageNetworkEventsAndWidgetStateE2E() async throws {
        let root = try makeTempDirectory("traffic-state-e2e")
        defer { try? fm.removeItem(at: root) }

        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let day1 = try #require(utc.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 23, minute: 59)))
        let day2 = try #require(utc.date(from: DateComponents(year: 2026, month: 12, day: 1, hour: 0, minute: 5)))

        // 1. Wire CommandClient + TrafficCoordinator + DailyUsageStore across rollover and epoch restart.
        let usageFile = root.appendingPathComponent("daily_usage.json")
        let usageStore = DailyUsageStore(loadingFrom: usageFile.path)
        let commandClient = CommandClient()
        let coordinator = TrafficCoordinator(commandClient: commandClient, usageStore: usageStore)
        coordinator.start()
        defer { withExtendedLifetime(coordinator) {} }

        // Baseline seed + delta on day1 (use direct record with UTC calendar for deterministic day keys).
        usageStore.record(snapshot: TrafficSnapshot(up: 10, down: 20, upTotal: 1_000, downTotal: 2_000, connections: 2, counterEpoch: "epoch-1"), at: day1, calendar: utc)
        usageStore.record(snapshot: TrafficSnapshot(up: 50, down: 100, upTotal: 1_500, downTotal: 3_200, connections: 3, counterEpoch: "epoch-1"), at: day1, calendar: utc)
        // Extension restart (new counterEpoch) on day2 credits fresh totals.
        usageStore.record(snapshot: TrafficSnapshot(up: 40, down: 80, upTotal: 400, downTotal: 900, connections: 4, counterEpoch: "epoch-2"), at: day2, calendar: utc)
        usageStore.flushNow()
        try #require(await waitUntil { self.fm.fileExists(atPath: usageFile.path) })

        let reloadedUsage = DailyUsageStore(loadingFrom: usageFile.path)
        #expect(reloadedUsage.entries == [
            DailyUsageEntry(day: "2026-11-30", up: 500, down: 1_200),
            DailyUsageEntry(day: "2026-12-01", up: 400, down: 900),
        ])
        #expect(DailyUsage.entriesInWindow(reloadedUsage.entries, days: 1, endingAt: day2, calendar: utc).map(\.day) == ["2026-12-01"])

        // 2. TrafficAnalysis archive load, filtering, breakdown aggregation, and CSV export with DailyUsage entries.
        let analysisDir = root.appendingPathComponent("TrafficAnalysis", isDirectory: true)
        try fm.createDirectory(at: analysisDir, withIntermediateDirectories: true)
        let profileID = UUID().uuidString
        try JSONEncoder().encode(["generation": "gen-1", "consent": "consent-1"])
            .write(to: analysisDir.appendingPathComponent("policy.json"))

        func writeAnalysisDay(_ key: String, hour: Int, up: Int, down: Int, node: String, domain: String) throws {
            var hours = Array(repeating: ["up": 0, "down": 0], count: 24)
            hours[hour] = ["up": up, "down": down]
            let doc: [String: Any] = [
                "day": key,
                "generation": "gen-1",
                "consent": "consent-1",
                "hours": hours,
                "breakdown": [
                    "node": [node: ["up": up, "down": down]],
                    "profile": [profileID: ["up": up, "down": down]],
                    "domain": [domain: ["up": up, "down": down]],
                ],
            ]
            try JSONSerialization.data(withJSONObject: doc).write(to: analysisDir.appendingPathComponent(key + ".json"))
        }

        try writeAnalysisDay("2026-11-30", hour: 23, up: 500, down: 1_200, node: "JP-1", domain: "api.example.org")
        try writeAnalysisDay("2026-12-01", hour: 0, up: 400, down: 900, node: "=FormulaNode", domain: "cdn.example.org")

        let analysis = try TrafficAnalysis.load(directory: analysisDir, now: day2, calendar: utc)
        #expect(analysis.domainsEnabled)
        #expect(analysis.entries(for: .node).map(\.id) == ["JP-1", "=FormulaNode"])
        #expect(analysis.entries(for: .domain).count == 2)
        #expect(analysis.filtered(to: "2026-12-01"..."2026-12-01").hours[0] == TrafficAmount(up: 400, down: 900))

        let csvWithoutDomains = String(
            decoding: analysis.csv(daily: reloadedUsage.entries, profileNames: [profileID: "Primary"], includeDomains: false),
            as: UTF8.self
        )
        #expect(csvWithoutDomains.contains("\"2026-11-30\",daily,\"\",500,1200\r\n"))
        #expect(csvWithoutDomains.contains("\"2026-12-01\",daily,\"\",400,900\r\n"))
        #expect(csvWithoutDomains.contains(",profile,\"Primary\",500,1200"))
        #expect(csvWithoutDomains.contains(",node,\"'=FormulaNode\",400,900"))
        #expect(!csvWithoutDomains.contains("api.example.org"))

        let csvWithDomains = String(
            decoding: analysis.csv(daily: reloadedUsage.entries, profileNames: [profileID: "Primary"], includeDomains: true),
            as: UTF8.self
        )
        #expect(csvWithDomains.contains("api.example.org"))
        #expect(csvWithDomains.contains("cdn.example.org"))

        // 3. TunnelActivity FIFO + WidgetState persistence & reconciliation lifecycle.
        let fifoURL = root.appendingPathComponent("tunnel-activity.fifo")
        let widgetURL = root.appendingPathComponent("widget_state.json")
        #expect(try TunnelActivity.status(at: fifoURL) == .stopped)

        let runningHandle: FileHandle? = try TunnelActivity.markRunning(at: fifoURL)
        let activeStatus = try TunnelActivity.status(at: fifoURL)
        guard case .running(let startedAt) = activeStatus else {
            Issue.record("Expected running tunnel activity status")
            return
        }

        let liveTime = startedAt.addingTimeInterval(2)
        let snapshot = WidgetStateSnapshot(
            state: .connecting,
            profileName: "Primary",
            downloadSpeed: 4_096,
            uploadSpeed: 1_024,
            connections: 4,
            todayUp: reloadedUsage.entries.last?.up ?? 0,
            todayDown: reloadedUsage.entries.last?.down ?? 0,
            sessionUpTotal: 400,
            sessionDownTotal: 900,
            day: DailyUsage.dayKey(for: day2, calendar: utc),
            stateChangedAt: startedAt,
            updatedAt: liveTime
        )
        try WidgetState.save(snapshot, to: widgetURL)
        var restoredWidget = try #require(WidgetState.load(from: widgetURL))
        #expect(restoredWidget == snapshot)

        // Reconciling while tunnel pipe is live promotes .connecting -> .connected and keeps fresh metrics.
        restoredWidget.reconcile(activity: activeStatus, now: liveTime)
        #expect(restoredWidget.state == .connected)
        #expect(restoredWidget.downloadSpeed == 4_096)
        #expect(restoredWidget.todayTotal == 1_300)

        // Closing the FIFO read handle transitions probe to .stopped and zeroes session metrics on reconcile.
        try runningHandle?.close()
        let stoppedStatus = try TunnelActivity.status(at: fifoURL)
        #expect(stoppedStatus == .stopped)
        restoredWidget.reconcile(activity: stoppedStatus, now: liveTime.addingTimeInterval(5))
        #expect(restoredWidget.state == .disconnected)
        #expect(restoredWidget.downloadSpeed == 0)
        #expect(restoredWidget.connections == 0)
        #expect(restoredWidget.todayTotal == 1_300)

        // 4. NetworkEventStore + NetworkPathRecorder persistence, filtering, and recovery summary.
        let timelineDir = root.appendingPathComponent("NetworkTimeline", isDirectory: true)
        let eventStore = NetworkEventStore(directory: timelineDir)
        var recorder = NetworkPathRecorder(store: eventStore)
        let t0 = day2
        recorder.observe(.wifi, at: t0)
        recorder.observe(.unavailable, at: t0.addingTimeInterval(10))
        recorder.observe(.cellular, at: t0.addingTimeInterval(25))
        eventStore.record(.vpn(.connected), at: t0.addingTimeInterval(30))
        eventStore.record(.proxyTestFailed, at: t0.addingTimeInterval(40))

        // Reading via events() serializes behind queued async writes.
        let recorded = try await eventStore.events()
        #expect(recorded.count == 4)

        let reopenedEventStore = NetworkEventStore(directory: timelineDir)
        let persistedEvents = try await reopenedEventStore.events()
        #expect(persistedEvents == recorded)

        let summary = NetworkEventSummary(events: persistedEvents, now: t0.addingTimeInterval(60))
        #expect(summary.pathLossCount == 1)
        #expect(summary.issueCount == 2)
        #expect(summary.averageRecovery == 15)

        var filter = NetworkEventFilter()
        filter.issuesOnly = true
        #expect(filter.apply(to: persistedEvents, now: t0.addingTimeInterval(60)).count == 2)

        try await reopenedEventStore.clear()
        #expect(try await reopenedEventStore.events().isEmpty)
    }
}
