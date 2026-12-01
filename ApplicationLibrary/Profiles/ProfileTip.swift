import SwiftUI

struct ProfileTip: Sendable {
    let message: LocalizedStringResource
    var yaml: String? = nil

    static let visibilityKey = "io.proxycat.profiles.showTips"

    static let all: [Self] = [
        ProfileTip(
            message: "You can add the following rules to route push notifications through the proxy:",
            yaml: """
                - DOMAIN-SUFFIX,push.apple.com,PROXY
                - DOMAIN-SUFFIX,akadns.net,PROXY
                """
        ),
        ProfileTip(
            message: "Use GeoIP DAT data with the low-memory loader by adding these options at the top level of your YAML.",
            yaml: """
                geodata-mode: true
                geodata-loader: memconservative
                """
        ),
    ]
}

struct ProfileTipRow: View {
    let tip: ProfileTip

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ProxyCatIconTile(systemImage: "lightbulb", tint: .orange)
                Text("Tip")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            Text(tip.message)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)

            if let yaml = tip.yaml {
                Text(verbatim: yaml)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
