import SwiftUI
import WidgetKit

@main
struct ProxyCatControls: WidgetBundle {
    var body: some Widget {
        if #available(iOS 18.0, *) {
            VPNControl()
        }
    }
}

@available(iOS 18.0, *)
private struct VPNControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: TunnelActivity.controlKind, provider: Provider()) { connected in
            ControlWidgetToggle("ProxyCat VPN", isOn: connected, action: SetVPNConnectionIntent()) { isOn in
                Label(isOn ? "Connected" : "Disconnected", image: "ProxyCatFace")
                    .controlWidgetActionHint(isOn ? "Disconnect" : "Connect")
            }
        }
        .displayName("ProxyCat VPN")
        .description("Connect or disconnect using the selected profile.")
    }

    private struct Provider: ControlValueProvider {
        var previewValue: Bool { false }

        func currentValue() async throws -> Bool {
            guard let url = TunnelActivity.fileURL else { throw CocoaError(.fileReadNoPermission) }
            return try TunnelActivity.isRunning(at: url)
        }
    }
}
