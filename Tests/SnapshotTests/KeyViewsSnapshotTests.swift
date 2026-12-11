import Foundation
import SwiftUI
import Testing
@testable import ApplicationLibrary
@testable import Library

/// Golden-image coverage of the key localized components across the five
/// shipped languages, including right-to-left Arabic. These goldens catch
/// layout damage from longer translations — truncated labels, overlapping
/// rows, collapsed cards — that functional tests cannot see.
///
/// Scope note: only views that survive an offscreen `ImageRenderer` pass
/// are goldened here. `List`/`Form`/`ScrollView` based screens (Settings,
/// Profiles, Dashboard) render as placeholders offscreen, so their layout
/// stays guarded by the per-language `PcatUITests` runs instead.
///
/// Each `xcodebuild` run only processes the locale the host app launched
/// with; `tools/snapshots.sh` loops the languages and re-invokes the
/// suite per locale. Re-record after intentional UI changes, or when a
/// simulator-runtime update shifts font rendering:
///
/// ```
/// PROXYCAT_UPDATE_SNAPSHOTS=1 tools/snapshots.sh
/// ```
///
/// then review the images under `Tests/SnapshotTests/Goldens` and commit.
@Suite @MainActor struct KeyViewsSnapshotTests {
    let locale: String

    init() throws {
        // Direct Xcode runs use the host language. The script supplies the
        // requested language independently of what the host actually loaded.
        locale = ProcessInfo.processInfo.environment["PROXYCAT_SNAPSHOT_LANGUAGE"] ?? Snapshot.launchLanguage
        try #require(Snapshot.locales.contains(locale))
        try #require(locale == Snapshot.launchLanguage, "Expected \(locale), host loaded \(Snapshot.launchLanguage)")
    }

    // MARK: - Components

    @Test("Empty state")
    func emptyState() throws {
        try Snapshot.assertSnapshot(
            named: "ProxyCatEmptyState", locale: locale, size: CGSize(width: 390, height: 420)
        ) {
            ProxyCatEmptyState(
                title: "No profiles",
                systemImage: "doc.text",
                description: "Import a YAML config or paste one in."
            )
        }
    }

    @Test("Tip card")
    func tipCard() throws {
        try Snapshot.assertSnapshot(
            named: "ProfileTipRow", locale: locale, size: CGSize(width: 390, height: 240)
        ) {
            ProfileTipRow(tip: ProfileTip.all[0])
                .padding()
        }
    }

    @Test("Navigation row")
    func navigationRow() throws {
        try Snapshot.assertSnapshot(
            named: "ProxyCatNavigationRow", locale: locale, size: CGSize(width: 390, height: 120)
        ) {
            ProxyCatNavigationRow(title: "Auto Connect", systemImage: "wifi.circle", tint: .blue) {
                EmptyView()
            }
            .padding()
        }
    }

    @Test func missingNavigationTitleFailsComparison() {
        func row(title: LocalizedStringKey) -> CGImage {
            Snapshot.render(locale: locale, size: CGSize(width: 390, height: 120)) {
                ProxyCatNavigationRow(title: title, systemImage: "wifi.circle", tint: .blue) { EmptyView() }
                    .padding()
            }
        }
        #expect(!Snapshot.compare(row(title: ""), row(title: "Auto Connect")).passed)
    }

    /// The provider name and summary are the longest localized strings a
    /// card carries, so this doubles as the width-stress case.
    @Test("Provider card")
    func providerCard() throws {
        let store = ProxiesStore(
            transport: StubTransport(),
            defaults: UserDefaults(suiteName: "io.proxycat.snapshots.\(UUID().uuidString)")!
        )
        let provider = try JSONDecoder().decode(
            ProxyProvider.self,
            from: Data(
                """
                {"name":"示例订阅 Example Subscription — 机场中转节点","vehicleType":"Fallback",\
                "proxies":[{"name":"东京 01","type":"ss","history":[],"extra":{}}],\
                "updatedAt":1796083200}
                """
                .utf8
            )
        )
        try Snapshot.assertSnapshot(
            named: "ProxyProviderCard", locale: locale, size: CGSize(width: 390, height: 220)
        ) {
            ProxyProviderCard(provider: provider, store: store, search: "", order: .qualityDescending, showCards: true)
        }
    }
}

/// Returns an empty body for every controller request; snapshots only need
/// the store to exist, never to talk to a kernel.
@MainActor
private final class StubTransport: ControllerTransport {
    func sendControllerRequest(
        _ request: ControllerHTTPRequest, timeout: TimeInterval
    ) async throws -> ControllerHTTPResponse {
        ControllerHTTPResponse(status: 200, body: Data("{}".utf8))
    }
}
