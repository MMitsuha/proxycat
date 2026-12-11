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
        // Stamp every session, including restarts that reuse the marker inode.
        guard futimens(fd, nil) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var lock = flock()
        lock.l_type = Int16(F_RDLCK)
        guard fcntl(fd, F_OFD_SETLK, &lock) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return handle
    }

    public enum Status: Equatable, Sendable {
        case stopped
        case running(since: Date)
    }

    public static func isRunning(at url: URL) throws -> Bool {
        try status(at: url) != .stopped
    }

    public static func status(at url: URL) throws -> Status {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return .stopped }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        // Query without acquiring a lock: simultaneous widget reads cannot
        // make an idle tunnel appear active to each other.
        var lock = flock()
        lock.l_type = Int16(F_WRLCK)
        guard fcntl(fd, F_OFD_GETLK, &lock) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard lock.l_type != F_UNLCK else { return .stopped }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let time = info.st_mtimespec
        return .running(since: Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9))
    }
}
