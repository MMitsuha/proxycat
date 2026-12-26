import CryptoKit
import Darwin
import Foundation

extension Error {
    var isFileNotFound: Bool {
        guard let error = self as? CocoaError else { return false }
        return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
    }

    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}

extension POSIXError {
    static var currentErrno: POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension FileManager {
    func createPrivateDirectory(at url: URL) throws {
        var directory = url
        try createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
    }
}

extension NSFileCoordinator {
    static func coordinateRead<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        try coordinate(writing: false, at: url, body)
    }

    static func coordinateWrite<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        try coordinate(writing: true, at: url, body)
    }

    private static func coordinate<T>(writing: Bool, at url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinationError: NSError?
        var result = Result<T, Error>.failure(CocoaError(writing ? .fileWriteUnknown : .fileReadUnknown))
        let coordinator = NSFileCoordinator()
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError) { location in
                result = Result { try body(location) }
            }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { location in
                result = Result { try body(location) }
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}

extension UserDefaults {
    func decodeJSON<T: Decodable>(_ type: T.Type, forKey key: String, default fallback: T) -> T {
        data(forKey: key).flatMap { try? JSONDecoder().decode(type, from: $0) } ?? fallback
    }

    func encodeJSON<T: Encodable>(_ value: T, forKey key: String) {
        if let data = try? JSONEncoder().encode(value) { set(data, forKey: key) }
    }
}

extension URLSessionConfiguration {
    static func ephemeralNoStorage(requestTimeout: TimeInterval, resourceTimeout: TimeInterval? = nil) -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.configureNoStorage(requestTimeout: requestTimeout, resourceTimeout: resourceTimeout)
        return configuration
    }

    func configureNoStorage(requestTimeout: TimeInterval, resourceTimeout: TimeInterval? = nil) {
        httpCookieStorage = nil
        httpShouldSetCookies = false
        urlCredentialStorage = nil
        urlCache = nil
        timeoutIntervalForRequest = requestTimeout
        timeoutIntervalForResource = resourceTimeout ?? requestTimeout
    }
}

extension URL {
    var isYAMLFile: Bool { ["yaml", "yml"].contains(pathExtension.lowercased()) }
}

extension StringProtocol {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

extension Sequence where Element: Hashable {
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}

extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

extension Data {
    var sha256Data: Data { Data(SHA256.hash(data: self)) }
    var sha256Hex: String { SHA256.hash(data: self).hexString }
    var sha256Base64: String { sha256Data.base64EncodedString() }
}
