import Foundation
import Testing
@testable import Library

@MainActor
struct MitmCaptureStoreTests {
    final class Transport: ControllerTransport {
        var requests: [ControllerHTTPRequest] = []
        var body = "null"
        var status = 200
        func sendControllerRequest(_ request: ControllerHTTPRequest, timeout: TimeInterval) async throws -> ControllerHTTPResponse {
            requests.append(request)
            return ControllerHTTPResponse(status: status, body: Data(body.utf8))
        }
    }

    @Test func captureIsExplicitAndScopedToSessionID() async throws {
        let transport = Transport()
        let store = MitmCaptureStore(transport: transport)
        #expect(try await store.current() == nil)
        #expect(transport.requests.first?.method == "GET")
        try await store.start(host: "api.example.test")
        let input = try #require(transport.requests.last?.body)
        #expect(try JSONDecoder().decode([String: String].self, from: input)["host"] == "api.example.test")
        let id = UUID()
        transport.body = """
        {"id":"\(id)","started_ms":123,"stopped":null,"bytes":55,"entries":[
          {"index":2,"method":"GET","url":"https://api.example.test/path?token=private","status":200,"elapsed_ms":4}
        ]}
        """
        let entry = try #require(try await store.current()?.entries.first)
        #expect(entry.destination == "https://api.example.test/path")
        try await store.stop(id)
        try await store.save(id)
        try await store.clear(id, saved: false)
        try await store.clear(id, saved: true)
        #expect(transport.requests.suffix(4).map(\.path) == [
            "/capture/\(id)/stop", "/capture/\(id)/save", "/capture/\(id)", "/capture/saved/\(id)"
        ])
    }

    @Test func onlyFetchBodyOnDetailAndFailOnDeniedControl() async throws {
        let transport = Transport()
        let store = MitmCaptureStore(transport: transport)
        transport.body = """
        {"request":{"headers":[["X-Test","one"]],"body_base64":"aGk=","bytes":2,"truncated":false}}
        """
        let detail = try await store.detail(session: UUID(), index: 1, saved: false)
        #expect(detail.request.preview == "X-Test: one\n\nhi")
        #expect(detail.response == nil)
        transport.status = 401
        await #expect(throws: (any Error).self) { try await store.start(host: "") }
    }
}
