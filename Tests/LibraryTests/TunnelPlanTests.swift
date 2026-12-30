import Foundation
import Testing
@testable import Library

@Suite struct TunnelPlanTests {
    @Test func decodesSystemDNSAndScopedRoutes() throws {
        let decoder = JSONDecoder()
        let scoped = try decoder.decode(TunnelNetworkPlan.self, from: Data("""
            {"scoped":true,"ipv4":[{"address":"10.7.0.1","mask":"255.255.255.255"}],
             "ipv6":[{"address":"2001:db8::","bits":64}],"hideBadge":false,"installDns":false,
             "loopback":["10.7.0.1"],"dns":[]}
            """.utf8))
        #expect(scoped.scoped)
        #expect(scoped.ipv4.first?.address == "10.7.0.1")
        #expect(scoped.ipv4.first?.mask == "255.255.255.255")
        #expect(scoped.ipv6.first?.address == "2001:db8::")
        #expect(scoped.ipv6.first?.bits == 64)
        #expect(!scoped.hideBadge && !scoped.installDns)
        #expect(TunnelNetworkPlan.full.installDns)

        let disabled = try decoder.decode(TunnelNetworkPlan.self, from: Data("""
            {"scoped":false,"ipv4":[{"address":"0.0.0.0","mask":"0.0.0.0"}],
             "ipv6":[{"address":"::","bits":0}],"hideBadge":true,"installDns":false}
            """.utf8))
        #expect(!disabled.scoped && disabled.hideBadge && !disabled.installDns)
        #expect(throws: DecodingError.self) {
            _ = try decoder.decode(TunnelNetworkPlan.self, from: Data("""
                {"scoped":false,"ipv4":[],"ipv6":[],"hideBadge":false}
                """.utf8))
        }
    }

    @Test func onlySuccessfulPhysicalBindingsPermitStartup() throws {
        var uplink = TunnelUplink()
        #expect(throws: URLError.self) { try uplink.requireUsable() }
        for name in ["", "lo0", "utun7"] {
            #expect(throws: URLError.self) {
                try uplink.update(name) { _ in Issue.record("Invalid interface reached binder") }
            }
        }
        #expect(throws: URLError.self) {
            try uplink.update("en1") { _ in throw URLError(.cannotConnectToHost) }
        }
        #expect(uplink.lastBound == nil)
        #expect(throws: URLError.self) { try uplink.requireUsable() }
        try uplink.update("en1") { _ in }
        try uplink.requireUsable()
        #expect(throws: URLError.self) { try uplink.update("") { _ in } }
        #expect(!uplink.isUsable && uplink.lastBound == "en1")
        #expect(throws: URLError.self) {
            try uplink.update("en2") { _ in throw URLError(.cannotConnectToHost) }
        }
        #expect(uplink.lastBound == "en1")
        #expect(throws: URLError.self) { try uplink.requireUsable() }
        try uplink.update("en2") { _ in }
        try uplink.requireUsable()
        #expect(uplink.lastBound == "en2")
    }

    private actor Trace {
        var session: TunnelLifecycle.Session?
        var events = [String]()

        func record(_ event: String, session: TunnelLifecycle.Session? = nil) {
            if let session { self.session = session }
            events.append(event)
        }
    }

    // Simulate a detached load, NE settings callback or activity publication
    // that cannot be cancelled after it has started. Waiting on a continuation
    // makes each race deterministic without a sleep or a running VPN.
    private static let stages = ["assets", "uplink", "prepare", "routes", "pump", "services", "activity"]

    @Test(arguments: stages)
    func stopDuringStartupJoinsWorkAndRevokesPacketCallbacks(stage: String) async throws {
        let lifecycle = TunnelLifecycle()
        let trace = Trace()
        let entered = AsyncOneShot()
        let cancelled = AsyncOneShot()
        let release = AsyncOneShot()
        let startup = Task {
            try await lifecycle.start { session in
                for name in Self.stages {
                    try await session.step {
                        await trace.record(name, session: session)
                        if name == stage {
                            await withTaskCancellationHandler {
                                entered.signal()
                                await release.wait()
                            } onCancel: {
                                cancelled.signal()
                            }
                        }
                    }
                }
            } cleanup: {
                await trace.record("cleanup")
            }
        }
        await entered.wait()
        let token = try #require(await trace.session)
        #expect(token.ifActive {})
        let stop = Task { await lifecycle.stop() }
        await cancelled.wait()
        #expect(!token.ifActive { Issue.record("Stale read was scheduled") })
        let expected = Array(Self.stages.prefix { $0 != stage }) + [stage]
        #expect(await trace.events == expected)
        await #expect(throws: (any Error).self) {
            try await lifecycle.start { _ in Issue.record("Overlapping start") } cleanup: {}
        }
        let otherStop = Task { await lifecycle.stop() }
        release.signal()
        await stop.value
        await otherStop.value
        await #expect(throws: CancellationError.self) { try await startup.value }
        #expect(await trace.events == expected + ["cleanup"])
        try await lifecycle.start { next in
            #expect(next.ifActive {})
            #expect(!token.ifActive {})
        } cleanup: {}
        await lifecycle.stop()
    }

    @Test func stopRevokesReadAndWriteBeforeCleanupSuspends() async throws {
        let lifecycle = TunnelLifecycle()
        let trace = Trace()
        let cleaning = AsyncOneShot()
        let release = AsyncOneShot()
        try await lifecycle.start { session in
            await trace.record("running", session: session)
        } cleanup: {
            cleaning.signal()
            await release.wait()
            await trace.record("stopped")
        }
        let token = try #require(await trace.session)
        let callback: @Sendable () -> Bool = { token.ifActive {} }
        #expect(callback())
        let stop = Task { await lifecycle.stop() }
        await cleaning.wait()
        #expect(!callback())
        await #expect(throws: (any Error).self) {
            try await lifecycle.start { _ in Issue.record("Started during cleanup") } cleanup: {}
        }
        release.signal()
        await stop.value
        #expect(!callback())
        #expect(await trace.events == ["running", "stopped"])
    }

    @Test func startupFailureCleansUpOnce() async throws {
        let lifecycle = TunnelLifecycle()
        let trace = Trace()
        await #expect(throws: URLError.self) {
            try await lifecycle.start { session in
                await trace.record("prepare", session: session)
                throw URLError(.cannotConnectToHost)
            } cleanup: {
                await trace.record("cleanup")
            }
        }
        let old = try #require(await trace.session)
        #expect(!old.ifActive {})
        await lifecycle.stop()
        #expect(await trace.events == ["prepare", "cleanup"])
    }
}
