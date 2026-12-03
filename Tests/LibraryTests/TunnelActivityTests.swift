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
