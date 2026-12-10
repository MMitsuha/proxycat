import Foundation
import Observation

/// Single source of truth for runtime preferences shared between the
/// host app and the Network Extension. Persists to
/// `runtime_settings.json` in the App Group container; the Go core
/// reads the same file directly on Start / Reload, so runtime values
/// propagate without any option-dictionary plumbing. Tunnel routing choices
/// are fixed when a session starts because Network Extension routes are
/// installed by the provider.
///
/// Holds runtime fields:
///   * `activeProfileID` — UUID of the currently selected profile.
///     Mutated through `ProfileStore.setActive`, which also posts
///     `activeContentDidChange` so the host UI can react. Setting the
///     property here only persists; ProfileStore owns the user-facing
///     "switched profile" notification.
///   * `disableExternalController` — toggling posts
///     `runtimeSettingsDidChange`, routed to the heavyweight reload
///     path (gRPC Reload RPC) that re-reads runtime_settings.json and
///     rebuilds the config. Defaults to `true`: a fresh install binds
///     neither mihomo's loopback HTTP controller nor the bundled Web UI.
///   * `enableLocalDevVPNLoopback` — opts into routing 10.7.0.1 to the
///     device for local development tools. Takes effect on the next tunnel
///     session, because the Network Extension route is installed at startup.
///   * `loopbackOnlyMode` — sub-option of that route: keep the default
///     route, IPv6 and DNS settings with the system so the tunnel carries
///     only 10.7.0.1. Implies `enableLocalDevVPNLoopback`; same session
///     timing. Defaults to `false`.
///   * `hideVPNIcon` — iOS only. Adds `0.0.0.0/31` and `::/127` to the
///     tunnel's excluded routes, which makes iOS drop the status bar VPN
///     badge while the tunnel keeps working. Takes effect on the next
///     tunnel session, because the Network Extension routes are installed
///     at startup. Defaults to `false`.
///   * `enableAutoLatencyTest` — master switch for the node latency checks
///     mihomo starts on its own: the background round at startup and the
///     periodic rounds on the intervals the profile configures. Toggling
///     posts `runtimeSettingsDidChange`, routed to the same reload path as
///     the controller switch, so the change applies while connected.
///     Defaults to `true`.
///   * `logLevel` — minimum severity for live and saved logs. The extension
///     reads this setting at startup and refreshes it while connected.
@MainActor @Observable
public final class RuntimeSettings {
    public static let shared = RuntimeSettings()

    public private(set) var activeProfileID: UUID?

    func setActiveProfileID(_ id: UUID?) throws {
        guard id != activeProfileID else { return }
        var updated = snapshot
        updated.activeProfileID = id
        try replace(with: updated)
    }

    /// Master switch for mihomo's loopback HTTP controller and the
    /// bundled Web UI. Defaults to `true` (controller disabled) so a
    /// fresh install exposes no browser surface until the user opts in.
    public var disableExternalController: Bool {
        didSet {
            guard loaded, !isReplacing, disableExternalController != oldValue else { return }
            // Don't broadcast on persist failure: subscribers (the
            // settings reload coordinator) would call `Reload`, the Go
            // core would re-read the on-disk file with the OLD value,
            // and the toggle would silently revert.
            guard persist() else {
                isReplacing = true
                disableExternalController = oldValue
                isReplacing = false
                return
            }
            NotificationCenter.default.post(
                name: AppConfiguration.runtimeSettingsDidChange,
                object: nil
            )
        }
    }

    /// Disabled by default because 10.7.0.1 may belong to the user's LAN
    /// or another VPN. The route is installed at tunnel startup, so changes
    /// take effect after reconnecting.
    public var enableLocalDevVPNLoopback: Bool {
        didSet {
            guard loaded, !isReplacing, enableLocalDevVPNLoopback != oldValue else { return }
            // Loopback-only mode is this route plus a narrower scope, so
            // dropping the route drops the mode with it instead of leaving
            // a switch that can no longer do anything.
            let previousLoopbackOnly = loopbackOnlyMode
            if !enableLocalDevVPNLoopback {
                isReplacing = true
                loopbackOnlyMode = false
                isReplacing = false
            }
            guard persist() else {
                isReplacing = true
                enableLocalDevVPNLoopback = oldValue
                loopbackOnlyMode = previousLoopbackOnly
                isReplacing = false
                return
            }
        }
    }

    /// Carries only 10.7.0.1 through the tunnel: the default route, IPv6
    /// and DNS settings stay with the system, so normal traffic and DNS
    /// profiles such as a content-filtering resolver keep working. Routing
    /// the address is the whole point of the mode, so turning this on also
    /// turns `enableLocalDevVPNLoopback` on. Applies on the next tunnel
    /// session, like the route itself. Defaults to `false`.
    public var loopbackOnlyMode: Bool {
        didSet {
            guard loaded, !isReplacing, loopbackOnlyMode != oldValue else { return }
            let previousLoopback = enableLocalDevVPNLoopback
            if loopbackOnlyMode {
                isReplacing = true
                enableLocalDevVPNLoopback = true
                isReplacing = false
            }
            guard persist() else {
                isReplacing = true
                loopbackOnlyMode = oldValue
                enableLocalDevVPNLoopback = previousLoopback
                isReplacing = false
                return
            }
        }
    }

    /// Hides the iOS status bar VPN badge by excluding the two
    /// unspecified addresses (`0.0.0.0/31` and `::/127`) from the
    /// tunnel. The exclusion routes are installed at tunnel startup,
    /// so changes take effect after reconnecting. Defaults to `false`
    /// (the badge stays visible).
    public var hideVPNIcon: Bool {
        didSet {
            guard loaded, !isReplacing, hideVPNIcon != oldValue else { return }
            guard persist() else {
                isReplacing = true
                hideVPNIcon = oldValue
                isReplacing = false
                return
            }
        }
    }

    /// Master switch for the node latency checks mihomo starts on its own:
    /// the background round when the core starts or reloads, and the
    /// periodic rounds on the intervals the profile configures. Manual
    /// tests from the Proxies page and the recovery check after connection
    /// failures are unaffected. Defaults to `true` (automatic checks on).
    public var enableAutoLatencyTest: Bool {
        didSet {
            guard loaded, !isReplacing, enableAutoLatencyTest != oldValue else { return }
            guard persist() else {
                isReplacing = true
                enableAutoLatencyTest = oldValue
                isReplacing = false
                return
            }
            NotificationCenter.default.post(
                name: AppConfiguration.runtimeSettingsDidChange,
                object: nil
            )
        }
    }

    public var logLevel: LogLevel {
        didSet {
            guard loaded, !isReplacing, logLevel != oldValue else { return }
            guard persist() else {
                isReplacing = true
                logLevel = oldValue
                isReplacing = false
                return
            }
            NotificationCenter.default.post(
                name: AppConfiguration.runtimeLogLevelDidChange,
                object: nil,
                userInfo: ["level": logLevel.rawValue]
            )
        }
    }

    public var snapshot: Snapshot {
        Snapshot(
            activeProfileID: activeProfileID,
            disableExternalController: disableExternalController,
            enableLocalDevVPNLoopback: enableLocalDevVPNLoopback,
            loopbackOnlyMode: loopbackOnlyMode,
            hideVPNIcon: hideVPNIcon,
            enableAutoLatencyTest: enableAutoLatencyTest,
            logLevel: logLevel
        )
    }

    @ObservationIgnored private var loaded = false
    /// Set while `replace(with:)` assigns every field, and while one
    /// property change has to bring another one along. Suppresses the
    /// per-property didSet work so an iCloud restore writes the file once
    /// and posts one notification per affected category instead of one
    /// per field, and a coupled change persists once.
    @ObservationIgnored private var isReplacing = false

    @ObservationIgnored private let path: String

    /// Reads the persisted snapshot directly, including when another
    /// process changed it since this process created `shared`.
    /// Nonisolated: the packet tunnel provider reads it while setting
    /// up network settings, off the main actor.
    nonisolated public static func loadSnapshot(at path: String) -> Snapshot {
        JSONFileStore.load(Snapshot.self, at: path, default: .defaults)
    }

    init(path: String = FilePath.runtimeSettingsFilePath) {
        self.path = path
        let stored = Self.loadSnapshot(at: path)
        self.activeProfileID = stored.activeProfileID
        self.disableExternalController = stored.disableExternalController
        // A file can only hold both switches out of step if it was edited
        // by hand; the route is always part of the mode, so repair it here
        // and let the UI show what the session will actually install.
        self.enableLocalDevVPNLoopback = stored.enableLocalDevVPNLoopback || stored.loopbackOnlyMode
        self.loopbackOnlyMode = stored.loopbackOnlyMode
        self.hideVPNIcon = stored.hideVPNIcon
        self.enableAutoLatencyTest = stored.enableAutoLatencyTest
        self.logLevel = stored.logLevel
        self.loaded = true
    }

    @discardableResult
    private func persist() -> Bool {
        let snapshot = Snapshot(
            activeProfileID: activeProfileID,
            disableExternalController: disableExternalController,
            enableLocalDevVPNLoopback: enableLocalDevVPNLoopback,
            loopbackOnlyMode: loopbackOnlyMode,
            hideVPNIcon: hideVPNIcon,
            enableAutoLatencyTest: enableAutoLatencyTest,
            logLevel: logLevel
        )
        return JSONFileStore.saveOrLog(
            snapshot,
            to: path,
            category: "RuntimeSettings"
        )
    }

    /// Applies a whole snapshot as one transaction. The caller
    /// (`ICloudBackupStore.apply`) has already replaced the profile
    /// catalog and posted `activeContentDidChange`, so this only owns the
    /// runtime preference fields: persist once, then notify the
    /// consumers that actually care.
    public func replace(with snapshot: Snapshot) throws {
        // The route is always part of loopback-only mode, so a restored
        // backup never becomes the one place that holds them out of step.
        var snapshot = snapshot
        if snapshot.loopbackOnlyMode {
            snapshot.enableLocalDevVPNLoopback = true
        }
        let activeChanged = activeProfileID != snapshot.activeProfileID
        let controllerChanged = disableExternalController != snapshot.disableExternalController
        let loopbackChanged = enableLocalDevVPNLoopback != snapshot.enableLocalDevVPNLoopback
        let loopbackOnlyChanged = loopbackOnlyMode != snapshot.loopbackOnlyMode
        let hideVPNIconChanged = hideVPNIcon != snapshot.hideVPNIcon
        let autoLatencyTestChanged = enableAutoLatencyTest != snapshot.enableAutoLatencyTest
        let logLevelChanged = logLevel != snapshot.logLevel
        guard activeChanged || controllerChanged || loopbackChanged || loopbackOnlyChanged || hideVPNIconChanged || autoLatencyTestChanged || logLevelChanged else { return }

        try JSONFileStore.save(snapshot, to: path)
        isReplacing = true
        activeProfileID = snapshot.activeProfileID
        disableExternalController = snapshot.disableExternalController
        enableLocalDevVPNLoopback = snapshot.enableLocalDevVPNLoopback
        loopbackOnlyMode = snapshot.loopbackOnlyMode
        hideVPNIcon = snapshot.hideVPNIcon
        enableAutoLatencyTest = snapshot.enableAutoLatencyTest
        logLevel = snapshot.logLevel
        isReplacing = false

        if controllerChanged || autoLatencyTestChanged {
            NotificationCenter.default.post(
                name: AppConfiguration.runtimeSettingsDidChange,
                object: nil
            )
        }
        if logLevelChanged {
            NotificationCenter.default.post(
                name: AppConfiguration.runtimeLogLevelDidChange,
                object: nil,
                userInfo: ["level": logLevel.rawValue]
            )
        }
    }

    public struct Snapshot: Codable, Equatable, Sendable {
        public var activeProfileID: UUID?
        public var disableExternalController: Bool
        public var enableLocalDevVPNLoopback: Bool
        public var loopbackOnlyMode: Bool
        public var hideVPNIcon: Bool
        public var enableAutoLatencyTest: Bool
        public var logLevel: LogLevel

        public static let defaults = Snapshot(
            activeProfileID: nil,
            // Disabled by default: unless the user turns the controller
            // on, mihomo binds neither 127.0.0.1:9090 nor the bundled
            // metacubexd Web UI. Mirrored by libmihomo/settings.go.
            disableExternalController: true,
            enableLocalDevVPNLoopback: false,
            loopbackOnlyMode: false,
            // Opt-in: the status bar VPN badge stays visible until the
            // user asks for the exclusion-route trick.
            hideVPNIcon: false,
            // Enabled by default: mihomo keeps running the node latency
            // checks the profile configures until the user opts out.
            // Mirrored by libmihomo/settings.go.
            enableAutoLatencyTest: true,
            logLevel: .warning
        )
    }
}

extension RuntimeSettings.Snapshot {
    private enum CodingKeys: String, CodingKey {
        case activeProfileID
        case disableExternalController
        case enableLocalDevVPNLoopback
        case loopbackOnlyMode
        case hideVPNIcon
        case enableAutoLatencyTest
        case logLevel
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        activeProfileID = try values.decodeIfPresent(UUID.self, forKey: .activeProfileID)
        disableExternalController = try values.decode(Bool.self, forKey: .disableExternalController)
        enableLocalDevVPNLoopback = try values.decodeIfPresent(Bool.self, forKey: .enableLocalDevVPNLoopback) ?? false
        loopbackOnlyMode = try values.decodeIfPresent(Bool.self, forKey: .loopbackOnlyMode) ?? false
        hideVPNIcon = try values.decodeIfPresent(Bool.self, forKey: .hideVPNIcon) ?? false
        enableAutoLatencyTest = try values.decodeIfPresent(Bool.self, forKey: .enableAutoLatencyTest) ?? true
        logLevel = (try? values.decode(LogLevel.self, forKey: .logLevel)) ?? .warning
    }

    /// Omits `loopbackOnlyMode` from the encoded JSON while it is off.
    ///
    /// `ICloudBackupSnapshot.checksum(for:)` hashes the canonical JSON of
    /// the backup content, so an added-but-defaulted key would change the
    /// checksum and could create a conflict against the previously stored
    /// `lastSyncedChecksum` on the first launch after upgrading. The other
    /// keys stay unconditional so existing backups keep their checksum.
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(activeProfileID, forKey: .activeProfileID)
        try container.encode(disableExternalController, forKey: .disableExternalController)
        try container.encode(enableLocalDevVPNLoopback, forKey: .enableLocalDevVPNLoopback)
        if loopbackOnlyMode {
            try container.encode(loopbackOnlyMode, forKey: .loopbackOnlyMode)
        }
        try container.encode(hideVPNIcon, forKey: .hideVPNIcon)
        try container.encode(enableAutoLatencyTest, forKey: .enableAutoLatencyTest)
        try container.encode(logLevel, forKey: .logLevel)
    }
}
