import AppIntents

@available(iOS 18.0, *)
struct SetVPNConnectionIntent: SetValueIntent {
    static let title: LocalizedStringResource = "ProxyCat VPN"
    static let isDiscoverable: Bool = false

    typealias Action = @MainActor @Sendable (Bool) async throws -> Void

    @Parameter(title: "Connected") var value: Bool
    @Dependency(key: "setVPNConnection") private var setConnection: Action

    /// iOS 26+ replacement for ForegroundContinuableIntent: keeps the
    /// system from performing the intent in an extension process.
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { .foreground(.dynamic) }

    @MainActor
    func perform() async throws -> some IntentResult {
        try await setConnection(value)
        return .result()
    }
}
