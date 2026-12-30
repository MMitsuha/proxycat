import Library
import SwiftUI

struct AdvancedSettingsView: View {
    var body: some View {
        let v = CoreBridge.version

        Form {
            Section("Diagnostics") {
                ProxyCatNavigationRow(title: "Network Diagnostics", systemImage: "waveform.path.ecg",
                                      accessibilityID: "settings.networkDiagnostics") {
                    NetworkDiagnosticsView()
                }
                LabeledContent("App Group") {
                    Text(AppConfiguration.appGroupID)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Extension Bundle") {
                    Text(AppConfiguration.extensionBundleID)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                copyableRow("Version", value: v?.version ?? "—")
                copyableRow("Commit", value: v?.commit ?? "—", mono: true)
                copyableRow("Runtime", value: v?.rust ?? "—", mono: true)
                copyableRow("Platform", value: v?.target ?? "—", mono: true)
            } header: {
                Text(verbatim: "meow-rs")
            }

            bundledAssetsSection
        }
        .proxyCatForm()
        .navigationTitle("Diagnostics")
    }

    @ViewBuilder
    private var bundledAssetsSection: some View {
        let assets = BundledAssets.all
        Section {
            if assets.isEmpty {
                Text("No assets bundled with this build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(assets) { asset in
                    LabeledContent(LocalizedStringKey(asset.displayName)) {
                        HStack(spacing: 6) {
                            Text(label(for: asset.kind))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(.secondary.opacity(0.15), in: Capsule())
                                .foregroundStyle(.secondary)
                            Text(ByteFormatter.fileSize(asset.bundledSize))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            Text("Bundled Assets")
        } footer: {
            if assets.isEmpty {
                Text("Drop GeoIP / GeoSite / MMDB files into BundledAssets/geo/ and an external-ui directory at BundledAssets/ui/, then re-run xcodegen and rebuild to embed them at compile time.")
            } else {
                Text("Embedded in the app at compile time and copied to the working directory on first run. They survive Clear Cache and are not re-downloaded by meow-rs.")
            }
        }
    }

    private func label(for kind: BundledAsset.Kind) -> String {
        switch kind {
        case .geo: return "GEO"
        case .externalUI: return "UI"
        }
    }

    @ViewBuilder
    private func copyableRow(_ label: LocalizedStringKey, value: String, mono: Bool = false) -> some View {
        LabeledContent(label) {
            Text(value)
                .font(mono ? .system(.caption, design: .monospaced) : .caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        }
    }
}
