import Foundation
@preconcurrency import Network
import os

enum WebConfigHTTPError: Error, Equatable {
    case badRequest(String)
    case tooLarge
    case timedOut
    case notImplemented(String)

    var response: WebConfigHTTPResponse {
        switch self {
        case .tooLarge: .jsonError("Request body is too large", status: 413)
        case .badRequest(let message): .jsonError(message, status: 400)
        case .timedOut: .jsonError("Request timed out", status: 408)
        case .notImplemented(let message): .jsonError(message, status: 501)
        }
    }
}

struct WebConfigHTTPRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
}

struct WebConfigHTTPResponse: Sendable {
    var status: Int
    var headers: [String: String]
    var body: Data

    static func json<T: Encodable>(_ value: T, status: Int = 200) -> Self {
        do {
            return Self(
                status: status,
                headers: ["Content-Type": "application/json; charset=utf-8"],
                body: try JSONEncoder().encode(value)
            )
        } catch {
            return Self.jsonError("Could not encode response", status: 500)
        }
    }

    static func jsonError(_ message: String, status: Int) -> Self {
        Self(
            status: status,
            headers: ["Content-Type": "application/json; charset=utf-8"],
            body: (try? JSONEncoder().encode(["error": message])) ?? Data()
        )
    }

    private static func text(
        _ body: String,
        contentType: String,
        extraHeaders: [String: String] = [:]
    ) -> Self {
        var headers = extraHeaders
        headers["Content-Type"] = "\(contentType); charset=utf-8"
        return Self(status: 200, headers: headers, body: Data(body.utf8))
    }

    static func html(_ text: String) -> Self {
        self.text(
            text,
            contentType: "text/html",
            extraHeaders: [
                "Content-Security-Policy": "default-src 'self'; style-src 'self'; script-src 'self'; connect-src 'self'; frame-ancestors 'none'",
            ]
        )
    }

    static func css(_ text: String) -> Self {
        self.text(text, contentType: "text/css")
    }

    static func javascript(_ text: String) -> Self {
        self.text(text, contentType: "text/javascript")
    }

    static func empty(status: Int) -> Self {
        Self(status: status, headers: [:], body: Data())
    }

    var serialized: Data {
        var allHeaders = headers
        // RFC 9110 forbids Content-Length on 204 No Content responses;
        // strict clients may treat the response as malformed.
        if status != 204 {
            allHeaders["Content-Length"] = String(body.count)
        }
        allHeaders["Connection"] = "close"
        allHeaders["Cache-Control"] = "no-store"
        allHeaders["Referrer-Policy"] = "no-referrer"
        allHeaders["X-Content-Type-Options"] = "nosniff"
        allHeaders["X-Frame-Options"] = "DENY"
        let head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            + allHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\r\n")
            + "\r\n\r\n"
        return Data(head.utf8) + body
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Response"
        }
    }
}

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

enum WebConfigHTTP {
    struct ParsedHead: Equatable, Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let bodyLength: Int
    }

    static func readRequest(
        from connection: NWConnection,
        deadline: WebConfigConnectionDeadline? = nil,
        timeout: Duration = .seconds(WebConfigHTTPServerLimits.requestTimeoutSeconds),
        maxHeaderBytes: Int = WebConfigHTTPServerLimits.maxHeaderBytes,
        maxBodyBytes: Int = WebConfigHTTPServerLimits.maxBodyBytes
    ) async throws -> WebConfigHTTPRequest {
        let ownedDeadline = deadline == nil
            ? WebConfigConnectionDeadline(connection: connection, timeout: timeout)
            : nil
        defer { ownedDeadline?.cancel() }
        let activeDeadline = deadline ?? ownedDeadline!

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

    static func parseRequestHead(
        _ headerData: Data,
        maxBodyBytes: Int = WebConfigHTTPServerLimits.maxBodyBytes
    ) throws -> ParsedHead {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            throw WebConfigHTTPError.badRequest("Headers are not UTF-8")
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            throw WebConfigHTTPError.badRequest("Missing request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw WebConfigHTTPError.badRequest("Malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])

        var headers: [String: String] = [:]
        var contentLengthCount = 0
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { continue }
            if name == "transfer-encoding" {
                throw WebConfigHTTPError.notImplemented("Transfer-Encoding is not supported")
            }
            if name == "content-length" {
                contentLengthCount += 1
                guard contentLengthCount == 1 else {
                    throw WebConfigHTTPError.badRequest("Duplicate Content-Length header")
                }
            }
            headers[name] = value
        }

        let bodyLength: Int
        if let rawLength = headers["content-length"] {
            guard !rawLength.isEmpty,
                  rawLength.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 })
            else {
                throw WebConfigHTTPError.badRequest("Invalid Content-Length header")
            }
            guard let parsed = Int(rawLength), parsed <= maxBodyBytes else {
                throw WebConfigHTTPError.tooLarge
            }
            bodyLength = parsed
        } else {
            bodyLength = 0
        }

        let targetString = target.hasPrefix("http://") || target.hasPrefix("https://")
            ? target
            : "http://localhost\(target)"
        guard let components = URLComponents(string: targetString) else {
            throw WebConfigHTTPError.badRequest("Malformed request target")
        }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] {
            query[item.name] = item.value ?? ""
        }
        let path = components.path.isEmpty ? "/" : components.path
        return ParsedHead(
            method: method,
            path: path,
            query: query,
            headers: headers,
            bodyLength: bodyLength
        )
    }

    static func send(
        _ response: WebConfigHTTPResponse,
        to connection: NWConnection,
        deadline: WebConfigConnectionDeadline? = nil,
        timeout: Duration = .seconds(WebConfigHTTPServerLimits.requestTimeoutSeconds)
    ) async throws {
        let ownedDeadline = deadline == nil
            ? WebConfigConnectionDeadline(connection: connection, timeout: timeout)
            : nil
        defer { ownedDeadline?.cancel() }
        let activeDeadline = deadline ?? ownedDeadline!

        guard !activeDeadline.didTimeOut else {
            throw WebConfigHTTPError.timedOut
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let attempt = ContinuationAttempt<Void>(continuation)
            let token = activeDeadline.registerTimeoutHandler {
                attempt.finish(.failure(WebConfigHTTPError.timedOut))
            }
            connection.send(
                content: response.serialized,
                completion: .contentProcessed { error in
                    activeDeadline.clearTimeoutHandler(token)
                    if activeDeadline.didTimeOut {
                        attempt.finish(.failure(WebConfigHTTPError.timedOut))
                    } else if let error {
                        attempt.finish(.failure(error))
                    } else {
                        attempt.finish(.success(()))
                    }
                }
            )
        }
    }

    private static func receive(
        from connection: NWConnection,
        maximum: Int,
        deadline: WebConfigConnectionDeadline
    ) async throws -> Data {
        guard !deadline.didTimeOut else {
            throw WebConfigHTTPError.timedOut
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let attempt = ContinuationAttempt<Data>(continuation)
            let token = deadline.registerTimeoutHandler {
                attempt.finish(.failure(WebConfigHTTPError.timedOut))
            }
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximum) { data, _, _, error in
                deadline.clearTimeoutHandler(token)
                if deadline.didTimeOut {
                    attempt.finish(.failure(WebConfigHTTPError.timedOut))
                } else if let error {
                    attempt.finish(.failure(error))
                } else if let data, !data.isEmpty {
                    attempt.finish(.success(data))
                } else {
                    attempt.finish(.success(Data()))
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

enum WebConfigHTTPServerLimits {
    static let maxBodyBytes = 2 * 1024 * 1024
    static let maxHeaderBytes = 64 * 1024
    static let maxConcurrentConnections = 8
    static let requestTimeoutSeconds = 20
}
