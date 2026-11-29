import Foundation

/// Identifies a per-session log file dropped by the Network Extension
/// into the App Group's `Logs/` directory and captures everything the
/// host UI needs to display it. The filename records the start time,
/// so the title stays stable while the extension appends new events.
public struct SavedLogFileInfo: Identifiable, Equatable, Hashable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case mihomo
        case proxycat

        /// The on-disk filename prefix the writer uses. Mihomo's Go
        /// persistence layer hard-codes "mihomo-"; the Swift extension
        /// layer reads its value from `AppConfiguration` so the
        /// literal lives in exactly one place per language.
        public var fileNamePrefix: String {
            switch self {
            case .mihomo: return "mihomo-"
            case .proxycat: return AppConfiguration.proxyCatLogFilePrefix
            }
        }

        /// Human label used in the row badge. Capitalisation matches
        /// how each project styles its own name.
        public var displayName: String {
            switch self {
            case .mihomo: return "mihomo"
            case .proxycat: return "ProxyCat"
            }
        }

        /// Cheap prefix-only check — used by the retention pruner and
        /// other call sites that only need to know "is this one of
        /// our files" without parsing the timestamp.
        public static func matching(filename: String) -> Kind? {
            guard filename.hasSuffix(".log") else { return nil }
            return Kind.allCases.first { filename.hasPrefix($0.fileNamePrefix) }
        }
    }

    public let kind: Kind
    public let url: URL
    public let size: Int64
    /// The absolute session start time. Older iOS Mihomo files recorded
    /// UTC without an offset. ProxyCat filenames use device-local time.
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
        guard let kind = Kind.matching(filename: url.lastPathComponent) else {
            return nil
        }
        let name = url.deletingPathExtension().lastPathComponent
        let rest = name.dropFirst(kind.fileNamePrefix.count)
        guard let match = rest.wholeMatch(of: /([0-9]{8}-[0-9]{6})([+-][0-9]{4})?(?:-[1-9][0-9]?)?/) else {
            return nil
        }
        let timestamp = String(match.1)
        let startedAt: Date?
        switch kind {
        case .mihomo:
            startedAt = mihomoFilenameFormatter.date(from: timestamp + (match.2 ?? "+0000"))
        case .proxycat:
            guard match.2 == nil else { return nil }
            startedAt = localFilenameFormatter.date(from: timestamp)
        }
        guard let startedAt else { return nil }
        return SavedLogFileInfo(
            kind: kind,
            url: url,
            size: size,
            startedAt: startedAt,
            modifiedAt: modifiedAt,
            isActive: isActive
        )
    }

    private static let mihomoFilenameFormatter = filenameFormatter("yyyyMMdd-HHmmssxx")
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

    /// Convert only the timestamp written by Mihomo. Keep payloads, continuation
    /// lines and the underlying file verbatim. Called for visible rows only.
    public func displayText(kind: SavedLogFileInfo.Kind, timeZone: TimeZone) -> String {
        guard kind == .mihomo else { return text }
        let prefix = #/
            (?<marker>===\ mihomo\ session\ (?:started|ended)\ )?
            (?<seconds>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})
            (?<fraction>\.[0-9]{3})?
            (?<zone>Z|[+-][0-9]{2}:[0-9]{2})?
            (?=\ \[|\ ===$)
            /#
        guard let match = text.prefixMatch(of: prefix) else { return text }

        let timestamp = String(match.seconds) + (match.zone ?? "Z")
        guard let date = try? Date.ISO8601FormatStyle().parse(timestamp) else { return text }
        let style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: timeZone)
        var local = style.format(date)
        // Converting whole seconds keeps the original milliseconds exact.
        if let fraction = match.fraction {
            local.insert(contentsOf: fraction, at: local.index(local.startIndex, offsetBy: 19))
        }
        return (match.marker ?? "") + local + text[match.range.upperBound...]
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
        let payload: Data
        if data.starts(with: Data([0xEF, 0xBB, 0xBF])) {
            payload = Data(data.dropFirst(3))
        } else {
            payload = data
        }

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
