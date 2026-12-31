#if os(macOS)
import AppKit
import Library
import SwiftUI

struct VPNMenuBarLabel: View {
    static let showRatesKey = "io.proxycat.menuBar.showRates"

    let environment: ExtensionEnvironment
    @AppStorage(Self.showRatesKey) private var showRates = false

    var body: some View {
        let connected = environment.profile.isConnected
        let traffic = showRates && connected && environment.commandClient.isConnected
            ? environment.commandClient.traffic : nil
        Image(nsImage: Self.statusImage(connected: connected, traffic: traffic))
            .accessibilityLabel(Text("ProxyCat"))
            .accessibilityValue(Text(verbatim: accessibilityValue(traffic)))
            .accessibilityIdentifier("vpnMenu.statusItem")
            .task { await environment.bootstrap() }
    }

    private func accessibilityValue(_ traffic: TrafficSnapshot?) -> String {
        let status = environment.profile.statusDescription
        guard let traffic else { return status }
        return [status, String(localized: "Download"), ByteFormatter.rate(traffic.down),
                String(localized: "Upload"), ByteFormatter.rate(traffic.up)].joined(separator: " ")
    }

    // MenuBarExtra uses the image's intrinsic size. Draw both rows into a
    // single template so changing rates never moves adjacent status items.
    private nonisolated static func statusImage(connected: Bool, traffic: TrafficSnapshot?) -> NSImage {
        guard let base = NSImage(named: "ProxyCatFace") else { return NSImage() }
        let config = NSImage.SymbolConfiguration(pointSize: 18, weight: connected ? .black : .regular)
        let cat = base.withSymbolConfiguration(config) ?? base
        cat.isTemplate = true
        guard let traffic else { return cat }

        let down = "↓ " + compactRate(traffic.down)
        let up = "↑ " + compactRate(traffic.up)
        let size = NSSize(width: ceil(cat.size.width) + 62, height: 22)
        let image = NSImage(size: size, flipped: false) { rect in
            cat.draw(at: NSPoint(x: 0, y: (rect.height - cat.size.height) / 2),
                     from: .zero, operation: .sourceOver, fraction: 1)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 9, weight: .medium),
                .foregroundColor: NSColor.black
            ]
            let x = ceil(cat.size.width) + 4
            down.draw(at: NSPoint(x: x, y: 10.5), withAttributes: attributes)
            up.draw(at: NSPoint(x: x, y: 0.5), withAttributes: attributes)
            return true
        }
        image.isTemplate = true
        return image
    }

    private nonisolated static func compactRate(_ bytes: Int64) -> String {
        var value = Double(max(0, bytes))
        let units = ["B", "KiB", "MiB", "GiB", "TiB", "PiB", "EiB"]
        var index = 0
        while value >= 1024 && index < units.count - 1 {
            value /= 1024
            index += 1
        }
        let number = String(format: value < 10 && index > 0 ? "%.1f" : "%.0f", value)
        return number + " " + units[index] + "/s"
    }
}
#endif
