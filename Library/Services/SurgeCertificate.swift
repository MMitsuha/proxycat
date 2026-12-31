import Foundation
import Security

/// Meow owns the private identity. Only the public CA and a local TLS probe
/// chain cross the bridge, and neither is installed as a trust anchor here.
public enum SurgeCertificate {
    public struct Status: Sendable {
        public let url: URL?
        public let fingerprint: String
        public let trusted: Bool
    }

    struct Identity: Decodable {
        let pem, sha256: String
        let self_signed: Bool
    }

    public static func status(createIfNeeded: Bool) throws -> Status {
        try status(in: FilePath.coreDirectory.appendingPathComponent("Private", isDirectory: true),
                   createIfNeeded: createIfNeeded,
                   identity: { try CoreBridge.call("surge.identity", ["create": $0]) },
                   probe: { try CoreBridge.call("surge.probe") })
    }

    static func status(in directory: URL, createIfNeeded: Bool,
                       identity: (Bool) throws -> Identity, probe: () throws -> String) throws -> Status {
        let fm = FileManager.default
        let file = directory.appendingPathComponent("identity.json")
        let missing = Status(url: nil, fingerprint: "", trusted: false)
        guard try itemType(directory.deletingLastPathComponent()) != .typeSymbolicLink else {
            throw CocoaError(.fileReadNoPermission)
        }
        if let kind = try itemType(directory) {
            guard kind == .typeDirectory else { throw CocoaError(.fileReadNoPermission) }
        } else {
            guard createIfNeeded else { return missing }
            try fm.createPrivateDirectory(at: directory)
        }
        let existing = try itemType(file)
        if existing == nil && !createIfNeeded { return missing }
        guard existing == nil || existing == .typeRegular else { throw CocoaError(.fileReadNoPermission) }

        // The native generator atomically publishes a new inode. Protect its
        // parent before generation and verify the actual file afterwards.
        try protect(directory, mode: 0o700)
        let ca = try identity(existing == nil)
        guard try itemType(file) == .typeRegular else { throw CocoaError(.fileReadNoPermission) }
        try protect(file, mode: 0o600)

        guard ca.self_signed, let certificates = decodePEM(ca.pem), certificates.count == 1,
              (SecCertificateCopyData(certificates[0]) as Data).sha256Hex == ca.sha256 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let url = directory.appendingPathComponent("meow-ca.crt")
        if let kind = try itemType(url), kind != .typeRegular { throw CocoaError(.fileWriteNoPermission) }
        let pem = Data(ca.pem.utf8)
        if (try? SurgeModule.read(url, limit: pem.count)) != pem {
            try pem.write(to: url, options: .atomic)
        }
        let trusted = (try? probe()).map { systemTrust($0, ca: certificates[0]) } ?? false
        return Status(url: url, fingerprint: ca.sha256, trusted: trusted)
    }

    private static func itemType(_ url: URL) throws -> FileAttributeType? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let type = attributes[.type] as? FileAttributeType else { throw CocoaError(.fileReadUnknown) }
            return type
        } catch where error.isFileNotFound {
            return nil
        }
    }

    private static func protect(_ url: URL, mode: Int) throws {
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: mode]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        let fm = FileManager.default
        try fm.setAttributes(attributes, ofItemAtPath: url.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = url
        try target.setResourceValues(values)
        let actual = try fm.attributesOfItem(atPath: url.path)
        guard actual[.posixPermissions] as? Int == mode,
              try target.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw CocoaError(.fileWriteNoPermission)
        }
        // Simulator volumes accept the protection attribute but do not
        // report the iOS device protection class on readback. Always set
        // it above and require a matching class on actual iOS devices.
        #if os(iOS) && !targetEnvironment(simulator)
        guard actual[.protectionKey] as? FileProtectionType == .completeUntilFirstUserAuthentication else {
            throw CocoaError(.fileWriteNoPermission)
        }
        #endif
    }

    private static func decodePEM(_ pem: String) -> [SecCertificate]? {
        let begin = "-----BEGIN CERTIFICATE-----"
        var blocks = pem.components(separatedBy: "-----END CERTIFICATE-----")
        guard blocks.removeLast().trimmed.isEmpty else { return nil }
        var result = [SecCertificate]()
        for block in blocks {
            let text = block.trimmed
            guard text.hasPrefix(begin),
                  let data = Data(base64Encoded: text.dropFirst(begin.count).split(whereSeparator: \.isWhitespace).joined()),
                  let certificate = SecCertificateCreateWithData(nil, data as CFData),
                  SecCertificateCopyData(certificate) as Data == data else { return nil }
            result.append(certificate)
        }
        return result
    }

    private static func systemTrust(_ pem: String, ca: SecCertificate) -> Bool {
        guard let chain = decodePEM(pem), chain.count == 2, CFEqual(chain[1], ca) else { return false }
        let policy = SecPolicyCreateSSL(true, "verify.proxycat.test" as CFString)
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(chain as CFArray, policy, &trust) == errSecSuccess,
              let trust, SecTrustSetNetworkFetchAllowed(trust, false) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil),
              let evaluated = SecTrustCopyCertificateChain(trust) as? [SecCertificate] else { return false }
        return evaluated.elementsEqual(chain, by: { CFEqual($0, $1) })
    }

    public static func requireTrustIfNeeded() throws {
        _ = try verifiedGrant()
    }

    static func verifiedGrant() throws -> String? {
        let settings = RuntimeSettings.loadSnapshot(at: FilePath.runtimeSettingsFilePath)
        return try requireTrustIfNeeded(file: FilePath.moduleFilePath, profileID: settings.activeProfileID) {
            try status(createIfNeeded: false)
        }
    }

    @discardableResult
    static func requireTrustIfNeeded(file: URL, profileID: UUID?, certificate: () throws -> Status) throws -> String? {
        let active = try SurgeCatalog.load(file).filter { $0.enabled && ($0.profileID == nil || $0.profileID == profileID) }
        guard !active.isEmpty else { return nil }
        let catalog = try SurgeCatalog.encode(active)
        let review = try SurgeCatalog.review(catalog, profileID: profileID)
        guard review.needsHTTPS else { return nil }
        guard let profileID else { throw ModuleStoreError.changed }
        let verified = try certificate()
        try validate(verified, for: active)
        // Never reopen the catalog after the probe. Rust compares this exact
        // approval to the candidate it actually loaded for start or reload.
        return try CoreBridge.call("surge.grant", [
            "catalog": try JSONSerialization.jsonObject(with: catalog),
            "profileID": profileID.uuidString,
            "caFingerprint": verified.fingerprint
        ])
    }

    static func validate(_ status: Status?, for active: [SurgeModule]) throws {
        let approvals = active.filter(\.allowHTTPS)
        guard let status, status.trusted, status.url != nil, status.fingerprint.utf8.count == 64,
              status.fingerprint.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !approvals.isEmpty, approvals.allSatisfy({ $0.caFingerprint == status.fingerprint }) else {
            throw ModuleStoreError.certificate
        }
    }
}
