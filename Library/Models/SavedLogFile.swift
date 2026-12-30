import Foundation

/// Identifies a per-session log file dropped by the Network Extension
/// into the App Group's `Logs/` directory and captures everything the
/// host UI needs to display it. The filename records the start time,
/// so the title stays stable while the extension appends new events.
public struct SavedLogFileInfo: Identifiable, Equatable, Hashable, Sendable {
    public static func isSessionFile(_ filename: String) -> Bool {
        filename.hasPrefix(AppConfiguration.proxyCatLogFilePrefix) && filename.hasSuffix(".log")
    }

    public let url: URL
    public let size: Int64
    /// The writer uses device-local time in the session filename.
    public let startedAt: Date
    /// File mtime at the moment this struct was built. Kept as
    /// secondary info — the LIVE file's mtime drifts every line so we
    /// never sort by it, but a non-LIVE file's mtime is a useful "how
    /// long did the session run" hint.
    public let modifiedAt: Date
    public let isActive: Bool

    public var id: String { url.path }
    public var fileName: String { url.lastPathComponent }

    /// Accept only the names created by the writers, including the optional
    /// same-second collision suffix. Retention uses this to select files.
    public static func parse(
        url: URL,
        size: Int64,
        modifiedAt: Date,
        isActive: Bool
    ) -> SavedLogFileInfo? {
        guard isSessionFile(url.lastPathComponent) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        let rest = name.dropFirst(AppConfiguration.proxyCatLogFilePrefix.count)
        guard let match = rest.wholeMatch(of: /([0-9]{8}-[0-9]{6})(?:-[1-9][0-9]?)?/),
              let startedAt = localFilenameFormatter.date(from: String(match.1)) else { return nil }
        return SavedLogFileInfo(
            url: url,
            size: size,
            startedAt: startedAt,
            modifiedAt: modifiedAt,
            isActive: isActive
        )
    }

    private static let localFilenameFormatter = filenameFormatter("yyyyMMdd-HHmmss")

    private static func filenameFormatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = pattern
        return formatter
    }
}

public struct SavedLogLine: Identifiable, Equatable, Sendable {
    public let number: Int
    public let text: String

    public var id: Int { number }

    public init(number: Int, text: String) {
        self.number = number
        self.text = text
    }
}

public struct SavedLogDocument: Equatable, Sendable {
    public let size: Int64
    public let lines: [SavedLogLine]
    public let replacedInvalidUTF8: Bool

    public init(size: Int64, lines: [SavedLogLine], replacedInvalidUTF8: Bool) {
        self.size = size
        self.lines = lines
        self.replacedInvalidUTF8 = replacedInvalidUTF8
    }
}

public enum SavedLogFileReadError: LocalizedError, Equatable {
    case fileTooLarge(Int64)

    public var errorDescription: String? {
        switch self {
        case let .fileTooLarge(bytes):
            return String(
                localized: "This log file is too large to open in the app (\(ByteFormatter.fileSize(bytes))). Share or export it instead.",
                bundle: .main
            )
        }
    }
}

public enum SavedLogFileReader {
    /// Opening a session log decodes the whole file into a String and an
    /// array of line structs, so an unbounded file can exhaust the host
    /// app's memory. Refuse anything above this size; the share sheet is
    /// still available for exporting it.
    public static let maxViewableBytes: Int64 = 20 * 1024 * 1024

    public static func load(
        path: String,
        maxBytes: Int64 = SavedLogFileReader.maxViewableBytes
    ) throws -> SavedLogDocument {
        let url = URL(fileURLWithPath: path)
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values.fileSize ?? 0)
        if maxBytes > 0, size > maxBytes {
            throw SavedLogFileReadError.fileTooLarge(size)
        }
        let data = try Data(contentsOf: url, options: [.mappedIfSafe])
        // The file may have grown between the metadata check and the
        // read — LIVE logs are written concurrently by the extension.
        if maxBytes > 0, Int64(data.count) > maxBytes {
            throw SavedLogFileReadError.fileTooLarge(Int64(data.count))
        }
        let decoded = decodeUTF8(data)
        return SavedLogDocument(
            size: size > 0 ? size : Int64(data.count),
            lines: makeLines(from: decoded.text),
            replacedInvalidUTF8: decoded.replacedInvalidUTF8
        )
    }

    static func decodeUTF8(_ data: Data) -> SavedLogDecodeResult {
        let payload = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        if let exact = String(data: payload, encoding: .utf8) {
            return SavedLogDecodeResult(text: exact, replacedInvalidUTF8: false)
        }
        return SavedLogDecodeResult(
            text: String(decoding: payload, as: UTF8.self),
            replacedInvalidUTF8: true
        )
    }

    static func makeLines(from text: String) -> [SavedLogLine] {
        guard !text.isEmpty else { return [] }
        var rawLines = text.components(separatedBy: .newlines)
        if rawLines.last == "" {
            rawLines.removeLast()
        }
        return rawLines.enumerated().map { index, line in
            SavedLogLine(number: index + 1, text: line)
        }
    }
}

struct SavedLogDecodeResult: Equatable {
    let text: String
    let replacedInvalidUTF8: Bool
}
