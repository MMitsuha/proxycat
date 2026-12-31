import Foundation
@preconcurrency import Network
import os

/// Single cancellable deadline timer shared across the entire lifecycle of one
/// `NWConnection` (both request reading and response sending). Cancelling the
/// deadline on completion frees the timer immediately; expiring cancels the
/// connection and wakes any in-flight receive or send continuation.
final class WebConfigConnectionDeadline: @unchecked Sendable {
    private struct State {
        var timedOut = false
        var cancelled = false
        var nextHandlerID: UInt64 = 0
        var activeHandlerID: UInt64?
        var activeHandler: (@Sendable () -> Void)?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let timer: DispatchSourceTimer

    var didTimeOut: Bool {
        state.withLock(\.timedOut)
    }

    init(
        connection: NWConnection,
        timeout: Duration = .seconds(WebConfigHTTPServerLimits.requestTimeoutSeconds),
        queue: DispatchQueue = .global(qos: .userInitiated)
    ) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        self.timer = timer

        let nanos = timeout.components.seconds * 1_000_000_000
            + timeout.components.attoseconds / 1_000_000_000
        let interval = DispatchTimeInterval.nanoseconds(Int(clamping: max(0, nanos)))
        timer.schedule(deadline: .now() + interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let action: (shouldCancelConnection: Bool, handler: (@Sendable () -> Void)?) = self.state.withLock { s in
                guard !s.cancelled, !s.timedOut else { return (false, nil) }
                s.timedOut = true
                let handler = s.activeHandler
                s.activeHandler = nil
                s.activeHandlerID = nil
                return (true, handler)
            }
            guard action.shouldCancelConnection else { return }
            connection.cancel()
            action.handler?()
        }
        timer.resume()
    }

    func registerTimeoutHandler(_ handler: @escaping @Sendable () -> Void) -> UInt64? {
        let result: (id: UInt64?, alreadyTimedOut: Bool) = state.withLock { s in
            if s.timedOut {
                return (nil, true)
            }
            s.nextHandlerID &+= 1
            let id = s.nextHandlerID
            s.activeHandlerID = id
            s.activeHandler = handler
            return (id, false)
        }
        if result.alreadyTimedOut {
            handler()
            return nil
        }
        return result.id
    }

    func clearTimeoutHandler(_ id: UInt64?) {
        guard let id else { return }
        state.withLock { s in
            guard s.activeHandlerID == id else { return }
            s.activeHandlerID = nil
            s.activeHandler = nil
        }
    }

    func cancel() {
        let shouldCancel = state.withLock { s -> Bool in
            guard !s.cancelled else { return false }
            s.cancelled = true
            s.activeHandlerID = nil
            s.activeHandler = nil
            return true
        }
        if shouldCancel {
            timer.cancel()
        }
    }

    deinit {
        cancel()
    }
}

extension WebConfigHTTP {
    static func readRequest(
        from connection: NWConnection,
        deadline: WebConfigConnectionDeadline? = nil,
        timeout: Duration = .seconds(WebConfigHTTPServerLimits.requestTimeoutSeconds),
        maxHeaderBytes: Int = WebConfigHTTPServerLimits.maxHeaderBytes,
        maxBodyBytes: Int = WebConfigHTTPServerLimits.maxBodyBytes
    ) async throws -> WebConfigHTTPRequest {
        try await withOwnedDeadline(deadline, connection: connection, timeout: timeout) { activeDeadline in
            let headerDelimiter = Data("\r\n\r\n".utf8)
            let maxBufferedForHeaders = maxHeaderBytes + headerDelimiter.count
            var buffer = Data()
            let headerEnd: Range<Data.Index>

            while true {
                let remaining = maxBufferedForHeaders - buffer.count
                guard remaining > 0 else {
                    throw WebConfigHTTPError.tooLarge
                }
                let chunk = try await receive(
                    from: connection,
                    maximum: min(32 * 1024, remaining),
                    deadline: activeDeadline
                )
                guard !chunk.isEmpty else {
                    throw WebConfigHTTPError.badRequest("Connection closed before headers")
                }
                let previousCount = buffer.count
                buffer.append(chunk)
                let searchOffset = max(0, previousCount - (headerDelimiter.count - 1))
                let searchStart = buffer.index(buffer.startIndex, offsetBy: searchOffset)
                if let range = buffer.range(of: headerDelimiter, options: [], in: searchStart..<buffer.endIndex) {
                    guard range.lowerBound <= maxHeaderBytes else {
                        throw WebConfigHTTPError.tooLarge
                    }
                    headerEnd = range
                    break
                }
                if buffer.count >= maxBufferedForHeaders {
                    throw WebConfigHTTPError.tooLarge
                }
            }

            let head = try parseRequestHead(
                Data(buffer[..<headerEnd.lowerBound]),
                maxBodyBytes: maxBodyBytes
            )

            var body = Data(buffer[headerEnd.upperBound...])
            while body.count < head.bodyLength {
                let chunk = try await receive(
                    from: connection,
                    maximum: min(64 * 1024, head.bodyLength - body.count),
                    deadline: activeDeadline
                )
                guard !chunk.isEmpty else {
                    throw WebConfigHTTPError.badRequest("Connection closed before body")
                }
                body.append(chunk)
            }
            if body.count > head.bodyLength {
                body = body.prefix(head.bodyLength)
            }

            return WebConfigHTTPRequest(
                method: head.method,
                path: head.path,
                query: head.query,
                headers: head.headers,
                body: body
            )
        }
    }

    static func send(
        _ response: WebConfigHTTPResponse,
        to connection: NWConnection,
        deadline: WebConfigConnectionDeadline? = nil,
        timeout: Duration = .seconds(WebConfigHTTPServerLimits.requestTimeoutSeconds)
    ) async throws {
        try await withOwnedDeadline(deadline, connection: connection, timeout: timeout) { activeDeadline in
            try await withDeadline(activeDeadline) { finish in
                connection.send(
                    content: response.serialized,
                    completion: .contentProcessed { error in
                        finish(error.map { .failure($0) } ?? .success(()))
                    }
                )
            }
        }
    }

    private static func receive(
        from connection: NWConnection,
        maximum: Int,
        deadline: WebConfigConnectionDeadline
    ) async throws -> Data {
        try await withDeadline(deadline) { finish in
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                if let error {
                    finish(.failure(error))
                } else if let data, !data.isEmpty {
                    finish(.success(data))
                } else {
                    finish(.success(Data()))
                }
            }
        }
    }

    private static func withOwnedDeadline<Value>(
        _ deadline: WebConfigConnectionDeadline?,
        connection: NWConnection,
        timeout: Duration,
        body: (WebConfigConnectionDeadline) async throws -> Value
    ) async throws -> Value {
        if let deadline {
            return try await body(deadline)
        }
        let owned = WebConfigConnectionDeadline(connection: connection, timeout: timeout)
        defer { owned.cancel() }
        return try await body(owned)
    }

    private static func withDeadline<Value: Sendable>(
        _ deadline: WebConfigConnectionDeadline,
        start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        guard !deadline.didTimeOut else {
            throw WebConfigHTTPError.timedOut
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
            let attempt = ContinuationAttempt<Value>(continuation)
            let token = deadline.registerTimeoutHandler {
                attempt.finish(.failure(WebConfigHTTPError.timedOut))
            }
            start { result in
                deadline.clearTimeoutHandler(token)
                if deadline.didTimeOut {
                    attempt.finish(.failure(WebConfigHTTPError.timedOut))
                } else {
                    attempt.finish(result)
                }
            }
        }
    }
}

/// Resumes a checked continuation at most once, whichever of the connection
/// callback and the shared connection deadline fires first.
private final class ContinuationAttempt<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    func finish(_ result: Result<Value, Error>) {
        let continuation = lock.withLock {
            defer { self.continuation = nil }
            return self.continuation
        }
        continuation?.resume(with: result)
    }
}
