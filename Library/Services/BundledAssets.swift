import CryptoKit
import Darwin
import Foundation
import os

/// A geo database or external-UI bundle that ships embedded inside
/// the Library framework and gets installed into the App Group
/// working directory on first run.
public struct BundledAsset: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable {
        case geo
        case externalUI
    }

    /// Path of the asset relative to `FilePath.workingDirectory` —
    /// also acts as a stable identifier and the entry name to skip
    /// during Clear Cache.
    public let id: String
    public let kind: Kind
    public let displayName: String
    public let bundleURL: URL
    private let knownBundledSize: Int64?
    public let isDirectory: Bool

    public var bundledSize: Int64 {
        knownBundledSize ?? BundledAssets.cachedDirectorySize(for: bundleURL)
    }

    public var destinationURL: URL {
        destinationURL(in: FilePath.workingDirectory)
    }

    func destinationURL(in workingDirectory: URL) -> URL {
        workingDirectory.appendingPathComponent(id, isDirectory: isDirectory)
    }

    init(
        id: String,
        kind: Kind,
        displayName: String,
        bundleURL: URL,
        bundledSize: Int64?,
        isDirectory: Bool
    ) {
        self.id = id
        self.kind = kind
        self.displayName = displayName
        self.bundleURL = bundleURL
        self.knownBundledSize = bundledSize
        self.isDirectory = isDirectory
    }
}

/// Discovers, installs, and protects compile-time bundled assets.
///
/// Layout inside the project's `BundledAssets/` folder reference:
///   - `geo/<file>`  — single files copied to `<workingDir>/<file>`
///   - `ui/`         — entire directory copied to `<workingDir>/ui/`
///   - `default-profile.yaml` — template read directly by the profile editor
///   - `web-editor/index.html` — page served by `WebConfigServer`
/// Anything outside those roots is not installed by `installIfNeeded()` —
/// extend `discover()` and `BundledAsset.Kind` for a new installable family.
public enum BundledAssets {
    private static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "BundledAssets")

    private final class Marker {}

    /// Root URL of the bundled assets folder reference inside the
    /// Library framework, or nil when nothing was bundled.
    private static let assetsRoot: URL? = {
        let frameworkBundle = Bundle(for: Marker.self)
        if let url = frameworkBundle.url(forResource: "BundledAssets", withExtension: nil) {
            return url
        }
        let candidate = frameworkBundle.bundleURL.appendingPathComponent("BundledAssets", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
            return candidate
        }
        return nil
    }()

    /// All assets discovered in the framework bundle. Resolved once
    /// since the bundle is immutable for the life of the process.
    public static let all: [BundledAsset] = discover()

    /// Top-level entry names within `workingDirectory` that
    /// `StorageMaintenance.clearCache()` must skip and `cacheSize()` must not
    /// count. Exposes only the leading path component (e.g. "ui",
    /// "Country.mmdb") so any nested files under a protected directory
    /// are also preserved.
    public static var protectedTopLevelNames: Set<String> {
        Set(all.map { ($0.id as NSString).pathComponents.first ?? $0.id })
    }

    /// YAML template used by the profile editor's "New / Paste YAML"
    /// flow. This file is a framework resource (not a working-directory
    /// asset), so it is read directly from the bundle and never pruned
    /// by Clear Cache.
    public static var defaultProfileYAML: String? { bundledText("default-profile.yaml") }

    /// Static assets served by `WebConfigServer`.
    public static var webEditorHTML: String? { bundledText("web-editor/index.html") }
    public static var webEditorCSS: String? { bundledText("web-editor/app.css") }
    public static var webEditorJS: String? { bundledText("web-editor/app.js") }

    private static func bundledText(_ relativePath: String) -> String? {
        guard let url = assetsRoot?.appendingPathComponent(relativePath) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// Copy missing or out-of-date bundled assets into the working
    /// directory. Idempotent and safe to call from both the host app
    /// and the Network Extension; returns the IDs that were actually
    /// (re)written this call. Pass `includeExternalUI: false` when the
    /// external controller is disabled to avoid checking or copying UI
    /// files on tunnel startup.
    @discardableResult
    public static func installIfNeeded(includeExternalUI: Bool = true) -> [String] {
        installIfNeeded(
            assets: all,
            workingDirectory: FilePath.workingDirectory,
            includeExternalUI: includeExternalUI,
            fm: .default
        )
    }

    @discardableResult
    static func installIfNeeded(
        assets: [BundledAsset],
        workingDirectory: URL,
        includeExternalUI: Bool = true,
        fm: FileManager = .default
    ) -> [String] {
        let targets = assets.filter { includeExternalUI || $0.kind != .externalUI }
        guard !targets.isEmpty else { return [] }
        var installed: [String] = []
        for asset in targets {
            let dest = asset.destinationURL(in: workingDirectory)
            if isAssetUpToDate(asset, at: dest) { continue }
            do {
                let didInstall = try withInstallCoordination(in: workingDirectory, fm: fm) {
                    if isAssetUpToDate(asset, at: dest) { return false }
                    try fm.createDirectory(
                        at: dest.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if asset.isDirectory {
                        return try installDirectory(asset, at: dest, fm: fm)
                    } else {
                        return try installFile(asset, at: dest, fm: fm)
                    }
                }
                if didInstall {
                    installed.append(asset.id)
                }
            } catch {
                logger.error("install \(asset.id) failed: \(error.localizedDescription)")
            }
        }
        if !installed.isEmpty {
            logger.info("installed bundled assets: \(installed.joined(separator: ", "))")
        }
        return installed
    }

    static let installFifoName = ".bundled-assets.fifo"
    private static let legacyInstallLockFileName = ".bundled-assets.lock"
    private static let processLock = NSLock()

    /// Serializes concurrent installs and cache maintenance within the same
    /// process via an in-memory lock and coordinates best-effort across the
    /// host app and Network Extension using a lock-free named FIFO. Avoids
    /// `flock`/`O_EXLOCK` on the shared App Group container so iOS
    /// RunningBoard can never terminate a suspended process with `0xdead10cc`;
    /// atomic `rename(2)` / `renamex_np(2)` keep concurrent installs safe even
    /// if both processes race past the FIFO probe.
    static func withInstallCoordination<T>(
        in directory: URL,
        fm: FileManager = .default,
        timeout: TimeInterval = 3,
        body: () throws -> T
    ) rethrows -> T {
        try processLock.withLock {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try? fm.removeItem(at: directory.appendingPathComponent(legacyInstallLockFileName))
            let fifoPath = directory.appendingPathComponent(installFifoName).path
            _ = mkfifo(fifoPath, S_IRUSR | S_IWUSR)

            // If another process currently holds the FIFO read end, wait
            // briefly so we do not duplicate tens of megabytes of copies.
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                let probe = Darwin.open(fifoPath, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
                if probe >= 0 {
                    Darwin.close(probe)
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                break
            }

            let reader = Darwin.open(fifoPath, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            defer {
                if reader >= 0 { Darwin.close(reader) }
            }
            return try body()
        }
    }

    private static func isAssetUpToDate(_ asset: BundledAsset, at dest: URL) -> Bool {
        if asset.isDirectory {
            guard let bundled = readPrecomputedFingerprint(in: asset.bundleURL),
                  let recorded = try? Data(contentsOf: dest.appendingPathComponent(uiMarker))
            else { return false }
            return recorded == bundled
        }
        return isFileUpToDate(asset, at: dest)
    }

    private static func isFileUpToDate(_ asset: BundledAsset, at dest: URL) -> Bool {
        guard let values = try? dest.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              Int64(fileSize) == asset.bundledSize
        else { return false }
        return true
    }

    /// Copy through a sibling temp path, then `rename(2)` into place.
    /// Rename is atomic and replaces an existing regular file, so the
    /// host app and Network Extension can install concurrently without
    /// ever exposing a half-copied asset (or corrupting one another).
    private static func installFile(_ asset: BundledAsset, at dest: URL, fm: FileManager) throws -> Bool {
        if isFileUpToDate(asset, at: dest) {
            return false
        }
        let temp = temporaryInstallURL(for: dest)
        try fm.copyItem(at: asset.bundleURL, to: temp)
        do {
            guard rename(temp.path, dest.path) == 0 else {
                throw POSIXError.currentErrno
            }
        } catch {
            try? fm.removeItem(at: temp)
            throw error
        }
        return true
    }

    static let legacyUIBackup = ".ui-before-upgrade"
    private static let uiMarker = ".proxycat-installed-sha256"
    static let bundleUIMarker = ".proxycat-bundle-sha256"

    static func readPrecomputedFingerprint(in directory: URL) -> Data? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(bundleUIMarker)),
              data.count == SHA256.Digest.byteCount
        else { return nil }
        return data
    }

    static func bundledFingerprint(for directory: URL, fm: FileManager) throws -> Data {
        if let precomputed = readPrecomputedFingerprint(in: directory) {
            return precomputed
        }
        return try fingerprint(directory, fm: fm)
    }

    /// A content fingerprint also catches same-size changes to scripts or styles.
    static func fingerprint(_ directory: URL, fm: FileManager) throws -> Data {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let entries = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        var manifest = Data()
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let name = entry.lastPathComponent
            if name == uiMarker || name == bundleUIMarker || name == ".gitkeep" { continue }
            let values = try entry.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true else { throw CocoaError(.fileReadUnknown) }
            manifest.append(contentsOf: SHA256.hash(data: Data(name.utf8)))
            if values.isDirectory == true {
                manifest.append(1)
                manifest.append(try fingerprint(entry, fm: fm))
            } else if values.isRegularFile == true {
                manifest.append(0)
                let data = try Data(contentsOf: entry, options: .mappedIfSafe)
                manifest.append(contentsOf: SHA256.hash(data: data))
            } else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        return Data(SHA256.hash(data: manifest))
    }

    static func installDirectory(_ asset: BundledAsset, at dest: URL, fm: FileManager) throws -> Bool {
        let index = asset.bundleURL.appendingPathComponent("index.html")
        guard (try index.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let bundled = try bundledFingerprint(for: asset.bundleURL, fm: fm)
        let exists = fm.fileExists(atPath: dest.path)
        var legacy = false
        if exists {
            let marker = dest.appendingPathComponent(uiMarker)
            let recorded = try? Data(contentsOf: marker)
            if recorded == bundled { return false }
            let current = try fingerprint(dest, fm: fm)
            if let recorded {
                guard recorded == current else { return false }
            } else if current != bundled {
                // Only migrate old stock panels. Keep the old directory in
                // case an installation from before the marker was customized.
                guard fm.fileExists(atPath: dest.appendingPathComponent(".gitkeep").path),
                      let html = try? String(contentsOf: dest.appendingPathComponent("index.html"), encoding: .utf8),
                      html.contains("<title>MetaCubeXD</title>") else { return false }
                legacy = true
            }
        }
        let temp = temporaryInstallURL(for: dest)
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: asset.bundleURL, to: temp)
        try? fm.removeItem(at: temp.appendingPathComponent(bundleUIMarker))
        try bundled.write(to: temp.appendingPathComponent(uiMarker), options: .atomic)
        if legacy {
            let backup = dest.deletingLastPathComponent().appendingPathComponent(legacyUIBackup)
            guard !fm.fileExists(atPath: backup.path) else { return false }
            let backupTemp = temporaryInstallURL(for: backup)
            defer { try? fm.removeItem(at: backupTemp) }
            try fm.copyItem(at: dest, to: backupTemp)
            if renamex_np(backupTemp.path, backup.path, UInt32(RENAME_EXCL)) != 0 {
                if errno == EEXIST { return false }
                throw POSIXError.currentErrno
            }
        }
        guard renamex_np(temp.path, dest.path, UInt32(exists ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return false }
            throw POSIXError.currentErrno
        }
        return true
    }

    static func temporaryInstallURL(for destination: URL) -> URL {
        destination
            .deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).\(UUID().uuidString).tmp")
    }

    /// Recognizes hidden staging files/directories created by
    /// `temporaryInstallURL(for:)` so `StorageMaintenance.clearCache` never
    /// deletes an in-flight install staged by another process.
    static func isInstallStagingFileName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp") else { return false }
        let trimmed = name.dropFirst().dropLast(4)
        guard let dot = trimmed.lastIndex(of: "."), dot != trimmed.startIndex else { return false }
        let uuidPart = trimmed[trimmed.index(after: dot)...]
        return UUID(uuidString: String(uuidPart)) != nil
    }

    private static func discover() -> [BundledAsset] {
        guard let root = assetsRoot else { return [] }
        var assets: [BundledAsset] = []

        // Geo files: each regular file under geo/ becomes its own asset.
        let geoDir = root.appendingPathComponent("geo", isDirectory: true)
        if let entries = try? FileManager.default.contentsOfDirectory(
            at: geoDir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let values = try? entry.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true
                else { continue }
                assets.append(BundledAsset(
                    id: entry.lastPathComponent,
                    kind: .geo,
                    displayName: entry.lastPathComponent,
                    bundleURL: entry,
                    bundledSize: Int64(values.fileSize ?? 0),
                    isDirectory: false
                ))
            }
        }

        // External UI: the entire ui/ directory becomes a single asset
        // mapped to the private controller’s <workingDir>/ui directory.
        let uiDir = root.appendingPathComponent("ui", isDirectory: true)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: uiDir.path, isDirectory: &isDir),
           isDir.boolValue,
           hasVisibleContents(uiDir)
        {
            assets.append(BundledAsset(
                id: "ui",
                kind: .externalUI,
                displayName: "External UI",
                bundleURL: uiDir,
                bundledSize: nil,
                isDirectory: true
            ))
        }

        return assets
    }

    private static let directorySizeCache = OSAllocatedUnfairLock(initialState: [URL: Int64]())

    static func cachedDirectorySize(for url: URL) -> Int64 {
        if let cached = directorySizeCache.withLock({ $0[url] }) {
            return cached
        }
        let size = directorySize(url)
        return directorySizeCache.withLock { cache in
            if let existing = cache[url] {
                return existing
            }
            cache[url] = size
            return size
        }
    }

    private static func hasVisibleContents(_ url: URL) -> Bool {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return false }
        return !entries.isEmpty
    }

    private static func directorySize(_ url: URL) -> Int64 {
        guard let enumerator = FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let u as URL in enumerator {
            guard let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  v.isRegularFile == true
            else { continue }
            total += Int64(v.fileSize ?? 0)
        }
        return total
    }
}
