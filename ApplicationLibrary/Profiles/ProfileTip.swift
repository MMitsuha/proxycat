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
        ProfileTip(
            message: "To connect directly to a domain and its subdomains, add a DOMAIN-SUFFIX rule above MATCH in your rules list.",
            yaml: "- DOMAIN-SUFFIX,example.com,DIRECT"
        ),
        ProfileTip(
            message: "Copy a node’s share link, then use Paste in Add Node to fill in its connection details."
        ),
        ProfileTip(
            message: "To update a subscription manually, turn off Automatic Updates in its profile menu and choose Update Now when you need it."
        ),
        ProfileTip(
            message: "Updating a subscription replaces its saved YAML. To keep a copy of your edits, choose Share in the profile menu before updating."
        ),
        ProfileTip(
            message: "To see why a site used a particular proxy, open its connection in Connections and check the matched rule and proxy chain."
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
                .accessibilityIdentifier("profiles.tip.message")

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
