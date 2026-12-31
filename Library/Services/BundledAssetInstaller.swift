import CryptoKit
import Darwin
import Foundation

extension BundledAssets {
    static let installFifoName = ".bundled-assets.fifo"
    static let bundleUIMarker = ".proxycat-bundle-sha256"
    private static let uiMarker = ".proxycat-installed-sha256"
    private static let processLock = NSLock()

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
        if exists {
            let marker = dest.appendingPathComponent(uiMarker)
            let recorded = try? Data(contentsOf: marker)
            if recorded == bundled { return false }
            let current = try fingerprint(dest, fm: fm)
            if let recorded {
                // Keep user-customized installations untouched.
                guard recorded == current else { return false }
            } else {
                // Never overwrite an unmanaged directory without our marker.
                guard current == bundled else { return false }
            }
        }
        let temp = temporaryInstallURL(for: dest)
        defer { try? fm.removeItem(at: temp) }
        try fm.copyItem(at: asset.bundleURL, to: temp)
        try? fm.removeItem(at: temp.appendingPathComponent(bundleUIMarker))
        try bundled.write(to: temp.appendingPathComponent(uiMarker), options: .atomic)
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
}
