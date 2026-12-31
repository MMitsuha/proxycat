import CryptoKit
import Darwin
import Foundation

extension Error {
    var isFileNotFound: Bool {
        if let error = self as? CocoaError {
            return error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile
        }
        if let error = self as? POSIXError {
            return error.code == .ENOENT
        }
        return false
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

func numericHostAddress(from address: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
        return nil
    }
    return String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}

extension DateFormatter {
    static func posixLocal(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = pattern
        return formatter
    }
}

extension FileManager {
    func createPrivateDirectory(at url: URL) throws {
        try createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try protectPrivateItem(at: url, mode: 0o700, verify: false)
    }

    func protectPrivateItem(at url: URL, mode: Int, verify: Bool = false) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: mode]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try setAttributes(attributes, ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(values)
        guard verify else { return }
        let actual = try attributesOfItem(atPath: url.path)
        guard actual[.posixPermissions] as? Int == mode,
              try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Simulator volumes accept the protection attribute but do not
        // report the iOS device protection class on readback. Always set
        // it above and require a matching class on actual iOS devices.
        #if os(iOS) && !targetEnvironment(simulator)
        guard actual[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication else {
            throw CocoaError(.fileWriteNoPermission)
        }
        #endif
    }
}

#if os(iOS)
private struct UncheckedFileCoordinator: @unchecked Sendable {
    let value: NSFileCoordinator
}
#endif

extension NSFileCoordinator {
    static func coordinateRead<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        try coordinate(writing: false, at: url, body)
    }

    static func coordinateWrite<T>(at url: URL, _ body: (URL) throws -> T) throws -> T {
        try coordinate(writing: true, at: url, body)
    }

    /// On iOS, guards every file coordination with an expiring background
    /// assertion and cancels the coordinator immediately if the OS signals
    /// suspension, preventing `0xdead10cc` kills on shared App Group or
    /// iCloud files.
    private static func coordinate<T>(
        writing: Bool,
        at url: URL,
        _ body: (URL) throws -> T
    ) throws -> T {
        let coordinator = NSFileCoordinator()
        #if os(iOS)
        let cancellable = UncheckedFileCoordinator(value: coordinator)
        return try ExpiringActivityGate.perform(
            reason: "ProxyCat File Coordination",
            onExpire: { cancellable.value.cancel() }
        ) { _ in
            try perform(coordinator: coordinator, writing: writing, at: url, body)
        }
        #else
        return try perform(coordinator: coordinator, writing: writing, at: url, body)
        #endif
    }

    private static func perform<T>(
        coordinator: NSFileCoordinator,
        writing: Bool,
        at url: URL,
        _ body: (URL) throws -> T
    ) throws -> T {
        var coordinationError: NSError?
        var result = Result<T, Error>.failure(CocoaError(writing ? .fileWriteUnknown : .fileReadUnknown))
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

    /// Validates that the URL uses `http` or `https` and has a non-empty host,
    /// returning the lowercased scheme or throwing `ProfileError.invalidURL`.
    func validatedHTTPScheme() throws -> String {
        guard let scheme = scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host, !host.isEmpty
        else {
            throw ProfileError.invalidURL
        }
        return scheme
    }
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
