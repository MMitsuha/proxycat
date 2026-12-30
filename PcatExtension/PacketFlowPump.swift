import Foundation
import Library
@preconcurrency import NetworkExtension

/// No unmanaged Swift references cross the ABI. A delayed output or read
/// completion from an old flow must not enter a newly created packet tunnel.
final class PacketFlowPump: @unchecked Sendable {
    private static let lock = NSLock()
    private static weak var active: PacketFlowPump?
    private static var serial: UInt64 = 0
    private let flow: NEPacketTunnelFlow
    private let generation: UInt64
    private let logger = ProxyCatLogger(subsystem: "io.proxycat.Pcat.PcatExtension", category: "PacketFlow")

    init(_ flow: NEPacketTunnelFlow) {
        self.flow = flow
        generation = Self.lock.withLock {
            Self.serial &+= 1
            return Self.serial
        }
    }

    func start() throws {
        Self.lock.withLock { Self.active = self }
        do {
            try CoreBridge.startFlow(generation: generation) { generation, data, length in
                guard let data, length > 0 else { return }
                let pump = PacketFlowPump.lock.withLock { PacketFlowPump.active }
                guard let pump, generation == pump.generation else { return }
                pump.write(data, length: length)
            }
        } catch {
            stop()
            throw error
        }
        read()
    }

    func stop() {
        Self.lock.withLock {
            if Self.active === self { Self.active = nil }
        }
    }

    private func read() {
        flow.readPackets { [weak self] packets, _ in
            guard let self, Self.lock.withLock({ Self.active === self }) else { return }
            for packet in packets {
                _ = CoreBridge.ingest(packet, generation: generation)
            }
            if Self.lock.withLock({ Self.active === self }) { read() }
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
