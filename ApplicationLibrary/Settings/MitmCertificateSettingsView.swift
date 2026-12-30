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
        if let status = try? await MitmCertificateInspector.loadStatus(createIfNeeded: false) {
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
                let status = try await MitmCertificateInspector.loadStatus(createIfNeeded: true)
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
}
