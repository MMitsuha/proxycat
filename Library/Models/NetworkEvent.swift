import Foundation
import NetworkExtension

/// Only coarse state, counts and timestamps belong on disk. In particular,
/// there is no free-form field for network names, proxy names or errors.
public struct NetworkEvent: Identifiable, Codable, Equatable, Sendable {
    public enum Category: CaseIterable, Sendable {
        case network, vpn, proxy
    }

    public enum Path: String, Codable, Sendable {
        case wifi, cellular, wired, multiple, other, requiresConnection, unavailable

        var isAvailable: Bool { self != .unavailable && self != .requiresConnection }
    }

    public enum VPNState: String, Codable, Sendable {
        case connecting, connected, reasserting, disconnecting, disconnected, unconfigured

        init?(_ status: NEVPNStatus) {
            switch status {
            case .connecting: self = .connecting
            case .connected: self = .connected
            case .reasserting: self = .reasserting
            case .disconnecting: self = .disconnecting
            case .disconnected: self = .disconnected
            case .invalid: self = .unconfigured
            @unknown default: return nil
            }
        }
    }

    public enum Kind: Codable, Equatable, Sendable {
        case path(from: Path, to: Path, recoveredLoss: UUID?)
        case vpn(VPNState)
        case tunnelStartFailed, settingsUpdateFailed, autoConnectUpdateFailed
        case proxySelectionChanged(groups: Int)
        case proxyChangeFailed, proxyTestFailed

        public var category: Category {
            switch self {
            case .path: .network
            case .vpn, .tunnelStartFailed, .settingsUpdateFailed, .autoConnectUpdateFailed: .vpn
            case .proxySelectionChanged, .proxyChangeFailed, .proxyTestFailed: .proxy
            }
        }

        public var isIssue: Bool {
            switch self {
            case .path(_, let to, _): to == .unavailable
            case .tunnelStartFailed, .settingsUpdateFailed, .autoConnectUpdateFailed,
                 .proxyChangeFailed, .proxyTestFailed: true
            // A status update alone cannot distinguish a user request from a failure.
            case .vpn, .proxySelectionChanged: false
            }
        }
    }

    public let id: UUID
    public let date: Date
    public let kind: Kind

    init(_ kind: Kind, at date: Date) {
        self.id = UUID()
        self.date = date
        self.kind = kind
    }
}

public struct NetworkEventFilter: Equatable, Sendable {
    public enum Period: CaseIterable, Sendable {
        case hour, day, week, all

        func start(at now: Date) -> Date {
            switch self {
            case .hour: now.addingTimeInterval(-3600)
            case .day: now.addingTimeInterval(-86400)
            case .week: now.addingTimeInterval(-7 * 86400)
            case .all: .distantPast
            }
        }
    }

    public var period: Period = .day
    public var category: NetworkEvent.Category?
    public var issuesOnly = false

    public init() {}

    public func apply(to events: [NetworkEvent], now: Date) -> [NetworkEvent] {
        let start = period.start(at: now)
        return events.filter { event in
            event.date >= start && event.date <= now
                && (category == nil || category == event.kind.category)
                && (!issuesOnly || event.kind.isIssue)
        }
    }
}

/// The summary always describes the last 24 hours of retained observations,
/// independent of the list filters. Only matched losses and recoveries count
/// toward duration, even if history was cleared or the monitor restarted.
public struct NetworkEventSummary: Sendable {
    public let issueCount: Int
    public let pathLossCount: Int
    public let averageRecovery: TimeInterval?

    public init(events: [NetworkEvent], now: Date) {
        let recent = NetworkEventFilter().apply(to: events, now: now)
        issueCount = recent.filter(\.kind.isIssue).count
        var losses: [UUID: Date] = [:]
        for event in recent {
            if case .path(let previous, .unavailable, _) = event.kind, previous.isAvailable {
                losses[event.id] = event.date
            }
        }
        pathLossCount = losses.count
        let durations = recent.compactMap { event -> TimeInterval? in
            guard case .path(_, let path, let id?) = event.kind, path.isAvailable,
                  let start = losses[id], event.date >= start else { return nil }
            return event.date.timeIntervalSince(start)
        }
        averageRecovery = durations.isEmpty ? nil : durations.reduce(0, +) / Double(durations.count)
    }
}
