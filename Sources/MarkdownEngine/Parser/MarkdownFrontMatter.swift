import Foundation

/// A leading, *closed* mapping is literal source. Do not treat every pair
/// of thematic breaks as configuration. This is a conservative boundary
/// check, not a YAML serializer: no value is parsed or normalized.
public enum MarkdownFrontMatter {
    public static func range(in text: String) -> NSRange? {
        range(in: text as NSString)
    }

    private static let key = try! NSRegularExpression(
        pattern: #"^(?:[\p{L}\p{N}_.-]+|'[^']+'|"[^"]+")[ \t]*:(?:[ \t]|$)"#
    )

    static func range(in text: NSString) -> NSRange? {
        guard text.length >= 8, text.character(at: 0) == 45, text.character(at: 1) == 45,
              text.character(at: 2) == 45, [10, 13].contains(text.character(at: 3)) else { return nil }
        var offset = NSMaxRange(text.lineRange(for: NSRange(location: 0, length: 0)))
        var sawKey = false
        while offset < text.length {
            var end = 0, bodyEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &bodyEnd, for: NSRange(location: offset, length: 0))
            let body = NSRange(location: offset, length: bodyEnd - offset)
            offset = end
            guard body.length > 0 else { continue }
            let line = text.substring(with: body)
            if line == "---" || line == "..." {
                return sawKey ? NSRange(location: 0, length: offset) : nil
            }
            if line.hasPrefix("#") { continue }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                if sawKey || line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                return nil
            }
            if sawKey, line.hasPrefix("- ") { continue }
            guard key.firstMatch(in: line, range: NSRange(location: 0, length: body.length)) != nil else { return nil }
            sawKey = true
        }
        return nil
    }

    /// Moving an unchanged closing fence because a value grew is local.
    /// Adding, dropping or re-pairing a fence can change every interior line.
    static func changed(old: NSRange?, new: NSRange?, diff: BufferDiff) -> Bool {
        guard let old, let new else { return old != new }
        let delta = diff.changeStart < NSMaxRange(old) ? diff.delta : 0
        return new.length != old.length + delta
    }
}
