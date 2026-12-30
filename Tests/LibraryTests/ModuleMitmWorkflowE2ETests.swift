import Foundation
import Testing
@testable import Library

@MainActor
struct ModuleMitmWorkflowE2ETests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var file: URL { root.appendingPathComponent("surge.json") }
    private let fingerprint = String(repeating: "a", count: 64)

    private func approved(_ hosts: String, profileID: UUID? = nil) -> SurgeModule {
        var module = SurgeModule(profileID: profileID)
        module.source = "[MITM]\nhostname = " + hosts
        module.enabled = true
        module.allowHTTPS = true
        module.caFingerprint = fingerprint
        return module
    }

    @Test func savedGrantsMustMatchTrustedIdentityAndCurrentSource() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var trusted = false
        let store = ModuleStore(file: file, certificate: {
            .init(url: root.appendingPathComponent("meow-ca.crt"), fingerprint: fingerprint, trusted: trusted)
        })
        var module = approved("example.test")
        #expect(throws: Error.self) { try store.save(module) }
        trusted = true
        for invalid in ["", "bogus", String(repeating: "b", count: 64)] {
            module.caFingerprint = invalid
            #expect(throws: Error.self) { try store.save(module) }
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        module.caFingerprint = fingerprint
        try store.save(module)
        let snapshot = try Data(contentsOf: file)
        var edited = try #require(store.modules.first)
        edited.source = "[MITM]\nhostname = *.test"
        #expect(!edited.allowHTTPS && edited.caFingerprint.isEmpty)
        #expect(throws: Error.self) { try store.save(edited) }
        #expect(try Data(contentsOf: file) == snapshot)
        trusted = false
        try store.setEnabled(false, id: module.id)
        #expect(throws: Error.self) { try store.setEnabled(true, id: module.id) }
        #expect(ModuleStore(file: file).modules.first?.enabled == false)
    }

    @Test func removalAndReorderRevalidateRemainingGrants() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var trusted = true
        let id = UUID()
        let store = ModuleStore(file: file, certificate: {
            .init(url: file, fingerprint: fingerprint, trusted: trusted)
        })
        let block = approved("-private.test")
        let grant = approved("%APPEND% *.test", profileID: id)
        let earlier = approved("%APPEND% foo.test", profileID: id)
        try store.save(block)
        try store.save(grant)
        try store.save(earlier)
        let before = try Data(contentsOf: file)
        trusted = false
        #expect(throws: Error.self) { try store.remove(id: block.id) }
        #expect(throws: Error.self) { try store.move(fromOffsets: [2], toOffset: 1) }
        #expect(try Data(contentsOf: file) == before)
        trusted = true
        try store.move(fromOffsets: [2], toOffset: 1)
        try store.remove(id: block.id)
        let saved = ModuleStore(file: file)
        #expect(try saved.review(saved.modules, profileID: id).hosts == ["foo.test", "*.test"])
    }

    @Test func lostTrustAllowsOneAtomicRevocationWithoutRemovingPlainRules() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("surge.json")
        let id = UUID()
        var trusted = true
        let store = ModuleStore(file: file, activeProfileID: { id }, certificate: {
            .init(url: file, fingerprint: fingerprint, trusted: trusted)
        })
        var plain = SurgeModule()
        plain.source = "[Rule]\nDOMAIN,example.test,REJECT"
        plain.enabled = true
        plain.allowPolicy = true
        try store.save(plain)
        try store.save(approved("-private.test"))
        try store.save(approved("%APPEND% *.test", profileID: id))
        trusted = false
        try store.disableHTTPSModules()
        let saved = ModuleStore(file: file)
        #expect(saved.modules.count == 3)
        #expect(saved.modules.filter(\.enabled).map(\.id) == [plain.id])
        #expect(saved.modules.allSatisfy { !$0.allowHTTPS && $0.caFingerprint.isEmpty })
        let grant = try SurgeCertificate.requireTrustIfNeeded(file: file, profileID: id) {
            Issue.record("Routing-only rules must remain usable without a CA")
            throw CocoaError(.fileReadNoPermission)
        }
        #expect(grant == nil)
    }

    @Test func verifiedGrantBindsTheSelectedProfileAndPreProbeSnapshot() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let id = UUID()
        let global = approved("first.test")
        let unrelated = approved("other.test", profileID: UUID())
        let trusted = SurgeCertificate.Status(url: file, fingerprint: fingerprint, trusted: true)
        func write(_ modules: [SurgeModule]) throws {
            try JSONEncoder().encode(modules).write(to: file, options: .atomic)
        }
        func receipt(_ selected: UUID) throws -> String? {
            try SurgeCertificate.requireTrustIfNeeded(file: file, profileID: selected) { trusted }
        }
        try write([global, unrelated])
        let first = try #require(try receipt(id))
        #expect(!first.isEmpty)
        #expect(try receipt(UUID()) != first)
        var renamed = global
        renamed.name = "Display only"
        renamed.updatedAt = .now
        try write([renamed])
        #expect(try receipt(id) == first)
        var revised = global
        revised.source = "[MITM]\nhostname = second.test"
        revised.allowHTTPS = true
        revised.caFingerprint = fingerprint
        let inFlight = try SurgeCertificate.requireTrustIfNeeded(file: file, profileID: id) {
            try write([revised])
            return trusted
        }
        #expect(inFlight == first)
        #expect(try receipt(id) != first)
    }

    @Test func startupChecksOnlyActiveHTTPSGrantsAndFailsClosed() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        var disabled = approved("ignored.test")
        disabled.enabled = false
        var rule = SurgeModule()
        rule.source = "[Rule]\nDOMAIN,example.test,REJECT"
        rule.allowPolicy = true
        rule.enabled = true
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        func check(_ profileID: UUID?, _ certificate: () throws -> SurgeCertificate.Status) throws {
            try SurgeCertificate.requireTrustIfNeeded(file: file, profileID: profileID, certificate: certificate)
        }
        let mustSkip: () throws -> SurgeCertificate.Status = {
            Issue.record("Unexpected identity lookup")
            throw CocoaError(.fileNoSuchFile)
        }
        try check(id, mustSkip)
        let active = approved("active.test", profileID: id)
        try JSONEncoder().encode([active, disabled, rule]).write(to: file)
        try check(UUID(), mustSkip)
        try check(nil, mustSkip)
        #expect(throws: Error.self) { try check(id) { .init(url: nil, fingerprint: "", trusted: false) } }
        #expect(throws: Error.self) { try check(id) {
            .init(url: file, fingerprint: String(repeating: "b", count: 64), trusted: true)
        } }
        try check(id) { .init(url: file, fingerprint: fingerprint, trusted: true) }
        var unapproved = active
        unapproved.allowHTTPS = false
        try JSONEncoder().encode([unapproved]).write(to: file)
        #expect(throws: Error.self) { try check(id, mustSkip) }
        try Data("broken".utf8).write(to: file)
        #expect(throws: Error.self) { try check(id, mustSkip) }
    }

    @Test func missingIdentityDoesNotCreateFilesOrFollowLinks() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let directory = root.appendingPathComponent("Private")
        func inspect() throws -> SurgeCertificate.Status {
            try SurgeCertificate.status(in: directory, createIfNeeded: false, identity: { _ in
                Issue.record("Unexpected identity access")
                throw CocoaError(.fileNoSuchFile)
            }, probe: { throw CocoaError(.fileNoSuchFile) })
        }
        let status = try inspect()
        #expect(status.url == nil && status.fingerprint.isEmpty && !status.trusted)
        #expect(!fm.fileExists(atPath: directory.path))
        let outside = root.appendingPathComponent("outside")
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: directory, withDestinationURL: outside)
        #expect(throws: Error.self) { try inspect() }
        #expect(try fm.contentsOfDirectory(atPath: outside.path).isEmpty)
    }

    @Test func generationProtectsStorageAndNeverReplacesInvalidIdentity() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let directory = root.appendingPathComponent("Private", isDirectory: true)
        let identity = directory.appendingPathComponent("identity.json")
        let damaged = Data("{}".utf8)
        var requests: [Bool] = []
        func inspect() throws -> SurgeCertificate.Status {
            try SurgeCertificate.status(in: directory, createIfNeeded: true, identity: { create in
                requests.append(create)
                #expect(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int == 0o700)
                #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
                if create { try damaged.write(to: identity, options: .atomic) }
                return .init(pem: "not a public certificate", sha256: fingerprint, self_signed: true)
            }, probe: {
                Issue.record("Invalid public data cannot be probed")
                return ""
            })
        }
        #expect(throws: Error.self) { try inspect() }
        #expect(try fm.attributesOfItem(atPath: identity.path)[.posixPermissions] as? Int == 0o600)
        #expect(try identity.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(throws: Error.self) { try inspect() }
        #expect(requests == [true, false])
        #expect(try Data(contentsOf: identity) == damaged)
        #expect(!fm.fileExists(atPath: directory.appendingPathComponent("meow-ca.crt").path))
    }
}
