import Foundation

// MARK: - Auto Connect

/// Pushes the host-side `AutoConnectConfig` onto the
/// NETunnelProviderManager whenever it changes (so the on-demand rules
/// the user just edited take effect without a manual disconnect /
/// reconnect). Also re-syncs once on bootstrap to cover edits made
/// while the host app was killed.
@MainActor
public final class AutoConnectCoordinator {
    public var onError: ((String) -> Void)?

    private let profile: ExtensionProfile
    private let store: HostSettingsStore
    private var observationTask: Task<Void, Never>?
    /// Last configuration processed without an error. Host
    /// settings also change for unrelated fields (log retention, web
    /// editor), and those must not rewrite NEVPN preferences.
    private var lastAppliedConfig: AutoConnectConfig?
    /// Tracks the latest in-flight apply so a quick toggle back to
    /// `lastAppliedConfig` while an earlier change is still saving is not
    /// dropped as a duplicate.
    private var pendingApply: (id: UUID, config: AutoConnectConfig)?

    public init(profile: ExtensionProfile, store: HostSettingsStore) {
        self.profile = profile
        self.store = store
    }

    public func start() {
        observationTask?.cancel()
        let changes = NotificationCenter.default.notifications(named: AppConfiguration.hostSettingsDidChange)
        observationTask = Task { @MainActor [weak self] in
            for await _ in changes {
                await self?.applyFromStore()
            }
        }
    }

    public func applyFromStore() async {
        let config = store.autoConnect
        let effective = pendingApply?.config ?? lastAppliedConfig
        guard config != effective else { return }
        let requestID = UUID()
        pendingApply = (requestID, config)
        defer {
            if pendingApply?.id == requestID {
                pendingApply = nil
            }
        }
        do {
            try await profile.applyAutoConnect(config)
            lastAppliedConfig = config
        } catch {
            onError?(error.localizedDescription)
        }
    }

    deinit {
        observationTask?.cancel()
    }
}
