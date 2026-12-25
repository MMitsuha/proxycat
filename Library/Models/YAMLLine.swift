import Foundation

public enum YAMLLine {
    /// Native text views use UTF-16 offsets. CRLF counts as one line break.
    public static func range(_ line: Int, in text: String) -> NSRange? {
        guard line > 0 else { return nil }
        let source = text as NSString
        var start = 0
        var end = 0
        var contentsEnd = 0
        for number in 1...line {
            guard start < source.length else { return nil }
            source.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            if number == line { return NSRange(location: start, length: contentsEnd - start) }
            start = end
        }
        return nil
    }
}
