import Foundation
import os
import Testing
@testable import Library

@MainActor
@Suite struct HostSettingsStoreTests {
    private let fm = FileManager.default

    private func makeDirectory() throws -> URL {
        let dir = fm.temporaryDirectory.appendingPathComponent("proxycat-host-settings-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func unchangedPropertyAssignmentsDoNotWriteNotifyOrPrune() throws {
        let dir = try makeDirectory()
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("host_settings.json")
        var pruned: [LogRetention] = []
        let store = HostSettingsStore(path: file.path, pruneSavedLogs: { pruned.append($0) })
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: AppConfiguration.hostSettingsDidChange,
            object: store,
            queue: nil
        ) { _ in
            notifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        store.autoConnect = store.autoConnect
        store.logRetention = store.logRetention
        store.webEditor = store.webEditor
        store.automaticallyUpdatesProfiles = store.automaticallyUpdatesProfiles

        #expect(!fm.fileExists(atPath: file.path))
        #expect(notifications.withLock { $0 } == 0)
        #expect(pruned.isEmpty)
    }

    @Test func failedPersistenceRollsBackAllPropertiesWithoutNotifyingOrPruning() throws {
        let dir = try makeDirectory()
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("host_settings.json")
        var pruned: [LogRetention] = []
        let store = HostSettingsStore(path: file.path, pruneSavedLogs: { pruned.append($0) })
        let initial = store.snapshot
        let notifications = OSAllocatedUnfairLock(initialState: 0)
        let token = NotificationCenter.default.addObserver(
            forName: AppConfiguration.hostSettingsDidChange,
            object: store,
            queue: nil
        ) { _ in
            notifications.withLock { $0 += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // Block atomic file replacement by placing a directory at the target path.
        try fm.createDirectory(at: file, withIntermediateDirectories: false)

        store.autoConnect = AutoConnectConfig(enabled: true, ssidRules: [], cellular: .connect, fallback: .ignore)
        store.logRetention = .last10
        store.webEditor = WebEditorSettings(isEnabled: true, port: 9_123)
        store.automaticallyUpdatesProfiles = true

        #expect(store.snapshot == initial)
        #expect(notifications.withLock { $0 } == 0)
        #expect(pruned.isEmpty)

        // Removing the obstruction allows subsequent mutations to persist, notify, and prune.
        try fm.removeItem(at: file)

        let updatedAutoConnect = AutoConnectConfig(enabled: true, ssidRules: [], cellular: .connect, fallback: .ignore)
        let updatedWebEditor = WebEditorSettings(isEnabled: true, port: 9_123)
        store.autoConnect = updatedAutoConnect
        store.logRetention = .last50
        store.webEditor = updatedWebEditor
        store.automaticallyUpdatesProfiles = true

        #expect(notifications.withLock { $0 } == 4)
        #expect(pruned == [.last50])
        let reopened = HostSettingsStore(path: file.path, pruneSavedLogs: { _ in })
        #expect(reopened.autoConnect == updatedAutoConnect)
        #expect(reopened.logRetention == .last50)
        #expect(reopened.webEditor == updatedWebEditor)
        #expect(reopened.automaticallyUpdatesProfiles == true)
    }
}
