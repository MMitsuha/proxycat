import Foundation
import Network

/// Each continuous monitor owns one recorder. A new monitor establishes a
/// baseline without inferring a transition across an observation gap.
public struct NetworkPathRecorder: Sendable {
    private let store: NetworkEventStore
    private var last: NetworkEvent.Path?
    private var loss: UUID?

    public init(store: NetworkEventStore = .shared) {
        self.store = store
    }

    public mutating func observe(_ path: NWPath) {
        guard let state = NetworkEvent.Path(path) else {
            last = nil
            loss = nil
            return
        }
        observe(state)
    }

    mutating func observe(_ state: NetworkEvent.Path, at date: Date = Date()) {
        defer { last = state }
        guard let last, state != last else { return }
        let id = store.record(.path(from: last, to: state, recoveredLoss: state.isAvailable ? loss : nil), at: date)
        if state.isAvailable {
            loss = nil
        } else if last.isAvailable, state == .unavailable {
            loss = id
        }
    }
}

extension NetworkEvent.Path {
    init?(_ path: NWPath) {
        let state: NetworkEvent.Path
        switch path.status {
        case .unsatisfied: state = .unavailable
        case .requiresConnection: state = .requiresConnection
        case .satisfied:
            // A path can use more than one transport. Do not pick a fictitious
            // primary interface based on the order of availableInterfaces.
            let interfaces: [NetworkEvent.Path] = [
                path.usesInterfaceType(.wifi) ? .wifi : nil,
                path.usesInterfaceType(.cellular) ? .cellular : nil,
                path.usesInterfaceType(.wiredEthernet) ? .wired : nil
            ].compactMap { $0 }
            state = interfaces.count > 1 ? .multiple : interfaces.first ?? .other
        @unknown default:
            return nil
        }
        self = state
    }
}
