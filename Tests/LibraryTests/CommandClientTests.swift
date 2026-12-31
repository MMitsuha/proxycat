import Foundation
import Testing
@testable import Library

@MainActor
@Suite struct CommandClientTests {
    /// Exercise the live polling loop, including its detached request and
    /// decoding work, without touching a user's running extension.
    private final class Fixture: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [(String, Int)] = []
        private var cursor = 0
        private var failNext = false
        private var refusal = ""

        var paths: [String] { lock.withLock { requests.map(\.0) } }
        func interrupt() { lock.withLock { failNext = true } }
        func reject(_ message: String) { lock.withLock { refusal = message } }

        func send(_ request: ControllerHTTPRequest, _ timeout: Int) throws -> ControllerHTTPResponse {
            try lock.withLock {
                requests.append((request.path, timeout))
                guard request.path.hasPrefix("/proxycat/status") else {
                    if request.path == "/proxycat/reload", !refusal.isEmpty {
                        return .init(status: 409, body: Data(refusal.utf8))
                    }
                    return .init(status: 204, body: Data())
                }
                if failNext {
                    failNext = false
                    throw URLError(.timedOut)
                }
                let count = request.path.contains("?since=") ? 250 : 0
                let lines = (1..<(count + 1)).map { index in
                    let id = cursor + index
                    return #"{"id":\#(id),"level":2,"time":1778566353000000000,"message":"\#(id)"}"#
                }
                cursor += max(1, count)
                let json = """
                {"epoch":"epoch","up":1,"down":2,"upTotal":123,"downTotal":456,"connections":3,
                 "resident":4567,"available":890,"cursor":\(cursor),"logs":[\(lines.joined(separator: ","))]}
                """
                return .init(status: 200, body: Data(json.utf8))
            }
        }

        func timeout(for path: String) -> Int? { lock.withLock { requests.first { $0.0 == path }?.1 } }
    }

    private func wait(until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !ready() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(3)) }
        try #require(ready())
    }

    @Test func logsRequireVisibilityAndFreshCursorAndKeepOnlyNewestLines() async throws {
        let fixture = Fixture()
        let client = CommandClient(interval: .milliseconds(10), send: fixture.send)
        client.connect()
        defer { client.disconnect() }
        try await wait { client.isConnected }
        #expect(fixture.paths.allSatisfy { $0 == "/proxycat/status" })
        #expect(client.traffic.counterEpoch == "epoch")
        #expect(client.memory == MemoryStats(resident: 4567, available: 890))
        client.enableLogBuffering()
        try await wait { client.logs.count == CommandClient.maxLogBuffer }
        let last = try #require(client.logs.last.flatMap { Int($0.message) })
        #expect(client.logs.first?.message == String(last - CommandClient.maxLogBuffer + 1))
        #expect(client.logs.first?.timestamp.timeIntervalSince1970 == 1_778_566_353)
        client.setAppActive(false)
        let before = fixture.paths.count
        try await wait { fixture.paths.count >= before + 3 }
        #expect(fixture.paths.suffix(2).allSatisfy { $0 == "/proxycat/status" })
        #expect(client.logs.last?.message == String(last))
        client.clearLogs()
        client.setAppActive(true)
        try await wait { !client.logs.isEmpty }
        #expect((client.logs.first.flatMap { Int($0.message) } ?? 0) > last + 1)
        client.disableLogBuffering()
        #expect(client.logs.isEmpty)
    }

    @Test func clearingDuringARequestDiscardsThePendingBatch() async throws {
        let fixture = Fixture()
        let gate = DispatchSemaphore(value: 0)
        let client = CommandClient(interval: .milliseconds(10)) { request, timeout in
            let reply = try fixture.send(request, timeout)
            if request.path == "/proxycat/status?since=1" {
                _ = gate.wait(timeout: .now() + 3)
            }
            return reply
        }
        client.enableLogBuffering()
        client.connect()
        defer { gate.signal(); client.disconnect() }
        try await wait { fixture.paths.contains("/proxycat/status?since=1") }
        client.clearLogs()
        gate.signal()
        try await wait { !client.logs.isEmpty }
        #expect((client.logs.first.flatMap { Int($0.message) } ?? 0) > 251)
        #expect(fixture.paths.prefix(3).last == "/proxycat/status")
    }

    @Test func retryAndDisconnectNeverEmitDisplayZerosAsSamples() async throws {
        let fixture = Fixture()
        let client = CommandClient(interval: .milliseconds(10), send: fixture.send)
        var samples: [TrafficSnapshot] = []
        client.onTrafficSample = { sample, _ in samples.append(sample) }
        client.connect()
        defer { client.disconnect() }
        try await wait { client.isConnected }
        fixture.interrupt()
        try await wait { client.connectionState == .connecting }
        #expect(client.traffic == .zero)
        #expect(client.memory == .zero)
        try await wait { client.isConnected }
        client.disconnect()
        let count = samples.count
        try await Task.sleep(for: .milliseconds(30))
        #expect(samples.count == count && count >= 2)
        #expect(samples.allSatisfy { $0.upTotal == 123 })
        #expect(client.connectionState == .disconnected)
        #expect(client.trafficSampleDate == .distantPast)
    }

    @Test func reloadAndLogLevelUsePrivateRoutesAndPreserveRefusals() async throws {
        let fixture = Fixture()
        let client = CommandClient(interval: .seconds(1), send: { request, timeout in
            if request.path == "/proxycat/reload" {
                #expect(request.method == "POST")
                #expect(request.body == Data("verified-grant".utf8))
            } else {
                #expect(request.body == nil)
            }
            return try fixture.send(request, timeout)
        }, verifiedGrant: { "verified-grant" })
        client.connect()
        defer { client.disconnect() }
        try await wait { client.isConnected }
        try await client.refreshLogLevel()
        try await client.reload()
        #expect(fixture.timeout(for: "/proxycat/log-level") == 5000)
        #expect(fixture.timeout(for: "/proxycat/reload") == 120_000)
        fixture.reject("RELOAD_MEMORY")
        await #expect(throws: ReloadMemoryError.self) { try await client.reload() }
        fixture.reject("ROUTES_RECONNECT")
        do {
            try await client.reload()
            Issue.record("Expected a reconnect refusal")
        } catch { #expect((error as NSError).domain == "ProxyCat.TunnelRouting") }
        fixture.reject("invalid target")
        do {
            try await client.reload()
            Issue.record("Expected a validation error")
        } catch { #expect(error.localizedDescription.contains("invalid target")) }
    }

    @Test func failedTrustCheckPreventsReloadIPC() async throws {
        let fixture = Fixture()
        let client = CommandClient(interval: .seconds(1), send: fixture.send, verifiedGrant: {
            throw ModuleStoreError.certificate
        })
        client.connect()
        defer { client.disconnect() }
        try await wait { client.isConnected }
        await #expect(throws: ModuleStoreError.certificate) { try await client.reload() }
        #expect(!fixture.paths.contains("/proxycat/reload"))
    }
}
