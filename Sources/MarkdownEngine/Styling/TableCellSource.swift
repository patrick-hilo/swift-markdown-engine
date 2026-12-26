import Foundation

/// One scanner for rendering, search and editing. Positions are UTF-16 offsets
/// into the original table, including indentation and CRLF line endings.
struct TableSourceRow {
    private let line: NSString
    private let origin: Int
    private let spans: [NSRange]
    var hasOpeningPipe: Bool { spans.first?.location == 1 }
    let hasClosingPipe: Bool
    var columnCount: Int { spans.count }
    var sourceRange: NSRange { NSRange(location: origin, length: line.length) }
    var rawCells: [NSRange] { spans.map { NSRange(location: origin + $0.location, length: $0.length) } }

    init(_ raw: String, offset: Int = 0) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let text = trimmed as NSString
        self.line = text
        self.origin = offset + (trimmed.isEmpty || raw.utf8.count == trimmed.utf8.count ? 0 : (raw as NSString).range(of: trimmed).location)
        var start = text.length > 0 && text.character(at: 0) == 124 ? 1 : 0
        var position = start
        var ranges: [NSRange] = []
        let closers = trimmed.utf8.contains(96) ? Self.codeEnds(in: text) : [:]
        while position < text.length {
            switch text.character(at: position) {
            case 92: position += 2
            case 96:
                if let end = closers[position] {
                    position = end
                } else {
                    repeat { position += 1 } while position < text.length && text.character(at: position) == 96
                }
            case 124:
                ranges.append(NSRange(location: start, length: position - start))
                position += 1
                start = position
            default: position += 1
            }
        }
        hasClosingPipe = start == text.length && !ranges.isEmpty
        if !hasClosingPipe { ranges.append(NSRange(location: start, length: text.length - start)) }
        spans = ranges
    }

    /// Index the next equal-length backtick run in one pass. An unmatched
    /// opener must never hide the remaining cells. Escapes outside code are
    /// consumed by the scanner above, inside code a backslash is literal.
    private static func codeEnds(in text: NSString) -> [Int: Int] {
        var openings: [Int: Int] = [:]
        var ends: [Int: Int] = [:]
        var position = 0
        while position < text.length {
            guard text.character(at: position) == 96 else { position += 1; continue }
            let start = position
            repeat { position += 1 } while position < text.length && text.character(at: position) == 96
            if let previous = openings.updateValue(start, forKey: position - start) {
                ends[previous] = position
            }
        }
        return ends
    }

    var displayCells: [String] {
        spans.map { range in
            let cell = line.substring(with: range).trimmingCharacters(in: .whitespaces)
            guard cell.utf8.contains(92) else { return cell }
            var value = ""
            var escaped = false
            for character in cell {
                if escaped {
                    if character != "|" { value.append("\\") }
                    value.append(character)
                    escaped = false
                } else if character == "\\" { escaped = true }
                else { value.append(character) }
            }
            if escaped { value.append("\\") }
            return value
        }
    }

    func cell(_ column: Int) -> TableCellSource? {
        guard column >= 0 else { return nil }
        if column < spans.count {
            let span = spans[column]
            let raw = line.substring(with: span)
            let content = raw.trimmingCharacters(in: .whitespaces)
            // Keep the existing padding around the first character. In particular,
            // a new row has two spaces between the pipes. Leave one on each side.
            let relative = content.isEmpty ? NSRange(location: (span.length + 1) / 2, length: 0)
                                           : (raw as NSString).range(of: content)
            let range = NSRange(location: origin + span.location + relative.location, length: relative.length)
            return TableCellSource(range: range, text: content, prefix: "", suffix: "",
                                   requiresSpaceWhenEmpty: spans.count == 1 && span.length == relative.length,
                                   openStart: column == 0 && span.location == 0,
                                   openEnd: column == spans.count - 1 && !hasClosingPipe)
        }
        let missing = column - spans.count
        let prefix = (hasClosingPipe ? " " : " | ") + String(repeating: " | ", count: missing)
        return TableCellSource(range: NSRange(location: origin + line.length, length: 0), text: "", prefix: prefix,
                               suffix: hasClosingPipe ? " |" : "")
    }

    /// Skip the alignment row. Stop early for a single edit, or enumerate
    /// once for a whole-table selection instead of rescanning per cell.
    static func rows(in source: String, only requested: Int? = nil) -> [TableSourceRow] {
        let text = source as NSString
        var lines: [TableSourceRow] = []
        var line = 0
        var offset = 0
        while offset < text.length {
            var end = 0
            var contentsEnd = 0
            text.getLineStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
            let raw = text.substring(with: NSRange(location: offset, length: contentsEnd - offset))
            if !raw.trimmingCharacters(in: .whitespaces).isEmpty {
                let row = line == 0 ? 0 : line - 1
                if line != 1 && (requested == nil || requested == row) {
                    lines.append(TableSourceRow(raw, offset: offset))
                    if requested != nil { break }
                }
                line += 1
            }
            offset = end
        }
        return lines
    }
}

/// A single cell's source span. Surrounding whitespace and every other cell stay untouched.
struct TableCellSource {
    let range: NSRange
    let text: String
    let prefix: String
    let suffix: String
    var requiresSpaceWhenEmpty = false
    var openStart = false
    var openEnd = false

    static func cell(in source: String, row: Int, column: Int) -> TableCellSource? {
        guard row >= 0, column >= 0 else { return nil }
        return TableSourceRow.rows(in: source, only: row).first?.cell(column)
    }

    func replacement(for text: String) -> String {
        let encoded = Self.encode(text)
        // Bare rows need a border when an empty edge cell would otherwise
        // disappear, or when the new first cell could start a different block.
        if openStart || openEnd {
            let value = encoded.trimmingCharacters(in: .whitespaces)
            let left = openStart && (value.isEmpty || BlockParser.startsOtherBlock(value + " |"))
            let right = openEnd && value.isEmpty
            return (left ? "| " : "") + encoded + (right ? " |" : "")
        }
        return prefix + (encoded.isEmpty && requiresSpaceWhenEmpty ? " " : encoded) + suffix
    }

    static func encode(_ text: String) -> String {
        let line = text.replacingOccurrences(of: "\r\n", with: "<br>")
            .replacingOccurrences(of: "\r", with: "<br>")
            .replacingOccurrences(of: "\n", with: "<br>")
        var output = ""
        var escaped = false
        for character in line {
            if character == "|", !escaped { output.append("\\") }
            output.append(character)
            if character == "\\" { escaped.toggle() } else { escaped = false }
        }
        if escaped { output.append("\\") }
        return output
    }
}
