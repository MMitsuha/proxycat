import Foundation
import NetworkExtension
import Observation

/// Single @Observable object injected via `.environment(_:)` so views
/// can reach the VPN profile and the streaming command client without
/// prop-drilling.
///
/// Acts as a thin orchestrator over four coordinators (see
/// `Coordinators/`): VPN lifecycle, settings reloads,
/// auto connect, traffic accounting. Each coordinator owns its own
/// observations; this type only wires their error callbacks back into
/// observed UI surfaces and exposes the underlying profile + command
/// client for views.
@MainActor @Observable
public final class ExtensionEnvironment {
    public let profile: ExtensionProfile
    public let commandClient: CommandClient
    public let webConfig: WebConfigServer
    public var configurationRevision: Int { settings.configurationRevision }
    public var appliedProfileID: UUID? { settings.appliedProfileID }

    public func reloadSelection() async {
        _ = await settings.applySelection()
    }

    /// Persisted across log view appearances so the user's search term
    /// survives navigation. Mirrors sing-box-for-apple's logSearchText.
    public var logSearchText: String = ""

    /// Surfaces the most recent reload error to the UI so taps on a
    /// profile while the tunnel is up don't fail silently.
    public var reloadError: String? {
        didSet {
            if reloadError != nil {
                reloadErrorRevision &+= 1
            }
        }
    }
    /// Monotonically incremented whenever `reloadError` is set to a non-nil
    /// message, so observers can detect repeated identical errors even when
    /// no alert view is mounted to clear `reloadError`.
    public private(set) var reloadErrorRevision: Int = 0
    /// Surfaces the most recent on-demand-rule save failure so the
    /// Auto Connect sub view can show an alert.
    public var autoConnectError: String?

    @ObservationIgnored private let lifecycle: VPNLifecycleCoordinator
    @ObservationIgnored private let settings: SettingsChangeCoordinator
    @ObservationIgnored private let autoConnect: AutoConnectCoordinator
    @ObservationIgnored private let traffic: TrafficCoordinator
    @ObservationIgnored private let supportsVPN: Bool
    @ObservationIgnored private let installBundledAssets: @Sendable () -> Void
    @ObservationIgnored private let seedDefaultProfile: @MainActor () async -> Void
    @ObservationIgnored private let observeWebEditor: Bool
    #if os(iOS)
    @ObservationIgnored private var widgetState: WidgetStateCoordinator?
    #endif

    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private var memoryObserverToken: UUID?
    @ObservationIgnored private var webConfigTask: Task<Void, Never>?

    public convenience init() {
        self.init(
            profile: .shared,
            commandClient: CommandClient()
        )
    }

    public convenience init(profile: ExtensionProfile, commandClient: CommandClient) {
        self.init(
            profile: profile,
            commandClient: commandClient,
            settings: SettingsChangeCoordinator(commandClient: commandClient, profile: profile)
        )
    }

    init(
        profile: ExtensionProfile,
        commandClient: CommandClient,
        settings: SettingsChangeCoordinator,
        autoConnectStore: HostSettingsStore = .shared,
        usageStore: DailyUsageStore = .shared,
        supportsVPN: Bool = AppConfiguration.supportsVPN,
        installBundledAssets: @escaping @Sendable () -> Void = { _ = BundledAssets.installIfNeeded() },
        seedDefaultProfile: @escaping @MainActor () async -> Void = { await ProfileStore.shared.seedDefaultProfileIfNeeded() },
        observeWebEditor: Bool = true
    ) {
        self.profile = profile
        self.commandClient = commandClient
        self.lifecycle = VPNLifecycleCoordinator(profile: profile, commandClient: commandClient)
        self.settings = settings
        self.webConfig = WebConfigServer(settings: settings)
        self.autoConnect = AutoConnectCoordinator(profile: profile, store: autoConnectStore)
        self.traffic = TrafficCoordinator(commandClient: commandClient, usageStore: usageStore)
        self.supportsVPN = supportsVPN
        self.installBundledAssets = installBundledAssets
        self.seedDefaultProfile = seedDefaultProfile
        self.observeWebEditor = observeWebEditor
    }

    deinit {
        bootstrapTask?.cancel()
        webConfigTask?.cancel()
        if let token = memoryObserverToken {
            MemoryMonitor.shared.remove(token)
        }
    }

    /// Idempotently boots the coordinators, profile, bundled assets, and
    /// host services once per environment instance. Repeated or concurrent
    /// callers await the single shared task without re-running startup or
    /// cancelling in-flight reloads.
    public func bootstrap() async {
        let task: Task<Void, Never>
        if let existing = bootstrapTask {
            task = existing
        } else {
            task = Task { @MainActor [weak self] in
                await self?.performBootstrap()
            }
            bootstrapTask = task
        }
        await task.value
    }

    private func performBootstrap() async {
        // Seed compile-time bundled geo databases and the external UI on
        // a background task. The first launch after an update can copy
        // tens of megabytes, so it must not delay profile loading or the
        // first frame. Await it at the end to keep host-side validate()
        // consistent with what the extension will see.
        let installBundledAssets = self.installBundledAssets
        let assetInstall = Task.detached(priority: .utility) {
            installBundledAssets()
        }

        if supportsVPN {
            do {
                try await profile.load()
            } catch {
                // Profile load failure is non-fatal; the user can retry from UI.
            }
        }
        guard !Task.isCancelled else { return }

        settings.onError = { [weak self] message in
            NetworkEventStore.shared.record(.settingsUpdateFailed)
            self?.reloadError = message
        }
        autoConnect.onError = { [weak self] message in
            NetworkEventStore.shared.record(.autoConnectUpdateFailed)
            self?.autoConnectError = message
        }

        lifecycle.start()
        settings.start()
        traffic.start()
        #if os(iOS)
        // Keep the Home Screen widget's published snapshot in sync with
        // the tunnel, traffic, profile, and daily usage state.
        let widgetState = WidgetStateCoordinator(profile: profile, commandClient: commandClient)
        widgetState.start()
        self.widgetState = widgetState
        #endif
        startMemoryPressureWatch()

        if supportsVPN {
            autoConnect.start()
            // Reconcile on-demand rules with settings saved while the app was closed.
            await autoConnect.applyFromStore()
        }
        _ = await assetInstall.value
        guard !Task.isCancelled else { return }

        // Host-side validation and the extension use the same asset root.
        await seedDefaultProfile()
        guard !Task.isCancelled else { return }

        if observeWebEditor {
            // Keep the LAN web editor in sync with the host-only preference.
            webConfigTask?.cancel()
            webConfigTask = Task { @MainActor [weak self] in
                for await settings in Observed.values({ HostSettingsStore.shared.webEditor }) {
                    self?.webConfig.apply(settings)
                }
            }
        }
    }

    // The host app process gets memory warnings from iOS too — not just
    // the NE — and used to ignore them entirely. Wire MemoryMonitor here
    // so we can drop the largest reclaimable host-side buffer (logs)
    // before jetsam fires. ConnectionsStore / ProxiesStore live as
    // @StateObject of their views and disappear when the user navigates
    // away, so they don't need a hook here.
    private func startMemoryPressureWatch() {
        guard memoryObserverToken == nil else { return }
        MemoryMonitor.shared.start()
        memoryObserverToken = MemoryMonitor.shared.observe { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.handleMemoryPressure(snapshot.pressure)
            }
        }
    }

    private func handleMemoryPressure(_ pressure: MemoryMonitor.Pressure) {
        switch pressure {
        case .normal:
            return
        case .warning, .critical:
            commandClient.clearLogs()
        }
    }
}
