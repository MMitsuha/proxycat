import Foundation
import Observation
#if os(iOS)
// NetworkExtension types crossing into observation closures are
// demoted to warnings by @preconcurrency, matching ExtensionProfile.
@preconcurrency import NetworkExtension
import UIKit
import WidgetKit

/// Publishes the live dashboard state into the App Group so the iOS
/// Home Screen widget can render it.
///
/// Wiring: `ExtensionEnvironment.bootstrap()` starts one coordinator per
/// environment. It observes the VPN status, the command client's 1 Hz
/// traffic frames, the active profile, and the daily-usage log, and
/// folds every change into a `WidgetStateSnapshot` written by
/// `WidgetStateCoordinator.publishNow()`.
///
/// Throttling: traffic samples arrive at 1 Hz but writing a small JSON
/// file (and asking WidgetKit to reload) that often is gratuitous.
/// Sample-driven changes coalesce behind a `publishInterval` window;
/// status, profile, and background transitions publish immediately and
/// force a timeline reload. Traffic-driven reloads are rate-limited to
/// `reloadInterval` because the system budgets `reloadTimelines` calls.
@MainActor
public final class WidgetStateCoordinator {
    @ObservationIgnored private static let logger = ProxyCatLogger(
        subsystem: "io.proxycat.Library",
        category: "WidgetStateCoordinator"
    )

    /// Minimum spacing between state-file writes while traffic streams.
    @ObservationIgnored private static let publishInterval: TimeInterval = 2
    /// Minimum spacing between traffic-driven WidgetKit reloads.
    @ObservationIgnored private static let reloadInterval: TimeInterval = 45

    private let profile: ExtensionProfile
    private let commandClient: CommandClient

    /// The live coordinator of the current environment, so the app-side
    /// toggle action can publish transitional states through the same
    /// throttle/serialization path as sample-driven publishes.
    static weak var current: WidgetStateCoordinator?

    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var pendingPublish: Task<Void, Never>?
    // Notification tokens are not Sendable; `nonisolated(unsafe)` lets
    // deinit remove them (same escape hatch ByteFormatter uses for its
    // shared formatters).
    @ObservationIgnored nonisolated(unsafe) private var observerTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var lastReload = Date.distantPast
    @ObservationIgnored private var stateChangedAt = Date()
    @ObservationIgnored private var lastPublishedState: WidgetVPNState? {
        didSet {
            if lastPublishedState != oldValue { stateChangedAt = Date() }
        }
    }

    public init(profile: ExtensionProfile, commandClient: CommandClient) {
        self.profile = profile
        self.commandClient = commandClient
        Self.current = self
    }

    deinit {
        for task in tasks { task.cancel() }
        pendingPublish?.cancel()
        for token in observerTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    public func start() {
        // Seed the widget as early as possible: the app may never come
        // to the foreground again after this launch (on-demand tunnels).
        lastPublishedState = WidgetVPNState(profile.status)
        publishNow(forceReload: true)

        observeStatus()
        observeTraffic()
        observeProfile()
        observeDailyUsage()
        observeAppLifecycle()
    }

    // MARK: - Observations

    private func observeStatus() {
        let profile = self.profile
        tasks.append(Task { @MainActor [weak self] in
            for await state in Observed.values({ WidgetVPNState(profile.status) }) {
                guard let self else { return }
                if state != self.lastPublishedState {
                    // A settled transition (or the first reading) refreshes
                    // the widget immediately so Connect/Disconnect taps and
                    // system-initiated state changes never leave a stale
                    // button behind.
                    self.lastPublishedState = state
                    self.publishNow(forceReload: true)
                } else {
                    self.schedulePublish()
                }
            }
        })
    }

    private func observeTraffic() {
        let commandClient = self.commandClient
        tasks.append(Task { @MainActor [weak self] in
            for await _ in Observed.values({ commandClient.traffic }) {
                self?.schedulePublish()
            }
        })
    }

    private func observeProfile() {
        tasks.append(Task { @MainActor [weak self] in
            for await _ in Observed.values({ ProfileStore.shared.active }) {
                // Selection changes and renames both rewrite the widget's
                // profile line; reload so the gallery-visible widget picks
                // the new name up without waiting for the next sample.
                self?.publishNow(forceReload: true)
            }
        })
    }

    private func observeDailyUsage() {
        tasks.append(Task { @MainActor [weak self] in
            for await _ in Observed.values({ DailyUsageStore.shared.entries }) {
                self?.schedulePublish()
            }
        })
    }

    private func observeAppLifecycle() {
        // The host is about to be suspended: flush the latest totals and
        // rates so the widget the user sees on the Home Screen is not
        // stale by a whole publish window.
        let token = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // Publish synchronously on the main queue: a Task hop can
            // still be undrained when the process freezes for suspension.
            MainActor.assumeIsolated {
                self?.publishNow(forceReload: true)
            }
        }
        observerTokens.append(token)
    }

    // MARK: - Publishing

    /// Coalesces frequent sample-driven changes behind `publishInterval`.
    private func schedulePublish() {
        guard pendingPublish == nil else { return }
        pendingPublish = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.publishInterval))
            guard !Task.isCancelled, let self else { return }
            self.pendingPublish = nil
            self.publishNow(forceReload: false)
        }
    }

    private func publishNow(forceReload: Bool) {
        pendingPublish?.cancel()
        pendingPublish = nil
        let snapshot = makeSnapshot()
        do {
            try WidgetState.save(snapshot)
        } catch {
            // A missing App Group container (unsigned simulator builds)
            // or a full disk must not disturb the tunnel UI; the widget
            // simply keeps rendering its previous timeline.
            let nsError = error as NSError
            Self.logger.warning(
                "Could not publish widget state (fileURL: \(WidgetState.fileURL?.path ?? "nil"), error: \(nsError.domain)#\(nsError.code)): \(error.localizedDescription)"
            )
        }
        reloadTimelines(force: forceReload)
    }

    private func makeSnapshot(now: Date = Date()) -> WidgetStateSnapshot {
        let traffic = commandClient.traffic
        let dayKey = DailyUsage.dayKey(for: now)
        let today = DailyUsageStore.shared.entries.first(where: { $0.day == dayKey })
        return WidgetStateSnapshot(
            state: WidgetVPNState(profile.status),
            profileName: ProfileStore.shared.active?.name ?? "",
            downloadSpeed: traffic.down,
            uploadSpeed: traffic.up,
            connections: traffic.connections,
            todayUp: today?.up ?? 0,
            todayDown: today?.down ?? 0,
            sessionUpTotal: traffic.upTotal,
            sessionDownTotal: traffic.downTotal,
            day: dayKey,
            stateChangedAt: stateChangedAt,
            updatedAt: commandClient.trafficSampleDate
        )
    }

    private func reloadTimelines(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReload) >= Self.reloadInterval else { return }
        lastReload = now
        WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
    }

    /// Publishes an optimistic transitional state the moment a widget
    /// button tap starts executing, so the widget does not sit on the
    /// previous state while the app negotiates the tunnel (the system
    /// status change can lag the tap by seconds). Callers restore the
    /// real state on failure.
    public static func publishInterim(state: WidgetVPNState) {
        if let current {
            current.applyInterim(state: state)
            return
        }
        // Headless intent launch: no environment exists to compose a
        // fresh snapshot, so carry the published metrics forward. The
        // timestamp stays untouched — stamping "now" over carried
        // metrics would make stale rates render as live.
        var snapshot = WidgetState.load() ?? .empty
        snapshot.recordState(state)
        do {
            try WidgetState.save(snapshot)
        } catch {
            let nsError = error as NSError
            logger.warning(
                "Could not publish interim widget state (fileURL: \(WidgetState.fileURL?.path ?? "nil"), error: \(nsError.domain)#\(nsError.code)): \(error.localizedDescription)"
            )
            return
        }
        WidgetCenter.shared.reloadTimelines(ofKind: AppConfiguration.widgetKind)
    }

    /// Instance path of `publishInterim(state:)`: composes fresh
    /// metrics, cancels any armed sample-driven publish so it cannot
    /// clobber the transitional state mid-negotiation, and routes the
    /// timeline reload through the shared throttle accounting.
    func applyInterim(state: WidgetVPNState) {
        pendingPublish?.cancel()
        pendingPublish = nil
        lastPublishedState = state
        var snapshot = makeSnapshot()
        snapshot.state = state
        do {
            try WidgetState.save(snapshot)
        } catch {
            let nsError = error as NSError
            Self.logger.warning(
                "Could not publish interim widget state (fileURL: \(WidgetState.fileURL?.path ?? "nil"), error: \(nsError.domain)#\(nsError.code)): \(error.localizedDescription)"
            )
            return
        }
        reloadTimelines(force: true)
    }
}

extension WidgetVPNState {
    /// Mirrors the Dashboard's status mapping: `.reasserting` keeps the
    /// tunnel rendered as connecting, `.invalid` (not configured yet)
    /// reads as disconnected.
    public init(_ status: NEVPNStatus) {
        switch status {
        case .connected:
            self = .connected
        case .connecting, .reasserting:
            self = .connecting
        case .disconnecting:
            self = .disconnecting
        case .disconnected, .invalid:
            self = .disconnected
        @unknown default:
            self = .disconnected
        }
    }
}
#endif