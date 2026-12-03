import Foundation

// MARK: - Settings change

/// Observes the two notifications that should trigger a tunnel reload:
/// active profile content changed, runtime settings changed. Errors
/// from the reload bubble up via `onError`.
///
/// Dispatches to the extension's mihomo via the gRPC `CommandClient`
/// rather than `NETunnelProviderSession.sendProviderMessage` — one
/// channel for both streaming events and unary commands. The extension
/// has no opinion of its own; runtime_settings.json is the source of
/// truth, and the gRPC RPC is just a nudge to re-read it.
///
/// Log level is intentionally NOT handled here: it is a host-side
/// display filter (the extension always emits every event), so a
/// change to `RuntimeSettings.logLevel` reaches the Logs tab via the
/// shared @Observable and never needs to cross IPC.
@MainActor
public final class SettingsChangeCoordinator {
    public var onError: ((String) -> Void)?

    enum Availability { case stopped, waitingForClient, ready }

    private let availability: @MainActor @Sendable () -> Availability
    private let reload: @MainActor () async throws -> Void
    private let center: NotificationCenter
    private var needsReload = false
    private var isReloading = false
    private var tasks: [Task<Void, Never>] = []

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
        }, reload: { try await commandClient.reload() })
    }

    init(center: NotificationCenter, availability: @MainActor @Sendable @escaping () -> Availability,
         reload: @MainActor @escaping () async throws -> Void) {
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
    }

    deinit {
        for task in tasks { task.cancel() }
    }

    private func applyPendingReload() async {
        guard needsReload, !isReloading else { return }
        isReloading = true
        defer { isReloading = false }
        while needsReload {
            switch availability() {
            case .stopped:
                // The next tunnel start reads the current files itself.
                needsReload = false
                return
            case .waitingForClient:
                return
            case .ready:
                needsReload = false
                do {
                    try await reload()
                } catch let refusal as ReloadMemoryError {
                    // Reconnecting IPC cannot provide more memory for this edit.
                    onError?(refusal.localizedDescription)
                } catch {
                    if availability() == .waitingForClient {
                        needsReload = true
                        return
                    }
                    onError?(error.localizedDescription)
                }
            }
        }
    }
}
