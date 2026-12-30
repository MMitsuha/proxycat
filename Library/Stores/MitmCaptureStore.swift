import Foundation

/// Metadata-only events are distinct from the explicitly started recorder.
public struct HTTPSDiagnostic: Decodable, Identifiable, Sendable {
    public let id: UInt64
    public let host, phase, result: String
    public let timeMs, durationUs: UInt64
    public var date: Date { Date(timeIntervalSince1970: Double(timeMs) / 1_000) }
}

public struct CaptureSession: Decodable, Identifiable, Sendable {
    public let id: UUID
    public let startedMs: UInt64
    public let stopped: String?
    public let entries: [CaptureSummary]
    public let bytes: Int64
}

public struct SavedCapture: Decodable, Identifiable, Sendable {
    public let id: UUID
    public let startedMs: UInt64
    public let count: Int
    public let bytes: Int64
    public var date: Date { Date(timeIntervalSince1970: Double(startedMs) / 1_000) }
}

public struct CaptureSummary: Decodable, Identifiable, Sendable {
    public let index: Int
    public let method, url: String
    public let status: Int?
    public let elapsedMs: UInt64
    public var id: Int { index }
    public var destination: String {
        guard var parts = URLComponents(string: url) else { return "—" }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "—"
    }
}

public struct CaptureRecord: Decodable, Sendable {
    public struct Message: Decodable, Sendable {
        public let headers: [[String]]
        public let bodyBase64: Data
        public let bytes: UInt64
        public let truncated: Bool
        public var preview: String {
            var lines = headers.compactMap { $0.count == 2 ? $0[0] + ": " + $0[1] : nil }
            if !bodyBase64.isEmpty {
                lines.append("")
                lines.append(String(data: bodyBase64, encoding: .utf8) ?? bodyBase64.base64EncodedString())
            }
            if truncated { lines.append("…") }
            return lines.joined(separator: "\n")
        }
    }
    public let request: Message
    public let upstreamRequest, originResponse, response: Message?
}

@MainActor
public struct MitmCaptureStore {
    private let transport: any ControllerTransport

    public init(transport: any ControllerTransport) {
        self.transport = transport
    }

    private func send(_ method: String, _ path: String, body: Data? = nil) async throws -> Data {
        let request = ControllerHTTPRequest(method: method, path: path, contentType: "application/json", body: body)
        let response = try await transport.sendControllerRequest(request, timeout: 8)
        guard response.isSuccess else { throw ProfileError.httpStatus(response.status) }
        return response.body
    }

    private func read<T: Decodable>(_ path: String) async throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: await send("GET", path))
    }

    public func events() async throws -> [HTTPSDiagnostic] { try await read("/scripts/logs") }
    public func current() async throws -> CaptureSession? { try await read("/capture") }
    public func saved() async throws -> [SavedCapture] { try await read("/capture/saved") }
    public func archived(_ id: UUID) async throws -> CaptureSession {
        try await read("/capture/saved/" + id.uuidString)
    }
    public func detail(session: UUID, index: Int, saved: Bool) async throws -> CaptureRecord {
        try await read((saved ? "/capture/saved/" : "/capture/") + session.uuidString + "/" + String(index))
    }
    public func start(host: String) async throws {
        let options = try JSONEncoder().encode(["host": host])
        _ = try await send("POST", "/capture", body: options)
    }
    public func stop(_ id: UUID) async throws { _ = try await send("POST", "/capture/" + id.uuidString + "/stop") }
    public func save(_ id: UUID) async throws { _ = try await send("POST", "/capture/" + id.uuidString + "/save") }
    public func clear(_ id: UUID, saved: Bool) async throws {
        _ = try await send("DELETE", (saved ? "/capture/saved/" : "/capture/") + id.uuidString)
    }
}
