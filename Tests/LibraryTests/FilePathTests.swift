import Darwin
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

    @Test func usesPrecomputedBundleFingerprintAndProtectsCustomizations() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let dest = root.appendingPathComponent("ui")
        try fm.createDirectory(at: source.appendingPathComponent("static"), withIntermediateDirectories: true)
        let asset = BundledAsset(
            id: "ui",
            kind: .externalUI,
            displayName: "UI",
            bundleURL: source,
            bundledSize: nil,
            isDirectory: true
        )
        let index = source.appendingPathComponent("index.html")
        let script = source.appendingPathComponent("app.js")
        let css = source.appendingPathComponent("static/style.css")
        let bundleMarker = source.appendingPathComponent(BundledAssets.bundleUIMarker)
        let installedMarker = dest.appendingPathComponent(".proxycat-installed-sha256")
        let liveScript = dest.appendingPathComponent("app.js")

        try Data("index".utf8).write(to: index)
        try Data("v1".utf8).write(to: script)
        try Data("body{}".utf8).write(to: css)
        let v1Hash = try BundledAssets.fingerprint(source, fm: fm)
        try v1Hash.write(to: bundleMarker)

        #expect(try BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try Data(contentsOf: installedMarker) == v1Hash)
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent(BundledAssets.bundleUIMarker).path))
        #expect(try !BundledAssets.installDirectory(asset, at: dest, fm: fm))

        // Verify the precomputed marker is trusted directly on match without
        // recomputing the full bundle fingerprint.
        let syntheticDigest = Data(repeating: 0xAB, count: 32)
        try syntheticDigest.write(to: bundleMarker)
        try syntheticDigest.write(to: installedMarker)
        #expect(try !BundledAssets.installDirectory(asset, at: dest, fm: fm))

        // Restore v1 installed marker and upgrade to v2 with a fresh bundle marker.
        try v1Hash.write(to: installedMarker)
        try Data("v2".utf8).write(to: script)
        let v2Hash = try BundledAssets.fingerprint(source, fm: fm)
        try v2Hash.write(to: bundleMarker)
        #expect(try BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try Data(contentsOf: liveScript) == Data("v2".utf8))
        #expect(try Data(contentsOf: installedMarker) == v2Hash)

        // User customizations must still block subsequent upgrades.
        try Data("custom".utf8).write(to: liveScript)
        try Data("v3".utf8).write(to: script)
        try BundledAssets.fingerprint(source, fm: fm).write(to: bundleMarker)
        #expect(try !BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try Data(contentsOf: liveScript) == Data("custom".utf8))
    }

    @Test func fallsBackWhenPrecomputedBundleMarkerIsInvalid() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let dest = root.appendingPathComponent("ui")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("index".utf8).write(to: source.appendingPathComponent("index.html"))
        try Data("short".utf8).write(to: source.appendingPathComponent(BundledAssets.bundleUIMarker))

        #expect(BundledAssets.readPrecomputedFingerprint(in: source) == nil)
        let asset = BundledAsset(
            id: "ui",
            kind: .externalUI,
            displayName: "UI",
            bundleURL: source,
            bundledSize: nil,
            isDirectory: true
        )
        #expect(try BundledAssets.installDirectory(asset, at: dest, fm: fm))
        #expect(try !BundledAssets.installDirectory(asset, at: dest, fm: fm))
    }

    @Test func fingerprintMatchesBuildScriptVector() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: root.appendingPathComponent("index.html"))
        try Data("world".utf8).write(to: root.appendingPathComponent("nested/app.js"))
        try Data().write(to: root.appendingPathComponent(".gitkeep"))
        try Data("ignored-installed".utf8).write(to: root.appendingPathComponent(".proxycat-installed-sha256"))
        try Data("ignored-bundle".utf8).write(to: root.appendingPathComponent(BundledAssets.bundleUIMarker))

        let digest = try BundledAssets.fingerprint(root, fm: fm)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        #expect(hex == "1ffe432ef51426be2e0ca0857d41a46fdece0433b748746c6f9ba9318fc2a67a")
    }

    @Test func skipsExternalUIWhenDisabledAndComputesDirectorySizeLazily() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bundle = root.appendingPathComponent("bundle")
        let uiSource = bundle.appendingPathComponent("ui")
        let working = root.appendingPathComponent("working")
        try fm.createDirectory(at: uiSource.appendingPathComponent("nested"), withIntermediateDirectories: true)
        let geoSource = bundle.appendingPathComponent("geoip.dat")
        let geoBytes = Data("geo-database-bytes".utf8)
        try geoBytes.write(to: geoSource)
        try Data("0123456789".utf8).write(to: uiSource.appendingPathComponent("index.html"))
        try Data(repeating: 0x41, count: 25).write(to: uiSource.appendingPathComponent("nested/app.js"))
        try Data().write(to: uiSource.appendingPathComponent(".gitkeep"))
        try BundledAssets.fingerprint(uiSource, fm: fm)
            .write(to: uiSource.appendingPathComponent(BundledAssets.bundleUIMarker))

        let geoAsset = BundledAsset(
            id: "geoip.dat",
            kind: .geo,
            displayName: "geoip.dat",
            bundleURL: geoSource,
            bundledSize: Int64(geoBytes.count),
            isDirectory: false
        )
        let uiAsset = BundledAsset(
            id: "ui",
            kind: .externalUI,
            displayName: "External UI",
            bundleURL: uiSource,
            bundledSize: nil,
            isDirectory: true
        )
        let assets = [geoAsset, uiAsset]

        let first = BundledAssets.installIfNeeded(
            assets: assets,
            workingDirectory: working,
            includeExternalUI: false,
            fm: fm
        )
        #expect(first == ["geoip.dat"])
        #expect(try Data(contentsOf: working.appendingPathComponent("geoip.dat")) == geoBytes)
        #expect(!fm.fileExists(atPath: working.appendingPathComponent("ui").path))

        let second = BundledAssets.installIfNeeded(
            assets: assets,
            workingDirectory: working,
            includeExternalUI: false,
            fm: fm
        )
        #expect(second.isEmpty)

        let withUI = BundledAssets.installIfNeeded(
            assets: assets,
            workingDirectory: working,
            includeExternalUI: true,
            fm: fm
        )
        #expect(withUI == ["ui"])
        #expect(fm.fileExists(atPath: working.appendingPathComponent("ui/index.html").path))

        let steadyState = BundledAssets.installIfNeeded(
            assets: assets,
            workingDirectory: working,
            includeExternalUI: true,
            fm: fm
        )
        #expect(steadyState.isEmpty)
        #expect(uiAsset.bundledSize == 35)
    }

    @Test func serializesConcurrentAssetInstalls() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let geoSource = root.appendingPathComponent("geoip.dat")
        let working = root.appendingPathComponent("working")
        let payload = Data(repeating: 0x5A, count: 256 * 1024)
        try payload.write(to: geoSource)

        let geoAsset = BundledAsset(
            id: "geoip.dat",
            kind: .geo,
            displayName: "geoip.dat",
            bundleURL: geoSource,
            bundledSize: Int64(payload.count),
            isDirectory: false
        )

        let results = await withTaskGroup(of: [String].self) { group in
            for _ in 0..<4 {
                group.addTask {
                    BundledAssets.installIfNeeded(
                        assets: [geoAsset],
                        workingDirectory: working,
                        includeExternalUI: false
                    )
                }
            }
            var collected: [[String]] = []
            for await installed in group {
                collected.append(installed)
            }
            return collected
        }

        let totalInstalled = results.flatMap { $0 }
        #expect(totalInstalled == ["geoip.dat"])
        #expect(try Data(contentsOf: working.appendingPathComponent("geoip.dat")) == payload)
        #expect(!fm.fileExists(atPath: working.appendingPathComponent(".bundled-assets.lock").path))

        var info = stat()
        let fifoPath = working.appendingPathComponent(BundledAssets.installFifoName).path
        #expect(lstat(fifoPath, &info) == 0)
        #expect(info.st_mode & S_IFMT == S_IFIFO)
    }

    @Test func clearingCachePreservesCapturesAndSelectedProxies() throws {
        let fm = FileManager.default
        let working = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: working) }
        try fm.createDirectory(at: working, withIntermediateDirectories: true)
        try FilePath.prepareCaptureDirectory(in: working)
        let archive = working.appendingPathComponent("capture", isDirectory: true)
        let saved = archive.appendingPathComponent("saved.sqlite")
        let selection = working.appendingPathComponent("selector-cache.json")
        let cache = working.appendingPathComponent("provider_test.yaml")
        for file in [cache, saved, selection] { try Data(repeating: 0x22, count: 4096).write(to: file) }
        #expect(try archive.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #expect(try fm.attributesOfItem(atPath: archive.path)[.posixPermissions] as? Int == 0o700)
        #expect(StorageMaintenance.cacheSize(in: working) > 0)
        try StorageMaintenance.clearCache(in: working)
        try StorageMaintenance.clearCache(in: working)
        #expect(!fm.fileExists(atPath: cache.path))
        #expect(fm.fileExists(atPath: saved.path))
        #expect(fm.fileExists(atPath: selection.path))
        #expect(StorageMaintenance.cacheSize(in: working) == 0)
    }

    @Test func clearCacheCoordinatesWithBundledAssetsAndSkipsStagingTmpFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let working = root.appendingPathComponent("working", isDirectory: true)
        try fm.createDirectory(at: working, withIntermediateDirectories: true)

        // Verify staging filename detection.
        let stagingFile = BundledAssets.temporaryInstallURL(for: working.appendingPathComponent("Country.mmdb"))
        let stagingDir = BundledAssets.temporaryInstallURL(for: working.appendingPathComponent("ui"))
        let backupStaging = BundledAssets.temporaryInstallURL(
            for: working.appendingPathComponent(BundledAssets.legacyUIBackup)
        )
        #expect(BundledAssets.isInstallStagingFileName(stagingFile.lastPathComponent))
        #expect(BundledAssets.isInstallStagingFileName(stagingDir.lastPathComponent))
        #expect(BundledAssets.isInstallStagingFileName(backupStaging.lastPathComponent))
        #expect(!BundledAssets.isInstallStagingFileName("provider_cache.tmp"))
        #expect(!BundledAssets.isInstallStagingFileName(".not-a-uuid.tmp"))
        #expect(!BundledAssets.isInstallStagingFileName(".\(UUID().uuidString).tmp"))

        try Data(repeating: 0x11, count: 4096).write(to: stagingFile)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        try Data(repeating: 0x22, count: 4096).write(to: stagingDir.appendingPathComponent("index.html"))
        let normalCache = working.appendingPathComponent("provider_cache.tmp")
        try Data(repeating: 0x33, count: 4096).write(to: normalCache)

        let sizeBefore = StorageMaintenance.cacheSize(in: working)
        #expect(sizeBefore > 0)
        try StorageMaintenance.clearCache(in: working)
        #expect(!fm.fileExists(atPath: normalCache.path))
        #expect(fm.fileExists(atPath: stagingFile.path))
        #expect(fm.fileExists(atPath: stagingDir.appendingPathComponent("index.html").path))
        #expect(StorageMaintenance.cacheSize(in: working) == 0)

        // Stress concurrent BundledAssets.installIfNeeded + StorageMaintenance.clearCache
        // alongside rapid unlinks to verify ENOENT does not abort cleanup or break installs.
        let geoSource = root.appendingPathComponent("geoip.dat")
        let payload = Data(repeating: 0x5A, count: 128 * 1024)
        try payload.write(to: geoSource)
        let geoAsset = BundledAsset(
            id: "geoip.dat",
            kind: .geo,
            displayName: "geoip.dat",
            bundleURL: geoSource,
            bundledSize: Int64(payload.count),
            isDirectory: false
        )

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for _ in 0..<5 {
                    _ = BundledAssets.installIfNeeded(
                        assets: [geoAsset],
                        workingDirectory: working,
                        includeExternalUI: false
                    )
                }
            }
            group.addTask {
                for i in 0..<20 {
                    let ephemeral = working.appendingPathComponent("ephemeral-\(i).cache")
                    try? Data("x".utf8).write(to: ephemeral)
                    try? FileManager.default.removeItem(at: ephemeral)
                }
            }
            group.addTask {
                for _ in 0..<5 {
                    try StorageMaintenance.clearCache(in: working, additionalProtected: ["geoip.dat"])
                }
            }
            try await group.waitForAll()
        }
        #expect(try Data(contentsOf: working.appendingPathComponent("geoip.dat")) == payload)
    }

    @Test func captureDirectoryRejectsAliases() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("capture"), withDestinationURL: root)
        #expect(throws: (any Error).self) { try FilePath.prepareCaptureDirectory(in: root) }
    }

    @Test func bootstrapUsesNewNamespace() {
        let base = FilePath.sharedDirectory.appendingPathComponent("Meow", isDirectory: true)
        #expect(FilePath.workingDirectory.path == base.appendingPathComponent("Working").path)
        #expect(FilePath.profilesDirectory.path == base.appendingPathComponent("Profiles").path)
        #expect(FilePath.runtimeSettingsFilePath == base.appendingPathComponent("runtime_settings.json").path)
        #expect(FilePath.moduleFilePath.path == base.appendingPathComponent("surge.json").path)
        #expect(FilePath.iCloudSyncStateFilePath == base.appendingPathComponent("icloud_sync_state.json").path)
        #expect(AppConfiguration.iCloudBackupFileName == "meow-profile-settings-v2.json")
    }
}

@Suite struct FilePathMarkerTests {
    private let logsDirectory = URL(fileURLWithPath: "/tmp/proxycat-current/Logs", isDirectory: true)

    @Test func prefersStoredPathWhenItStillExists() {
        let stored = "/tmp/proxycat-old/Logs/proxycat-20261124-201500.log"
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: stored,
            logsDirectory: logsDirectory,
            fileExists: { $0 == stored }
        )
        #expect(resolved == stored)
    }

    @Test func resolvesStaleContainerPathByFilename() {
        let stored = "/tmp/proxycat-old/Logs/proxycat-20261124-201500.log"
        let expected = logsDirectory.appendingPathComponent("proxycat-20261124-201500.log").path
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: stored,
            logsDirectory: logsDirectory,
            fileExists: { $0 == expected }
        )
        #expect(resolved == expected)
    }

    @Test func returnsNilWhenNeitherPathExists() {
        let resolved = FilePath.resolvedActiveLogPath(
            storedPath: "/tmp/proxycat-old/Logs/proxycat-gone.log",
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
