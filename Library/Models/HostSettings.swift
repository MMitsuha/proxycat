import Foundation

/// How many tunnel sessions the host app keeps in `FilePath.logsDirectory`.
/// Kernel and extension logs share one file per session. Files
/// currently being written to are always preserved.
public enum LogRetention: Int, Codable, CaseIterable, Sendable {
    case keepAll = 0
    case last10 = 10
    case last50 = 50
    case last100 = 100
}

/// Host-only settings for the LAN web editor. The access token is
/// generated per server session and never persisted.
public struct WebEditorSettings: Codable, Equatable, Sendable {
    public static let portRange = 1_024 ... 65_535

    public var isEnabled: Bool
    public var port: Int

    public init(isEnabled: Bool = false, port: Int = 8_787) {
        self.isEnabled = isEnabled
        self.port = port
    }

    public static let defaults = WebEditorSettings()

    public var hasValidPort: Bool {
        Self.portRange.contains(port)
    }

    /// Parses user-entered port text. Whitespace is ignored; invalid or
    /// out-of-range values return nil so the caller can keep the previous
    /// persisted port.
    public static func parsePort(_ text: String) -> Int? {
        guard let port = Int(text.trimmed), portRange.contains(port) else {
            return nil
        }
        return port
    }
}

/// Umbrella container for everything persisted in `host_settings.json`.
/// New host-only features become new fields on this struct, not new
/// files. The Rust core never reads this file.
public struct HostSettings: Codable, Equatable, Sendable {
    public var autoConnect: AutoConnectConfig
    public var logRetention: LogRetention
    public var webEditor: WebEditorSettings
    public var automaticallyUpdatesProfiles: Bool

    public init(
        autoConnect: AutoConnectConfig,
        logRetention: LogRetention = .keepAll,
        webEditor: WebEditorSettings = .defaults,
        automaticallyUpdatesProfiles: Bool = false
    ) {
        self.autoConnect = autoConnect
        self.logRetention = logRetention
        self.webEditor = webEditor
        self.automaticallyUpdatesProfiles = automaticallyUpdatesProfiles
    }

    public static let defaults = HostSettings(autoConnect: .defaults)

    /// Excludes device-local choices to open a LAN port or automatically
    /// contact subscription servers from the iCloud backup.
    public var backupCopy: HostSettings {
        var copy = self
        copy.webEditor = .defaults
        copy.automaticallyUpdatesProfiles = false
        return copy
    }
}
