import AppIntents

/// Connects or disconnects the VPN from a Home Screen widget button.
///
/// The system must perform this intent in the containing app: the
/// `setVPNConnection` dependency is registered there (see `ProxyCatApp`)
/// because NetworkExtension preferences belong to the app process.
/// Without a foreground-capable execution mode the system may perform
/// the intent inside the widget extension, where resolving the
/// dependency fails silently — the same routing the Control widget's
/// `SetVPNConnectionIntent` gets via ForegroundContinuableIntent.
struct ProxyCatToggleVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "ProxyCat VPN"
    static let description = IntentDescription("Connect or disconnect using the selected profile.")

    typealias Action = @MainActor @Sendable (Bool) async throws -> Void

    @Parameter(title: "Connected") var connected: Bool
    @Dependency(key: "setVPNConnection") private var setConnection: Action

    /// iOS 26+ replacement for ForegroundContinuableIntent: keeps the
    /// system from performing the intent in an extension process.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.dynamic) }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await setConnection(connected)
        return .result()
    }
}

// iOS 18–25 routing equivalent (deprecated but functional on 26+).
@available(iOS 18.0, *)
@available(iOSApplicationExtension, unavailable)
extension ProxyCatToggleVPNIntent: ForegroundContinuableIntent {}