import Foundation

public enum AppConfiguration {
    public static let appGroupID = "group.io.proxycat"
    public static let appBundleID = "io.proxycat.Pcat"
    public static let extensionBundleID = "io.proxycat.Pcat.PcatExtension"
    public static let iCloudContainerID = "iCloud.io.proxycat.Pcat"

    // Keep the system tunnel interface in sync with V4/V6 in libmeow/src/packet_flow.rs.
    public static let tunnelIPv4Address = "198.18.0.1"
    public static let tunnelIPv4SubnetMask = "255.255.0.0"
    public static let tunnelIPv4CIDR = "\(tunnelIPv4Address)/\(inet_addr(tunnelIPv4SubnetMask).nonzeroBitCount)"
    public static let tunnelIPv6Address = "fd00:7f::1"
    public static let tunnelIPv4DNS = "198.18.0.2"
    public static let tunnelIPv6DNS = "fd00:7f::2"
    public static let tunnelIPv4HideVPNSubnet = "0.0.0.0"
    public static let tunnelIPv4HideVPNMask = "255.255.255.254"
    public static let tunnelIPv6HideVPNPrefix = "::"
    public static let tunnelIPv6HideVPNPrefixLength = 127

    public static var supportsVPN: Bool {
        #if os(macOS)
        Bundle.main.object(forInfoDictionaryKey: "ProxyCatVPNEnabled") as? String != "NO"
        #else
        true
        #endif
    }

    /// Native IPC uses the private socket. Only the opt-in Web UI binds a TCP port.
    public static let webControllerPort = 9090
    public static let runtimeSettingsFileName = "runtime_settings.json"

    /// Filename of the host-only settings JSON. Written by the host app
    /// for features the iOS side owns alone (e.g. on-demand rules
    /// configured on `NETunnelProviderManager`). The extension never
    /// reads this file.
    public static let hostSettingsFileName = "host_settings.json"

    /// Filename of the local iCloud-sync metadata file. This is not
    /// backed up to iCloud; it records whether sync is enabled on this
    /// device and the checksum last reconciled with iCloud.
    public static let iCloudSyncStateFileName = "icloud_sync_state.json"

    /// Filename of the versioned iCloud snapshot. Stored under the app's
    /// iCloud Documents container and contains only user-authored
    /// profiles plus host/runtime settings. Logs, caches, usage history,
    /// MITM keys, and downloaded assets are intentionally excluded.
    public static let iCloudBackupFileName = "meow-profile-settings-v2.json"

    /// Filename of the rolling daily-traffic log written by
    /// `DailyUsageStore`. Sits in the App Group root next to the other
    /// host-side JSONs; the extension never touches it.
    public static let dailyUsageFileName = "daily_usage.json"

    /// Filename of the host-published widget state snapshot
    /// (`WidgetStateCoordinator` writes it, the PcatWidget extension
    /// reads it). Sits in the App Group root next to the other shared
    /// JSONs.
    public static let widgetStateFileName = "widget_state.json"

    /// WidgetKit kind of the iOS Home Screen status widget. Derived
    /// from the app bundle ID like `TunnelActivity.controlKind` so the
    /// host and the extension compute the same string.
    public static let widgetKind = appBundleID + ".widget"

    public static let proxyCatLogFilePrefix = "proxycat-"
    public static let activeProxyCatLogMarkerFileName = ".active-proxycat-log-path"
    public static let activeProxyCatLogLivenessFileName = ".active-proxycat-log.fifo"
    public static let profileIndexFileName = "index.json"

    /// Posted by RuntimeSettings when the user changes a runtime
    /// preference *other than* log level (or when log level changes
    /// alongside another field). Subscribers (ExtensionEnvironment)
    /// react by asking the running tunnel to re-read
    /// runtime_settings.json and hot-apply via the heavyweight reload
    /// path (command socket).
    public static let runtimeSettingsDidChange = Notification.Name("io.proxycat.RuntimeSettings.didChange")

    /// Posted after a recording-level change is persisted, so iCloud can sync it.
    public static let runtimeLogLevelDidChange = Notification.Name("io.proxycat.RuntimeSettings.logLevelDidChange")

    /// Posted by HostSettingsStore whenever the user changes a
    /// host-only preference. Subscribers (ExtensionEnvironment) react by
    /// re-applying the relevant configuration to the
    /// NETunnelProviderManager (e.g. on-demand rules).
    public static let hostSettingsDidChange = Notification.Name("io.proxycat.HostSettings.didChange")
}
