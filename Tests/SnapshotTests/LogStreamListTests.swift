import SwiftUI
import Testing
import UIKit
@testable import ApplicationLibrary
@testable import Library

@Suite @MainActor struct LogStreamListTests {
    @Test func followingSurvivesTrimmingFilteringAndClearing() async throws {
        let stream = LogStreamData()
        let root = LogStreamList(
            stream: stream, query: "", isPaused: false, selectedLevel: .info,
            visibleLevels: [.info], isConnected: true, onResetLevels: {}
        )
        let host = UIHostingController(rootView: root)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }

        let entries = (0 ..< 900).map { LogEntry(level: .info, message: "Entry \($0)") }
        for offset in stride(from: 0, through: 100, by: 10) {
            stream.visible = Array(entries[offset ..< offset + 800])
            host.view.layoutIfNeeded()
            await Task.yield()
            stream.visible = [entries[offset]]
            host.view.layoutIfNeeded()
            await Task.yield()
        }
        stream.visible = []
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        stream.visible = Array(entries.suffix(80))
        // Wait for actual layout, including the lazy stack's size estimates.
        for _ in 0 ..< 100 {
            try await Task.sleep(for: .milliseconds(20))
            if let scroll = scrollView(in: host.view), scroll.contentSize.height > scroll.bounds.height,
               scroll.bounds.maxY - scroll.adjustedContentInset.bottom >= scroll.contentSize.height - 2 {
                return
            }
        }
        Issue.record("The log stream did not resume following after Clear")
    }

    @Test func deinitAfterDetachDoesNotDisableBufferingForNewModel() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int {
                lock.lock()
                defer { lock.unlock() }
                value += 1
                return value
            }
        }
        let counter = Counter()
        let client = CommandClient(interval: .milliseconds(10), send: { _, _ in
            let tick = counter.next()
            let json = """
            {"epoch":"e1","up":0,"down":0,"upTotal":0,"downTotal":0,"connections":0,\
            "resident":0,"available":0,"cursor":\(tick),\
            "logs":[{"id":\(tick),"level":1,"time":1700000000000000000,"message":"line \(tick)"}]}
            """
            return ControllerHTTPResponse(status: 200, body: Data(json.utf8))
        })
        let environment = ExtensionEnvironment(profile: .shared, commandClient: client)

        var oldModel: LogViewModel? = LogViewModel()
        oldModel?.bind(to: environment)
        oldModel?.detach()

        let newModel = LogViewModel()
        newModel.bind(to: environment)

        oldModel = nil
        try await Task.sleep(for: .milliseconds(30))

        client.connect()
        defer {
            newModel.detach()
            client.disconnect()
        }

        for _ in 0 ..< 100 {
            try await Task.sleep(for: .milliseconds(20))
            if !client.logs.isEmpty {
                return
            }
        }
        Issue.record("LogViewModel.deinit disabled log buffering on the shared CommandClient after detach()")
    }

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}
