import Library
import SwiftUI

struct MitmCertificateStatus: Equatable, Sendable {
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

struct MitmCertificateStatusLabel: View {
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

enum MitmCertificateInspector {
    static func loadStatus(
        createIfNeeded: Bool,
        priority: TaskPriority = .userInitiated
    ) async throws -> MitmCertificateStatus {
        try await Task.detached(priority: priority) {
            try status(createIfNeeded: createIfNeeded)
        }.value
    }

    static func status(createIfNeeded: Bool) throws -> MitmCertificateStatus {
        let info = try SurgeCertificate.status(createIfNeeded: createIfNeeded)
        guard let url = info.url else { return .missing }
        return MitmCertificateStatus(kind: info.trusted ? .trusted : .notTrusted, url: url, fingerprint: info.fingerprint)
    }
}
