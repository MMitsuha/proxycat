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
        ProfileTip(
            message: "In Add Node, use Add to Group to put the new node in an existing proxy group when you save."
        ),
        ProfileTip(
            message: "To find a faster node, run the stopwatch test in Proxies, then set Sort nodes to Lowest latency first."
        ),
        ProfileTip(
            message: "In Proxies, switch to Providers and choose Update all providers from the … menu to refresh their node lists together."
        ),
        ProfileTip(
            message: "In the Dashboard’s Latency Test, the dots show up to 12 recent results for each site. The newest result is on the right."
        ),
        ProfileTip(
            message: "After connecting the VPN once, use Auto Connect in Settings to choose when the VPN connects or disconnects based on the Wi-Fi network name."
        ),
        ProfileTip(
            message: "To review an earlier VPN session, open Logs and use the archive box button to find Saved Logs."
        ),
        ProfileTip(
            message: "Already have YAML text? Open the + menu in Profiles, choose New / Paste YAML, then enter a name and paste the text. Saving validates it with mihomo."
        ),
        ProfileTip(
            message: "Search Connections by domain or proxy name. To end just one active connection, open its details and choose Close connection."
        ),
        ProfileTip(
            message: "To keep existing connections open when switching nodes, turn off Close connections on switch in the … menu on the Groups tab in Proxies."
        ),
        ProfileTip(
            message: "Use the pause button in Logs to freeze the live list while you read. Press it again to return to live updates."
        ),
        ProfileTip(
            message: "To copy matching log lines, search or filter by level in Logs, then choose Copy All from the … menu."
        ),
        ProfileTip(
            message: "Open Statistics to compare daily uploads and downloads over the last 7, 14, or 30 days."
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
