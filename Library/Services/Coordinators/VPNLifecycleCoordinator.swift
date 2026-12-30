import Foundation
import Network
import NetworkExtension

// MARK: - VPN lifecycle

/// Mirrors NEVPNStatus to the local `CommandClient`'s connect/disconnect.
/// The command client must come up while the VPN is `.connecting` so log
/// + traffic streams are available the moment the tunnel finishes
/// negotiating, and tear down cleanly when the user disconnects.
@MainActor
public final class VPNLifecycleCoordinator {
    private let profile: ExtensionProfile
    private let commandClient: CommandClient
    private var observationTask: Task<Void, Never>?
    private var pathTask: Task<Void, Never>?

    public init(profile: ExtensionProfile, commandClient: CommandClient) {
        self.profile = profile
        self.commandClient = commandClient
    }

    public func start() {
        // Honor the current state immediately for cold launches that
        // resume an already-connected VPN session.
        let initial = profile.status
        apply(initial)
        observationTask?.cancel()
        observationTask = Task { @MainActor [weak self, profile] in
            var last = initial
            for await status in Observed.values({ profile.status }) {
                guard !Task.isCancelled else { return }
                guard status != last else { continue }
                last = status
                if let state = NetworkEvent.VPNState(status) {
                    NetworkEventStore.shared.record(.vpn(state))
                }
                self?.apply(status)
            }
        }
    }

    deinit {
        observationTask?.cancel()
        pathTask?.cancel()
    }

    private func apply(_ status: NEVPNStatus) {
        // While the tunnel runs, its own monitor records path changes, even
        // when the host is suspended. Avoid counting the same change twice.
        if status == .invalid || status == .disconnected {
            if pathTask == nil {
                pathTask = Task {
                    let monitor = NWPathMonitor()
                    defer { monitor.cancel() }
                    var recorder = NetworkPathRecorder()
                    for await path in monitor {
                        guard !Task.isCancelled else { return }
                        recorder.observe(path)
                    }
                }
            }
        } else {
            pathTask?.cancel()
            pathTask = nil
        }
        switch status {
        case .connecting, .connected, .reasserting:
            commandClient.connect()
        case .disconnecting, .disconnected, .invalid:
            commandClient.disconnect()
        @unknown default:
            commandClient.disconnect()
        }
    }
}
