import Foundation
import Testing
@testable import Library

@Suite struct TunnelActivityTests {
    @Test func activityFollowsTheOpenFileEvenIfTheMarkerRemains() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }

        #expect(try !TunnelActivity.isRunning(at: file))
        let handle = try TunnelActivity.markRunning(at: file)
        #expect(try TunnelActivity.isRunning(at: file))
        try handle.close()
        #expect(try !TunnelActivity.isRunning(at: file))
    }
}

@Suite struct TunnelRecoveryMarkerTests {
    @Test func aSessionCanBeClaimedOnceAcrossInstances() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let provider = TunnelRecoveryMarker(url: url)
        let host = TunnelRecoveryMarker(url: url)

        try provider.arm()
        let first = try #require(host.session)
        let claims = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 { group.addTask { host.clear() } }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(claims == 1)
        #expect(host.session == nil)

        try provider.arm()
        let second = try #require(host.session)
        #expect(second != first)
    }

    @Test func invalidOrMissingMarkerDoesNotIdentifyARecoverableSession() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let marker = TunnelRecoveryMarker(url: url)
        #expect(marker.session == nil)
        #expect(!marker.clear())
        try Data("partial write".utf8).write(to: url)
        #expect(marker.session == nil)
    }
}
