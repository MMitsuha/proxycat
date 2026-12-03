import Darwin
import Foundation

/// An established tunnel leaves its session identifier in the App Group.
/// Normal shutdown removes it; an abruptly terminated provider cannot.
public struct TunnelRecoveryMarker: Sendable {
    public static let shared = Self(url: FilePath.sharedDirectory.appendingPathComponent("tunnel-recovery-session"))
    public static let restartOption = "ProxyCatRecoveryStart"

    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    public var session: UUID? {
        guard let id = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return UUID(uuidString: id)
    }

    public func arm() throws {
        try UUID().uuidString.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Move the file to a private name to claim it before removing it.
    @discardableResult public func clear() -> Bool {
        let claimed = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard rename(url.path, claimed.path) == 0 else { return false }
        unlink(claimed.path)
        return true
    }
}
