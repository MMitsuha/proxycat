import Darwin
import Foundation
import Library
import NetworkExtension

/// Locates the file descriptor backing the iOS packet flow.
///
/// `NEPacketTunnelFlow` doesn't expose this publicly. We try the KVC
/// key paths used by different iOS releases, then fall back to
/// enumerating the process's descriptors and picking the utun control
/// socket — the same trick libbox uses for sing-box.
enum TunnelFileDescriptor {
    static func locate(in packetFlow: NEPacketTunnelFlow, logger: ProxyCatLogger) -> Int32 {
        let candidates = [
            "socket.fileDescriptor",
            "_socket.fileDescriptor",
            "socket._fileDescriptor",
            "_socket._fileDescriptor",
        ]
        for keyPath in candidates {
            // KVC may surface the fd as either a boxed NSNumber or as a
            // raw Int32 depending on the iOS runtime; accept both.
            //
            // Never call `value(forKeyPath:)` directly: a missing key
            // raises an uncatchable NSUnknownKeyException, which would
            // kill the extension before the fd-enumeration fallback can
            // run. `SafeKVC` checks each segment first and returns nil
            // for a key this iOS build doesn't expose.
            let raw = SafeKVC.value(forKeyPath: keyPath, on: packetFlow)
            let fd = (raw as? NSNumber)?.int32Value ?? (raw as? Int32) ?? 0
            if fd > 0 {
                logger.info("found tun fd via KVC \(keyPath) = \(fd)")
                return fd
            }
        }

        if let fd = findUtunFD() {
            logger.info("found tun fd by enumeration = \(fd)")
            return fd
        }

        let className = String(describing: type(of: packetFlow))
        logger.error("KVC and FD enumeration both failed; packetFlow class=\(className)")
        return -1
    }

    /// Returns the fd of the utun control socket created by
    /// `setTunnelNetworkSettings`. The extension may also have other
    /// kernel-control sockets open on macOS.
    private static func findUtunFD() -> Int32? {
        let kAF_SYSTEM: UInt8 = 32
        let kAF_SYS_CONTROL: UInt16 = 2
        let limit = Int32(getdtablesize())
        var storage = sockaddr_storage()
        for fd in 0 ..< limit {
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let result = withUnsafeMutablePointer(to: &storage) { ptr -> Int32 in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    getpeername(fd, saPtr, &len)
                }
            }
            guard result == 0 else { continue }
            let scFamily: UInt8 = withUnsafeBytes(of: storage) { raw in raw[1] }
            guard scFamily == kAF_SYSTEM else { continue }
            let ssSysaddr: UInt16 = withUnsafeBytes(of: storage) { raw in
                raw.load(fromByteOffset: 2, as: UInt16.self)
            }
            if ssSysaddr == kAF_SYS_CONTROL {
                #if os(macOS)
                var interfaceName = [CChar](repeating: 0, count: Int(IFNAMSIZ))
                var interfaceNameLength = socklen_t(interfaceName.count)
                guard getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME,
                                 &interfaceName, &interfaceNameLength) == 0,
                      interfaceName.starts(with: "utun".utf8.map(CChar.init))
                else { continue }
                #endif
                return fd
            }
        }
        return nil
    }
}
