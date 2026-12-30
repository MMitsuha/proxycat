import Foundation
internal import MeowCore

/// The only Swift owner of the C ABI. App and extension live in distinct
/// processes. Only the extension opens a packet session.
public enum CoreBridge {
    public struct Version: Decodable, Sendable {
        public let version, commit, rust, target: String
    }
    public static let version: Version? = try? call("version")
    public static let tunnelMTU = 1500

    private static func response(_ run: (UnsafeMutablePointer<PcBytes>) -> Int32) throws -> Data {
        var bytes = PcBytes()
        let code = run(&bytes)
        defer { pc_bytes_free(bytes) }
        let result = bytes.data.map { Data(bytes: $0, count: bytes.len) } ?? Data()
        guard code == 0 else {
            throw NSError(domain: "io.proxycat.MeowCore", code: Int(code), userInfo: [
                NSLocalizedDescriptionKey: String(decoding: result, as: UTF8.self),
            ])
        }
        return result
    }

    static func json(_ operation: String, _ arguments: [String: Any] = [:]) throws -> Data {
        var request = arguments
        request["root"] = FilePath.coreDirectory.path
        let data = try JSONSerialization.data(withJSONObject: request, options: [.withoutEscapingSlashes])
        return try data.withUnsafeBytes { bytes in
            try operation.withCString { op in
                try response { pc_call(op, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, $0) }
            }
        }
    }

    static func call<T: Decodable>(_ operation: String, _ arguments: [String: Any] = [:]) throws -> T {
        try JSONDecoder().decode(T.self, from: json(operation, arguments))
    }

    public static func validate(yaml: Data) throws {
        guard let text = String(data: yaml, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        _ = try json("validate", ["yaml": text])
    }

    public static func validateAsync(yaml: Data) async throws {
        try await Task.detached(priority: .userInitiated) { try validate(yaml: yaml) }.value
    }

    public static func prepare() throws -> TunnelNetworkPlan {
        var arguments: [String: Any] = [:]
        if let grant = try SurgeCertificate.verifiedGrant() { arguments["httpsGrant"] = grant }
        arguments["available"] = MemoryMonitor.availableBytes()
        return try call("prepare", arguments)
    }

    public static func startFlow(generation: UInt64, write: @convention(c) (UInt64, UnsafePointer<UInt8>?, Int) -> Void) throws {
        _ = try response { pc_start_flow(generation, write, $0) }
    }

    public static func ingest(_ packet: Data, generation: UInt64) -> Bool {
        packet.withUnsafeBytes { pc_ingest(generation, $0.bindMemory(to: UInt8.self).baseAddress, $0.count) }
    }

    public static func stop() { pc_stop() }

    public static func updatePath(uplink: String? = nil, close: Bool = false) throws -> Int {
        var args: [String: Any] = ["close": close]
        if let uplink { args["uplink"] = uplink }
        return try call("path", args)
    }

    public static func approvalsAreCurrent() -> Bool {
        (try? call("grants")) ?? false
    }

    public static func notifyMemoryPressure() { _ = try? json("pressure") }

    static var recordingLogLevel: LogLevel {
        let level: Int = (try? call("logLevel")) ?? LogLevel.warning.rawValue
        return LogLevel(rawValue: level) ?? .warning
    }
}
