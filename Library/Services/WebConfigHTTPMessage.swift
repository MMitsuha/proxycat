import Foundation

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

enum WebConfigHTTPServerLimits {
    static let maxBodyBytes = 2 * 1024 * 1024
    static let maxHeaderBytes = 64 * 1024
    static let maxConcurrentConnections = 8
    static let requestTimeoutSeconds = 20
}

enum WebConfigHTTP {
    struct ParsedHead: Equatable, Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let bodyLength: Int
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
}
