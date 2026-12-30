import Foundation
import Library
@preconcurrency import NetworkExtension

/// No unmanaged Swift references cross the ABI. A delayed output or read
/// completion from an old flow must not enter a newly created packet tunnel.
final class PacketFlowPump: @unchecked Sendable {
    private static let lock = NSLock()
    private static weak var active: PacketFlowPump?
    private static var serial: UInt64 = 0
    private let session: TunnelLifecycle.Session
    private let reads = DispatchQueue(label: "io.proxycat.pcat.read")
    private let flow: NEPacketTunnelFlow
    private let generation: UInt64
    private let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "PacketFlow")

    init(_ flow: NEPacketTunnelFlow, session: TunnelLifecycle.Session) {
        self.session = session
        self.flow = flow
        generation = Self.lock.withLock {
            Self.serial &+= 1
            return Self.serial
        }
    }

    func start() throws {
        try CoreBridge.startFlow(generation: generation) { generation, data, length in
            guard let data, length > 0 else { return }
            let pump = PacketFlowPump.lock.withLock { PacketFlowPump.active }
            guard let pump, generation == pump.generation else { return }
            pump.session.ifActive { pump.write(data, length: length) }
        }
        // Publishing only after the core accepted this generation avoids
        // replacing another pump's callback on a failed duplicate start.
        guard session.ifActive({ Self.lock.withLock { Self.active = self } }) else {
            throw CancellationError()
        }
        read()
    }

    func stop() {
        Self.lock.withLock {
            if Self.active === self { Self.active = nil }
        }
    }

    private func read() {
        session.ifActive {
            flow.readPackets { [weak self] packets, _ in
                // Never re-enter the gate from a synchronous completion.
                self?.reads.async { [weak self] in
                    guard let self else { return }
                    for packet in packets {
                        guard session.ifActive({
                            _ = CoreBridge.ingest(packet, generation: self.generation)
                        }) else { return }
                    }
                    read()
                }
            }
        }
    }

    private func write(_ bytes: UnsafePointer<UInt8>, length: Int) {
        let family: Int32
        switch bytes.pointee >> 4 {
        case 4: family = AF_INET
        case 6: family = AF_INET6
        default: return
        }
        guard flow.writePackets([Data(bytes: bytes, count: length)], withProtocols: [NSNumber(value: family)]) else {
            logger.warning("Packet flow rejected an output packet")
            return
        }
    }
}
