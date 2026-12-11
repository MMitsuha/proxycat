#if os(macOS)
import Foundation
import ServiceManagement
import Testing
@testable import Library

/// The system registration database lives outside the test process, so
/// these cover the pure status → UI mapping the controller exposes.
@Suite struct LoginItemControllerTests {
    @Test func enabledStatusRendersAsOn() {
        #expect(LoginItemController.state(for: .enabled) == .enabled)
    }

    @Test func requiresApprovalRendersAsOn() {
        #expect(LoginItemController.state(for: .requiresApproval) == .requiresApproval)
    }

    @Test func unregisteredStatusesRenderAsOff() {
        #expect(LoginItemController.state(for: .notRegistered) == .disabled)
        #expect(LoginItemController.state(for: .notFound) == .disabled)
    }
}
#endif