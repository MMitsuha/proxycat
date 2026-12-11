#if os(macOS)
import Foundation
import ServiceManagement
import Testing
@testable import Library

@Suite struct LoginItemControllerTests {
    @MainActor @Test func registrationPublishesPendingApproval() {
        let service = ApprovalRequiredService()
        let controller = LoginItemController(service: service)
        controller.setEnabled(true)
        #expect(controller.state == .requiresApproval)
        controller.setEnabled(false)
        #expect(controller.state == .disabled)
    }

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

@MainActor private final class ApprovalRequiredService: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    func register() throws { status = .requiresApproval }
    func unregister() throws { status = .notRegistered }
}
#endif
