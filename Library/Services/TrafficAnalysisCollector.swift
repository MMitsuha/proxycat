import Foundation
import Libmihomo

/// The extension owns sampling. Neither platform needs another path monitor,
/// a foreground timer for recording, or IPC carrying connection metadata.
public enum TrafficAnalysisCollector {
    static var directory: URL {
        FilePath.sharedDirectory.appendingPathComponent("TrafficAnalysis", isDirectory: true)
    }

    private static func prepareDirectory() throws -> URL {
        var url = directory
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        return url
    }

    public static func start() {
        do {
            LibmihomoStartTrafficAnalysis(try prepareDirectory().path)
        } catch {
            ProxyCatLogger(subsystem: "io.proxycat.Library", category: "TrafficAnalysis")
                .warning("Cannot prepare local traffic analysis storage: \(error.localizedDescription)")
        }
    }

    public static func stop() {
        LibmihomoStopTrafficAnalysis()
    }

    public static func setNetworkType(_ type: String) {
        LibmihomoSetTrafficAnalysisNetwork(type)
    }

    static func configure(domains: Bool, reset: Bool) throws {
        let path = try prepareDirectory().path
        var error: NSError?
        guard LibmihomoConfigureTrafficAnalysis(path, domains, reset, &error) else {
            throw error ?? CocoaError(.fileWriteUnknown)
        }
    }
}
