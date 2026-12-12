import Foundation
import Testing
@testable import Library

@Suite struct BundledUITests {
    @Test func updatesManagedPanelWithoutClobberingCustomizations() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let dest = root.appendingPathComponent("ui")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let asset = BundledAsset(id: "ui", kind: .externalUI, displayName: "UI", bundleURL: source,
                                 bundledSize: 0, isDirectory: true)
        func install() throws -> Bool { try BundledAssets.installDirectory(asset, at: dest, fm: fm) }
        let script = source.appendingPathComponent("app.js")
        let liveScript = dest.appendingPathComponent("app.js")
        try Data("index".utf8).write(to: source.appendingPathComponent("index.html"))
        try Data("v1".utf8).write(to: script)
        #expect(try install())
        #expect(try !install())
        try Data("v2".utf8).write(to: script)
        #expect(try install())
        #expect(try Data(contentsOf: liveScript) == Data("v2".utf8))
        try Data("custom".utf8).write(to: liveScript)
        try Data("v3".utf8).write(to: script)
        #expect(try !install())
        #expect(try Data(contentsOf: liveScript) == Data("custom".utf8))
    }

    @Test func migratesOnlyRecognizableLegacyPanelAndKeepsOriginal() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let dest = root.appendingPathComponent("ui")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: dest, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: source.appendingPathComponent("index.html"))
        let asset = BundledAsset(id: "ui", kind: .externalUI, displayName: "UI", bundleURL: source,
                                 bundledSize: 0, isDirectory: true)
        let index = dest.appendingPathComponent("index.html")
        try Data("custom".utf8).write(to: index)
        #expect(try !BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try Data(contentsOf: index) == Data("custom".utf8))
        let legacy = Data("<title>MetaCubeXD</title>".utf8)
        try Data().write(to: dest.appendingPathComponent(".gitkeep"))
        try legacy.write(to: index)
        #expect(try BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try Data(contentsOf: index) == Data("new".utf8))
        #expect(try Data(contentsOf: root.appendingPathComponent(".ui-before-upgrade/index.html")) == legacy)
    }
}

@Suite struct FilePathMarkerTests {
    private let logsDirectory = URL(fileURLWithPath: "/tmp/proxycat-current/Logs", isDirectory: true)

    @Test func prefersStoredPathWhenItStillExists() {
        let stored = "/tmp/proxycat-old/Logs/mihomo-20261124-201500.log"
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: stored,
            logsDirectory: logsDirectory,
            fileExists: { $0 == stored }
        )
        #expect(resolved == stored)
    }

    @Test func resolvesStaleContainerPathByFilename() {
        let stored = "/tmp/proxycat-old/Logs/mihomo-20261124-201500.log"
        let expected = logsDirectory.appendingPathComponent("mihomo-20261124-201500.log").path
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: stored,
            logsDirectory: logsDirectory,
            fileExists: { $0 == expected }
        )
        #expect(resolved == expected)
    }

    @Test func returnsNilWhenNeitherPathExists() {
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: "/tmp/proxycat-old/Logs/mihomo-gone.log",
            logsDirectory: logsDirectory,
            fileExists: { _ in false }
        )
        #expect(resolved == nil)
    }

    @Test func rejectsEmptyStoredPath() {
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: "",
            logsDirectory: logsDirectory,
            fileExists: { _ in true }
        )
        #expect(resolved == nil)
    }
}
