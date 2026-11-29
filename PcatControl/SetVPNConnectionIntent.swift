import AppIntents

@available(iOS 18.0, *)
struct SetVPNConnectionIntent: SetValueIntent {
    static let title: LocalizedStringResource = "ProxyCat VPN"
    typealias Action = @MainActor @Sendable (Bool) async throws -> Void

    @Parameter(title: "Connected") var value: Bool
    @Dependency(key: "setVPNConnection") private var setConnection: Action

    @MainActor
    func perform() async throws -> some IntentResult {
        try await setConnection(value)
        return .result()
    }
}

// NetworkExtension preferences belong to the containing app. Run the intent
// there in the background, including when it needs a cold launch.
@available(iOS 18.0, *)
@available(iOSApplicationExtension, unavailable)
extension SetVPNConnectionIntent: ForegroundContinuableIntent {}
