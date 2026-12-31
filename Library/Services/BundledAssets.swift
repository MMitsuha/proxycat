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
    static let logger = ProxyCatLogger(subsystem: "io.proxycat.Library", category: "BundledAssets")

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
