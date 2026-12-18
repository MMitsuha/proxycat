import Darwin
import Foundation

/// The provider keeps the read end of a named pipe open. Widgets only probe
/// the write end and never send data. Even after an unclean exit the kernel
/// closes the reader, so an abandoned pipe cannot look like a live tunnel.
public enum TunnelActivity {
    public static let controlKind = AppConfiguration.appBundleID + ".vpn"
    public static var fileURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: AppConfiguration.appGroupID)?
            .appendingPathComponent("tunnel-activity.fifo")
    }

    public static func markRunning(at url: URL) throws -> FileHandle {
        if mkfifo(url.path, S_IRUSR | S_IWUSR) != 0 && errno != EEXIST { throw posixError() }
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        _ = try pipeInfo(fd)
        guard futimens(fd, nil) == 0 else { throw posixError() }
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
        let fd = open(url.path, O_WRONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT || errno == ENXIO { return .stopped }
            throw posixError()
        }
        defer { close(fd) }
        let time = try pipeInfo(fd).st_mtimespec
        return .running(since: Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9))
    }

    private static func pipeInfo(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFIFO else { throw POSIXError(.EINVAL) }
        return info
    }

    private static func posixError() -> POSIXError {
        POSIXError(.init(rawValue: errno) ?? .EIO)
    }
}
