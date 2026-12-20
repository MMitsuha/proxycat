#if os(macOS)
import Foundation
import Observation
import ServiceManagement

/// The login-item state the settings UI renders.
public enum LoginItemState: Equatable, Sendable {
    /// Not registered with the system.
    case disabled
    /// Registered and active.
    case enabled
    /// Registered but waiting for the user to approve it in System
    /// Settings; the request already exists in the login items
    /// database, so the UI treats it as on and points at the
    /// approval location.
    case requiresApproval
}

@MainActor
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

/// Wraps `SMAppService.mainApp` so the Settings UI can read and mutate
/// the login item. The system registration database is the single
/// source of truth: nothing is persisted here and the setting stays
/// device-local, so an iCloud restore on another Mac never flips the
/// toggle without the user asking for it there.
@MainActor @Observable
public final class LoginItemController {
    public static let shared = LoginItemController(service: SMAppService.mainApp)

    public private(set) var state: LoginItemState = .disabled
    /// Last register/unregister failure, cleared by the next attempt or
    /// by the UI dismissing the error alert.
    public private(set) var lastError: String?

    private let service: any LoginItemService

    init(service: any LoginItemService) {
        self.service = service
        refresh()
    }

    /// Re-reads the system status. The user can flip the login item in
    /// System Settings while the app is running, so the Settings view
    /// calls this whenever it appears and regains focus.
    public func refresh() {
        state = Self.state(for: service.status)
    }

    /// Registers or unregisters the login item. On failure the error is
    /// published for the UI and `state` converges on the system's
    /// actual status instead of the requested one.
    public func setEnabled(_ enabled: Bool) {
        lastError = nil
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            lastError = error.localizedDescription
            refresh()
            return
        }
        refresh()
        // ServiceManagement can publish the new status after the call returns.
        // Read it again while Settings is still open, including pending approval.
        Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch { return }
            self?.refresh()
        }
    }

    public func clearError() {
        lastError = nil
    }

    /// Maps a system status onto the state the UI renders. A pending
    /// approval counts as enabled: the registration already exists and
    /// the settings footer tells the user where to approve it. Pure,
    /// so tests can exercise it without touching the system database.
    nonisolated public static func state(for status: SMAppService.Status) -> LoginItemState {
        switch status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered, .notFound:
            return .disabled
        @unknown default:
            return .disabled
        }
    }
}
#endif
