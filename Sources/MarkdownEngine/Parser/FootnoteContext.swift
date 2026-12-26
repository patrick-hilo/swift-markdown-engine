import Foundation

/// Conservative source regions in which a bracket-caret sequence is literal.
enum FootnoteContext {
    private static let listPrefix = try! NSRegularExpression(pattern: #"^(?:[-+*] |[0-9]+[.)] )"#)
    private static let blockHTML = try! NSRegularExpression(pattern: #"^</?(?:address|article|aside|base|blockquote|body|caption|center|col|colgroup|dd|details|dialog|dir|div|dl|dt|fieldset|figcaption|figure|footer|form|frame|frameset|h[1-6]|head|header|hr|html|iframe|legend|li|link|main|menu|menuitem|nav|noframes|ol|optgroup|option|p|param|pre|script|search|section|style|summary|table|tbody|td|textarea|tfoot|th|thead|title|tr|track|ul)(?:[\s/>]|$)"#, options: .caseInsensitive)
    private static let inlineProtected = [
        #"<!--(?s:.*?)(?:-->|$)"#,
        #"<[^>\n]*(?:>|$)"#,
        #"!?\[(?:[^\[\]\n]|\[[^\[\]\n]*\])*\]\([^\n]*?\)"#
    ].map { try! NSRegularExpression(pattern: $0) }

    static func protectionChanged(old: [NSRange], new: [NSRange], diff: BufferDiff) -> Bool {
        shifted(old, diff: diff) != new
    }

    static func shifted(_ old: [NSRange], diff: BufferDiff) -> [NSRange] {
        old.map { range -> NSRange in
            func shifted(_ position: Int) -> Int {
                if position <= diff.changeStart { return position }
                if position >= diff.changeEndOld { return position + diff.delta }
                return diff.changeEndNew
            }
            let start = shifted(range.location)
            return NSRange(location: start, length: max(0, shifted(NSMaxRange(range)) - start))
        }
    }

    /// A one-line prose edit cannot change a fence, comment, tag or link
    /// boundary. Both versions must start with a letter. Check the adjacent
    /// units too: "!" and ":" have meaning next to "[" and "]" respectively.
    /// The changed paragraph still goes through tokenization.
    static func canShiftAfterWordEdit(old: [unichar], new: [unichar], diff: BufferDiff,
                                     lastProtectedEnd: Int = .max) -> Bool {
        func letter(_ c: unichar) -> Bool {
            if c < 128 { return (65...90).contains(c) || (97...122).contains(c) }
            guard let scalar = Unicode.Scalar(c) else { return false }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter: return true
            default: return false
            }
        }
        func newline(_ c: unichar) -> Bool { c == 10 || c == 13 }
        func word(_ c: unichar) -> Bool {
            switch c {
            case 32, 33, 44, 46, 48...57, 58, 59, 63: return true // space, ! , . digits : ; ?
            default: return letter(c)
            }
        }
        let start = diff.changeStart
        guard start >= 0, start <= min(old.count, new.count) else { return false }
        var first = start
        while first > 0, !newline(old[first - 1]) {
            if start - first >= 2048 || [0x85, 0x2028, 0x2029].contains(old[first - 1]) { return false }
            first -= 1
        }
        guard start == first || word(old[start - 1]) else { return false }
        func safe(_ bytes: [unichar], end: Int) -> Bool {
            guard first < bytes.count, letter(bytes[first]), end >= start,
                  end <= bytes.count, end - start <= 2048 else { return false }
            if end == bytes.count {
                // Inserting at the end of an open comment or block has to
                // extend its range. A positional shift leaves that edge fixed.
                guard lastProtectedEnd < old.count, start >= lastProtectedEnd else { return false }
            } else {
                // Inserting directly before an image would move its opening "!".
                // The range shift keeps a start that equals the insertion point.
                if bytes[end] == 33, end + 1 < bytes.count, bytes[end + 1] == 91 { return false }
                if !newline(bytes[end]), !word(bytes[end]) { return false }
            }
            return bytes[start..<end].allSatisfy(word)
        }
        return safe(old, end: diff.changeEndOld) && safe(new, end: diff.changeEndNew)
    }

    static func protectedRanges(in source: NSString) -> [NSRange] {
        guard source.range(of: "[^", options: .literal).location != NSNotFound else { return [] }
        var ranges: [NSRange] = []
        var offset = 0
        var frontmatter = false
        var htmlBlock = false
        var definition = false
        var fence: Character?
        var fenceLength = 0
        while offset < source.length {
            let range = source.lineRange(for: NSRange(location: offset, length: 0))
            let line = source.substring(with: range).trimmingCharacters(in: .newlines)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            var content = trimmed
            while content.hasPrefix(">") { content = String(content.dropFirst()).trimmingCharacters(in: .whitespaces) }
            let listPrefix = Self.listPrefix.firstMatch(in: content, range: NSRange(location: 0, length: (content as NSString).length))
            if let listPrefix { content = (content as NSString).substring(from: NSMaxRange(listPrefix.range)) }
            let indentedCode = listPrefix == nil && (line.hasPrefix("    ") || line.hasPrefix("\t"))
            if let activeFence = fence {
                ranges.append(range)
                let closingRun = content.prefix(while: { $0 == activeFence }).count
                if activeFence == "$" && content.contains("$$")
                    || closingRun >= fenceLength && content.dropFirst(closingRun).trimmingCharacters(in: .whitespaces).isEmpty {
                    fence = nil
                }
                offset = NSMaxRange(range)
                continue
            }
            if !frontmatter, let marker = content.first, marker == "`" || marker == "~" || marker == "$" {
                let count = content.prefix(while: { $0 == marker }).count
                if count >= (marker == "$" ? 2 : 3), marker != "`" || !content.dropFirst(count).contains("`") {
                    fence = marker == "$" && content.dropFirst(2).contains("$$") ? nil : marker
                    fenceLength = count
                    ranges.append(range)
                    offset = NSMaxRange(range)
                    continue
                }
            }
            if offset == 0, line == "---" { frontmatter = true }
            if frontmatter {
                ranges.append(range)
                if offset > 0, line == "---" || line == "..." { frontmatter = false }
            } else {
                if Self.blockHTML.firstMatch(in: content, range: NSRange(location: 0, length: (content as NSString).length)) != nil { htmlBlock = true }
                if trimmed.isEmpty { htmlBlock = false }
                if content.hasPrefix("["), content.contains("]:") { definition = true }
                else if !trimmed.isEmpty, !line.hasPrefix("    "), !line.hasPrefix("\t") { definition = false }
                if htmlBlock || definition || indentedCode {
                    ranges.append(range)
                }
            }
            offset = NSMaxRange(range)
        }
        for regex in inlineProtected {
            ranges += regex.matches(in: source as String, range: NSRange(location: 0, length: source.length)).map(\.range)
        }
        var merged: [NSRange] = []
        for range in ranges.sorted(by: { $0.location < $1.location }) {
            if let last = merged.last, range.location <= NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else { merged.append(range) }
        }
        return merged
    }
}
