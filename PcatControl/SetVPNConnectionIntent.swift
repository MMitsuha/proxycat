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
