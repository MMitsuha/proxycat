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

    @Test func reusingTheMarkerReplacesTheSessionStart() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let old = try TunnelActivity.markRunning(at: file)
        try old.close()
        let previous = Date(timeIntervalSince1970: 123_456)
        try FileManager.default.setAttributes([.modificationDate: previous], ofItemAtPath: file.path)
        let new = try TunnelActivity.markRunning(at: file)
        defer { try? new.close() }
        guard case let .running(since) = try TunnelActivity.status(at: file) else {
            Issue.record("Expected the second session's lock")
            return
        }
        #expect(since > previous)
    }

    @Test(arguments: [false, true]) func unavailableMarkerRecoversOnlyWhileRunning(stopFirst: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = directory.appendingPathComponent("activity.lock")
        defer { try? FileManager.default.removeItem(at: directory) }
        let publisher = TunnelActivityPublisher { try TunnelActivity.markRunning(at: file) }
        await confirmation(expectedCount: stopFirst ? 0 : 1) { published in
            await publisher.start { published() }
            if stopFirst { await publisher.stop() }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(stopFirst ? 2 : 5)
                while try !TunnelActivity.isRunning(at: file), clock.now < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                #expect(try TunnelActivity.isRunning(at: file) == !stopFirst)
            } catch { Issue.record(error) }
            await publisher.stop()
        }
        #expect(try !TunnelActivity.isRunning(at: file))
    }
}
