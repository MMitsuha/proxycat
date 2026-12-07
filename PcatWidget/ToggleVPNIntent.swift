import AppIntents

/// Connects or disconnects the VPN from a Home Screen widget button.
///
/// The widget extension only encodes the intent; the system performs it
/// in the containing app, where the `setVPNConnection` dependency is
/// registered (see `ProxyCatApp`). NetworkExtension preferences belong
/// to the app process, so the toggle cannot run in the extension.
struct ProxyCatToggleVPNIntent: AppIntent {
    static let title: LocalizedStringResource = "ProxyCat VPN"
    static let description = IntentDescription("Connect or disconnect using the selected profile.")

    typealias Action = @MainActor @Sendable (Bool) async throws -> Void

    @Parameter(title: "Connected") var connected: Bool
    @Dependency(key: "setVPNConnection") private var setConnection: Action

    @MainActor
    func perform() async throws -> some IntentResult {
        try await setConnection(connected)
        return .result()
    }
}