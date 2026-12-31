import CryptoKit
import Darwin
import Foundation
import os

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

#if os(iOS)
private final class FileCoordinationBox<T: Sendable>: @unchecked Sendable {
    let coordinator = NSFileCoordinator()
    private let state = OSAllocatedUnfairLock(initialState: State())

    private struct State {
        var started = false
        var finished = false
        var result: Result<T, Error> = .failure(CancellationError())
    }

    func tryBegin() -> Bool {
        state.withLock { s in
            guard !s.started else { return false }
            s.started = true
            return true
        }
    }

    func finish(_ result: Result<T, Error>) {
        state.withLock { s in
            s.result = result
            s.finished = true
        }
    }

    func expire() -> Bool {
        let action: Int = state.withLock { s in
            if !s.started {
                s.started = true
                s.finished = true
                s.result = .failure(CancellationError())
                return 1
            }
            return s.finished ? 0 : 2
        }
        if action == 2 {
            coordinator.cancel()
        }
        return action == 1
    }

    func takeResult() -> Result<T, Error> {
        state.withLock(\.result)
    }
}
#endif

extension NSFileCoordinator {
    static func coordinateRead<T: Sendable>(at url: URL, _ body: @escaping @Sendable (URL) throws -> T) throws -> T {
        try coordinate(writing: false, at: url, body)
    }

    static func coordinateWrite<T: Sendable>(at url: URL, _ body: @escaping @Sendable (URL) throws -> T) throws -> T {
        try coordinate(writing: true, at: url, body)
    }

    /// On iOS, guards every file coordination with an expiring background
    /// assertion and cancels the coordinator immediately if the OS signals
    /// suspension, preventing `0xdead10cc` kills on shared App Group or
    /// iCloud files.
    private static func coordinate<T: Sendable>(
        writing: Bool,
        at url: URL,
        _ body: @escaping @Sendable (URL) throws -> T
    ) throws -> T {
        #if os(iOS)
        let box = FileCoordinationBox<T>()
        let done = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "ProxyCat File Coordination") { expired in
            if expired {
                if box.expire() {
                    done.signal()
                }
                return
            }
            guard box.tryBegin() else { return }
            box.finish(Result { try perform(coordinator: box.coordinator, writing: writing, at: url, body) })
            done.signal()
        }
        done.wait()
        return try box.takeResult().get()
        #else
        return try perform(coordinator: NSFileCoordinator(), writing: writing, at: url, body)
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
