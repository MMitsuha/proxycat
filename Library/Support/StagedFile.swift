import Darwin
import Foundation

/// A staged file or directory on the same APFS volume as its destination.
/// Keeps the previous item at the staged path until the dependent index or
/// settings write succeeds, rolling back via atomic swap if the commit throws.
struct StagedFile {
    let url: URL
    private var containsOnlyBackup = false

    init(in directory: URL) {
        self.url = directory.appendingPathComponent(".staged-\(UUID().uuidString).tmp")
    }

    init(at url: URL) {
        self.url = url
    }

    func cleanUp() {
        if !containsOnlyBackup { try? FileManager.default.removeItem(at: url) }
    }

    /// Keeps the old item at the staged path until `commit` succeeds.
    mutating func install(at destination: URL, commit: () throws -> Void) throws {
        var isDirectory: ObjCBool = false
        let existed = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        if existed {
            let attributes = try url.resourceValues(forKeys: [.isDirectoryKey])
            guard attributes.isDirectory == isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
        }
        let flags = UInt32(existed ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(url.path, destination.path, flags) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        do {
            try commit()
        } catch {
            if renamex_np(destination.path, url.path, flags) != 0 {
                containsOnlyBackup = existed
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
            }
            throw error
        }
    }
}
