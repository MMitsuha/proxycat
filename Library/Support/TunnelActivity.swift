import Darwin
import Foundation

/// The tunnel holds a lock while it is running. iOS releases it even when the
/// provider is killed without receiving stopTunnel. The widget only probes it.
public enum TunnelActivity {
    public static let controlKind = AppConfiguration.appBundleID + ".vpn"
    public static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConfiguration.appGroupID)?
            .appendingPathComponent("tunnel-activity.lock")
    }

    public static func markRunning(at url: URL) throws -> FileHandle {
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        guard fcntl(fd, F_OFD_SETLK, &lock) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return handle
    }

    public static func isRunning(at url: URL) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        // Query without acquiring a lock: simultaneous widget reads cannot
        // make an idle tunnel appear active to each other.
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        guard fcntl(fd, F_OFD_GETLK, &lock) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return lock.l_type != F_UNLCK
    }
}
