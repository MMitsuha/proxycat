import SwiftUI
import Testing
import UIKit
@testable import ApplicationLibrary
import Library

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

    private func scrollView(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child) { return scroll }
        }
        return nil
    }
}
