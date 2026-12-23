import Foundation
import Observation

// MARK: - Settings change

/// Applies persisted settings to the running tunnel over its command socket.
/// Profile or controller changes reload the configuration. Log level changes
/// only refresh the recording threshold.
@MainActor @Observable
public final class SettingsChangeCoordinator {
    public var onError: ((String) -> Void)?
    /// The selection can change before the tunnel applies it, or even if it refuses the reload.
    private(set) var configurationRevision = 0

    enum Availability { case stopped, waitingForClient, ready }
    enum ApplicationResult: String, Encodable { case selected, pending, applied, failed }

    private let availability: @MainActor @Sendable () -> Availability
    private let settings: RuntimeSettings
    private let refreshLogLevel: @MainActor () async throws -> Void
    private let reload: @MainActor () async throws -> Void
    private let center: NotificationCenter
    private var needsReload = false
    private var isReloading = false
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []

    public convenience init(commandClient: CommandClient, profile: ExtensionProfile? = nil) {
        self.init(center: .default, availability: {
            if let profile {
                switch profile.status {
                case .connected, .connecting, .reasserting:
                    return commandClient.isConnected ? .ready : .waitingForClient
                default:
                    return .stopped
                }
            }
            switch commandClient.connectionState {
            case .disconnected: return .stopped
            case .connecting: return .waitingForClient
            case .connected: return .ready
            }
        }, refreshLogLevel: { try await commandClient.refreshLogLevel() }, reload: { try await commandClient.reload() })
    }

    init(center: NotificationCenter, availability: @MainActor @Sendable @escaping () -> Availability,
         settings: RuntimeSettings = .shared,
         refreshLogLevel: @MainActor @escaping () async throws -> Void,
         reload: @MainActor @escaping () async throws -> Void) {
        self.settings = settings
        self.refreshLogLevel = refreshLogLevel
        self.center = center
        self.availability = availability
        self.reload = reload
    }

    public func start() {
        for task in tasks { task.cancel() }
        tasks.removeAll()

        for name in [ProfileStore.activeContentDidChange, AppConfiguration.runtimeSettingsDidChange] {
            let changes = center.notifications(named: name)
            tasks.append(Task { @MainActor [weak self] in
                for await _ in changes {
                    guard !Task.isCancelled else { return }
                    self?.needsReload = true
                    await self?.applyPendingReload()
                }
            })
        }
        tasks.append(Task { @MainActor [weak self, availability] in
            for await _ in Observed.values(availability) {
                guard !Task.isCancelled else { return }
                await self?.applyPendingReload()
            }
        })
        // Reading the saved level again on every connection also picks up changes
        // made while the host or the command socket was unavailable.
        tasks.append(Task { @MainActor [weak self, availability, settings, refreshLogLevel] in
            let levels = Observed.values { availability() == .ready ? settings.logLevel : nil }
            for await level in levels {
                guard !Task.isCancelled else { return }
                guard level != nil, availability() == .ready else { continue }
                do {
                    try await refreshLogLevel()
                } catch {
                    if availability() == .ready { self?.onError?(error.localizedDescription) }
                }
            }
        })
    }

    deinit {
        for task in tasks { task.cancel() }
    }

    /// An explicit retry also applies a profile that is already selected on disk.
    func applySelection() async -> ApplicationResult {
        needsReload = true
        return await applyPendingReload()
    }

    @discardableResult
    private func applyPendingReload() async -> ApplicationResult {
        guard needsReload, !isReloading else { return .pending }
        isReloading = true
        defer { isReloading = false }
        var result = ApplicationResult.pending
        while needsReload {
            switch availability() {
            case .stopped:
                // The next tunnel start reads the current files itself.
                needsReload = false
                return .selected
            case .waitingForClient:
                return .pending
            case .ready:
                needsReload = false
                do {
                    try await reload()
                    configurationRevision &+= 1
                    result = .applied
                } catch let refusal as ReloadMemoryError {
                    // Reconnecting IPC cannot provide more memory for this edit.
                    onError?(refusal.localizedDescription)
                    result = .failed
                } catch {
                    if availability() == .waitingForClient {
                        needsReload = true
                        return .pending
                    }
                    onError?(error.localizedDescription)
                    result = .failed
                }
            }
        }
        return result
    }
}
