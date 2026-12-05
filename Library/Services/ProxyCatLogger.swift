import Foundation
import os

public final class ProxyCatLogger: @unchecked Sendable {
    private let logger: Logger
    private let category: String

    public init(subsystem: String, category: String) {
        self.logger = Logger(subsystem: subsystem, category: category)
        self.category = category
    }

    public func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
        ProxyCatLogPersistence.shared.append(level: .debug, category: category, message: message)
    }

    public func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
        ProxyCatLogPersistence.shared.append(level: .info, category: category, message: message)
    }

    public func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
        ProxyCatLogPersistence.shared.append(level: .warning, category: category, message: message)
    }

    public func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
        ProxyCatLogPersistence.shared.append(level: .error, category: category, message: message)
    }
}
