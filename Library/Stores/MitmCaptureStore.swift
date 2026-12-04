import Foundation

public struct MitmCaptureEntry: Decodable, Identifiable, Sendable, Equatable {
    public struct Snapshot: Decodable, Sendable, Equatable {
        public let startLine: String
        public let headers: String
        public let body: String
        public let bodyState: String
    }

    public fileprivate(set) var id = ""
    public let timestamp: Int64
    public let phase: String
    public let action: String
    public let rule: String
    public let url: String
    public let outcome: String
    public let durationMs: Double
    public let before: Snapshot
    public let after: Snapshot

    public var date: Date { Date(timeIntervalSince1970: Double(timestamp) / 1_000) }

    private enum CodingKeys: String, CodingKey {
        case timestamp, phase, action, rule, url, outcome, durationMs, before, after
    }
}

public actor MitmCaptureStore {
    public static let shared = MitmCaptureStore(directory: FilePath.mitmCaptureDirectory)

    private let directory: URL
    private var cached: [String: MitmCaptureEntry] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    public func loadRecent() throws -> [MitmCaptureEntry] {
        let files = try publishedFiles()
        let marker = try readMarker()
        let recent = files.filter(marker.includes).map(\.url)
            .sorted { $0.lastPathComponent > $1.lastPathComponent }.prefix(100)
        var entries: [MitmCaptureEntry] = []
        for file in recent {
            let name = file.lastPathComponent
            // Published records are immutable. Only new arrivals need their snapshots decoded.
            if let entry = cached[name] {
                entries.append(entry)
                continue
            }
            // Even maximally escaped JSON for one bounded pair of snapshots fits within 512 KiB.
            let maxBytes = 512 * 1024
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size <= maxBytes,
                  let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  data.count <= maxBytes,
                  var entry = try? JSONDecoder().decode(MitmCaptureEntry.self, from: data)
            else { continue }
            entry.id = name
            entries.append(entry)
        }
        cached = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        return entries
    }

    public func clear() throws {
        let generation = "g" + UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        // Writers sample this token when a rule matches, before executing the rewrite.
        try Data(generation.utf8).write(to: clearMarker, options: .atomic)
        cached.removeAll()
        let files = try publishedFiles()
        // A second clear may have completed during enumeration.
        let marker = try readMarker()
        for file in files where !marker.includes(file) {
            do {
                try FileManager.default.removeItem(at: file.url)
            } catch CocoaError.fileNoSuchFile {
                // The extension can prune older events concurrently.
                continue
            }
        }
    }

    private var clearMarker: URL { directory.appending(path: ".cleared-through") }

    private struct CaptureFile {
        let url: URL
        let timestamp: Int64
        let generation: String?
    }

    private struct ClearMarker {
        var generation = "initial"
        var legacyCutoff: Int64 = 0

        func includes(_ file: CaptureFile) -> Bool {
            if let fileGeneration = file.generation { return fileGeneration == generation }
            return generation == "initial" && file.timestamp > legacyCutoff
        }
    }

    private func readMarker() throws -> ClearMarker {
        do {
            let text = try String(contentsOf: clearMarker, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.wholeMatch(of: #/g[0-9a-f]{32}/#) != nil { return ClearMarker(generation: text) }
            if let cutoff = Int64(text) { return ClearMarker(legacyCutoff: cutoff) }
            throw CocoaError(.fileReadCorruptFile)
        } catch CocoaError.fileReadNoSuchFile {
            return ClearMarker()
        }
    }

    private func publishedFiles() throws -> [CaptureFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]
            )
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return files.compactMap { file in
            guard let match = file.lastPathComponent.wholeMatch(
                of: #/([0-9]{13})-[0-9]{19}-[0-9]+(?:-(initial|g[0-9a-f]{32}))?\.json/#
            ), let timestamp = Int64(match.1),
               let attributes = try? file.resourceValues(forKeys: keys),
               attributes.isRegularFile == true, attributes.isSymbolicLink != true
            else { return nil }
            return CaptureFile(url: file, timestamp: timestamp, generation: match.2.map(String.init))
        }
    }
}
