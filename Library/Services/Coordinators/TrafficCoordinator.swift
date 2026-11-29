import Foundation

// MARK: - Traffic

/// Records cumulative counters from extension status frames. The dashboard
/// also publishes a display-only zero when its command client disconnects.
@MainActor
public final class TrafficCoordinator {
    private let commandClient: CommandClient
    private let usageStore: DailyUsageStore

    public init(commandClient: CommandClient, usageStore: DailyUsageStore) {
        self.commandClient = commandClient
        self.usageStore = usageStore
    }

    public func start() {
        commandClient.onTrafficSample = { [weak self] snapshot, date in
            self?.usageStore.record(snapshot: snapshot, at: date)
        }
    }
}
