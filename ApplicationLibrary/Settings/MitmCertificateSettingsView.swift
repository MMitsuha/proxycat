import Library
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct MitmCertificateSettingsView: View {
    @State private var certificateStatus: MitmCertificateStatus = .missing
    @State private var certificateError: String?
    @State private var certificateShareItem: ShareFileItem?
    @State private var isPreparingCertificate = false

    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Form {
            Section {
                LabeledContent("Status") {
                    MitmCertificateStatusLabel(status: certificateStatus)
                        .font(.caption.weight(.medium))
                }

                if !certificateStatus.fingerprint.isEmpty {
                    LabeledContent {
                        Text(verbatim: certificateStatus.fingerprint)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    } label: { Text(verbatim: "SHA-256") }
                }
                Button {
                    installCertificate()
                } label: {
                    HStack {
                        Label("Install Certificate", systemImage: "square.and.arrow.down")
                        if isPreparingCertificate {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(isPreparingCertificate)

                Button {
                    Task { await refreshCertificateStatus() }
                } label: {
                    Label("Refresh Status", systemImage: "arrow.clockwise")
                }
            } footer: {
                Text(certificateStatus.footer)
            }
        }
        .proxyCatForm()
        .navigationTitle("MITM Certificate")
        .task {
            await refreshCertificateStatus()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await refreshCertificateStatus() }
        }
        .sheet(item: $certificateShareItem) { item in
            ShareSheet(url: item.url)
        }
        .errorAlert($certificateError, title: "Certificate install failed")
    }

    private func refreshCertificateStatus() async {
        if let status = try? await Self.loadStatus(createIfNeeded: false) {
            certificateStatus = status
        } else {
            certificateStatus = .init(kind: .invalid, url: nil)
        }
    }

    private func installCertificate() {
        isPreparingCertificate = true
        Task {
            defer { isPreparingCertificate = false }
            do {
                let status = try await Self.loadStatus(createIfNeeded: true)
                certificateStatus = status
                if let url = status.url { openCertificate(url) }
            } catch {
                certificateError = error.localizedDescription
            }
        }
    }

    private func openCertificate(_ url: URL) {
        #if os(macOS)
        if !NSWorkspace.shared.open(url) {
            certificateShareItem = ShareFileItem(url: url)
        }
        #else
        UIApplication.shared.open(url, options: [:]) { opened in
            guard !opened else { return }
            Task { @MainActor in
                certificateShareItem = ShareFileItem(url: url)
            }
        }
        #endif
    }

    private static func loadStatus(createIfNeeded: Bool) async throws -> MitmCertificateStatus {
        try await Task.detached(priority: .userInitiated) {
            let info = try SurgeCertificate.status(createIfNeeded: createIfNeeded)
            guard let url = info.url else { return .missing }
            return MitmCertificateStatus(
                kind: info.trusted ? .trusted : .notTrusted,
                url: url,
                fingerprint: info.fingerprint
            )
        }.value
    }
}

private struct MitmCertificateStatus: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case missing
        case notTrusted
        case trusted
        case invalid
    }

    var kind: Kind
    var url: URL?
    var fingerprint = ""

    static let missing = MitmCertificateStatus(kind: .missing, url: nil)

    var title: LocalizedStringKey {
        switch kind {
        case .missing: return "Not Created"
        case .notTrusted: return "Not Trusted"
        case .trusted: return "Trusted"
        case .invalid: return "Invalid"
        }
    }

    var systemImage: String {
        switch kind {
        case .missing: "circle.dashed"
        case .notTrusted: "exclamationmark.shield"
        case .trusted: "checkmark.shield.fill"
        case .invalid: "xmark.shield"
        }
    }

    var tint: Color {
        switch kind {
        case .missing: .secondary
        case .notTrusted: .orange
        case .trusted: .green
        case .invalid: .red
        }
    }

    var footer: LocalizedStringKey {
        switch kind {
        case .missing:
            return "Create and install the local root CA before using MITM HTTPS rewriting."
        case .notTrusted:
            #if os(macOS)
            return "Import the certificate into your login keychain using Keychain Access, then set its trust for Secure Sockets Layer (SSL)."
            #else
            return "After opening the certificate, install the downloaded profile in iOS Settings > General > VPN & Device Management, then enable full trust in Settings > General > About > Certificate Trust Settings."
            #endif
        case .trusted:
            return "The local certificate is trusted. Only approved Surge hostnames are eligible for HTTPS rewriting."
        case .invalid:
            return "The local certificate could not be verified. HTTPS rewriting is unavailable."
        }
    }
}

private struct MitmCertificateStatusLabel: View {
    let status: MitmCertificateStatus

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.systemImage)
                .accessibilityHidden(true)
            Text(status.title)
        }
        .foregroundStyle(status.tint)
    }
}
