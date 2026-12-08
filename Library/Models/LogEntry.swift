import Foundation

/// Shared wire values for mihomo events and the app's minimum recording
/// level. A silent threshold suppresses every event.
public enum LogLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3
    case silent = 4

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .debug: return String(localized: "Debug", bundle: .main)
        case .info: return String(localized: "Info", bundle: .main)
        case .warning: return String(localized: "Warning", bundle: .main)
        case .error: return String(localized: "Error", bundle: .main)
        case .silent: return String(localized: "Silent", bundle: .main)
        }
    }

    public var symbolName: String {
        switch self {
        case .debug: return "ladybug"
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle"
        case .error: return "xmark.octagon"
        case .silent: return "speaker.slash"
        }
    }

    /// Levels the display-filter chips can toggle, in ascending severity.
    /// `.silent` is excluded on purpose: it suppresses recording rather
    /// than hiding entries, so it lives only in the recording-threshold
    /// menu.
    public static var filterableCases: [LogLevel] {
        [.debug, .info, .warning, .error]
    }
}

public struct LogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let level: LogLevel
    public let message: String
    public let timestamp: Date

    public init(level: LogLevel, message: String, timestamp: Date = .init()) {
        self.id = UUID()
        self.level = level
        self.message = message
        self.timestamp = timestamp
    }

    /// Convenience initializer for the gomobile bridge: `timestampNs` is
    /// the Unix-nanoseconds value stamped on the extension side when the
    /// observable drained the event. Pass 0 (or anything ≤0) to fall
    /// back to wall-clock — covers older Go cores or unit tests that
    /// synthesize entries.
    public init(rawLevel: Int, message: String, timestampNs: Int64) {
        self.id = UUID()
        self.level = LogLevel(rawValue: rawLevel) ?? .info
        self.message = message
        if timestampNs > 0 {
            self.timestamp = Date(timeIntervalSince1970: TimeInterval(timestampNs) / 1_000_000_000)
        } else {
            self.timestamp = .init()
        }
    }
}
