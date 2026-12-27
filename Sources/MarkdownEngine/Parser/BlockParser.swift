//
//  BlockParser.swift
//  MarkdownEngine
//
//  Phase 1 of the regex→AST refactor: the block-structure pass. Splits the
//  document into a flat, gap-free (tiling) sequence of blocks following the
//  CommonMark two-phase model — block structure first, inline content later.
//  Inline parsing happens per inline-bearing block in a separate step.
//
//  Ranges are absolute UTF-16 NSRanges into the source (the editor is
//  NSTextView / TextKit-2 based, so UTF-16 offsets are the native currency).
//  Storing relative widths (green-tree style, for cheap incremental reparse)
//  is a deliberate Phase 3 concern and intentionally deferred here.
//
//  Line classification mirrors the recognition the current regex tokenizer /
//  styler perform, so block ranges line up with today's tokens:
//    • heading        — headingRegex        `^\s*#{1,6} +…`
//    • thematic break — styler HR pattern   `^\s*(-{3,}|\*{3,}|_{3,})\s*$`
//    • fenced code    — codeBlockRegex       opening/closing ``` line
//    • blockquote     — blockquoteRegex     `^[ \t]{0,3}(>…)`
//

import Foundation

/// The block-level classification of a run of lines.
enum BlockKind: Hashable {
    case paragraph       // inline-bearing
    case heading         // single ATX line (`# …`), inline-bearing content
    case blockquote      // consecutive `>` lines, inline-bearing per line
    case list            // consecutive list-item lines (`-`/`*`/`+` or `1.`/`1)`)
    case frontMatter     // closed, unambiguous YAML metadata at document offset zero
    case fencedCode      // ```…``` — opaque (no inline parsing inside)
    case blockLatex      // $$…$$ — opaque
    case table           // GFM table — opaque (rendered as a unit)
    case thematicBreak   // `---` / `***` / `___` — produces no token today
    case blank           // blank / whitespace-only line(s) — separator
    case ext(String)     // extension-supplied fenced block (id), inline-bearing content
}

/// One block; `range` is the absolute UTF-16 span of its lines, tiling with no gaps.
struct Block: Equatable {
    let kind: BlockKind
    let range: NSRange
}

/// A resolved contiguous change between two buffer states, in UTF-16 units.
/// `changeStart ..< changeEndOld` in the old buffer was replaced by
/// `changeStart ..< changeEndNew` in the new one. The region may be wider
/// than the minimal diff — splice logic only requires containment.
struct BufferDiff {
    let changeStart: Int
    let changeEndOld: Int
    let changeEndNew: Int
    let delta: Int
}

enum BlockParser {

    private static let cacheLock = NSLock()
    private static var cachedChars: [unichar]?     // UTF-16 buffer of the last parse
    private static var cachedBlocks: [Block]?
    /// Registry fingerprint the memo was computed under — extension fences
    /// change the block structure of identical text.
    private static var cachedFingerprint: String = ""

    /// Splits `text` into gap-free tiling blocks; memoizes the last parse so both per-keystroke callers share one line-scan.
    /// Pass `utf16Chars` when the caller already extracted the buffer (must match `text`).
    static func parse(_ text: String, utf16Chars: [unichar]? = nil, registry: ExtensionRegistry = .empty) -> [Block] {
        let textNS = text as NSString
        let newLen = textNS.length
        let newChars: [unichar]
        if let utf16Chars, utf16Chars.count == newLen {
            newChars = utf16Chars
        } else {
            var buffer = [unichar](repeating: 0, count: newLen)
            if newLen > 0 { textNS.getCharacters(&buffer, range: NSRange(location: 0, length: newLen)) }
            newChars = buffer
        }

        cacheLock.lock()
        let prevChars = cachedFingerprint == registry.fingerprint ? cachedChars : nil
        let prevBlocks = cachedFingerprint == registry.fingerprint ? cachedBlocks : nil
        cacheLock.unlock()

        if let prevChars, let prevBlocks {
            // Identical text → memcmp hit (the scan below would walk O(doc)).
            if equalBuffers(prevChars, newChars) { return prevBlocks }
            if let diff = scanDiff(old: prevChars, new: newChars),
               let (incr, _) = incrementalParse(oldChars: prevChars, oldBlocks: prevBlocks, newChars: newChars, newNS: textNS, diff: diff, registry: registry) {
                cacheLock.lock(); cachedChars = newChars; cachedBlocks = incr; cachedFingerprint = registry.fingerprint; cacheLock.unlock()
                return incr
            }
        }

        let blocks = computeBlocks(text, registry: registry)
        cacheLock.lock(); cachedChars = newChars; cachedBlocks = blocks; cachedFingerprint = registry.fingerprint; cacheLock.unlock()
        return blocks
    }

    /// Adopt an externally computed parse (DocumentParseState publishes its
    /// per-keystroke result) so static-path callers — the restyle's
    /// DocumentAST.parse above all — take the memcmp hit instead of
    /// re-splicing against a one-keystroke-stale cache.
    static func seedCache(chars: [unichar], blocks: [Block], fingerprint: String = "") {
        cacheLock.lock(); cachedChars = chars; cachedBlocks = blocks; cachedFingerprint = fingerprint; cacheLock.unlock()
    }

    private static func equalBuffers(_ a: [unichar], _ b: [unichar]) -> Bool {
        guard a.count == b.count else { return false }
        if a.isEmpty { return true }
        return a.withUnsafeBytes { ap in
            b.withUnsafeBytes { bp in memcmp(ap.baseAddress!, bp.baseAddress!, ap.count) == 0 }
        }
    }

    /// Common prefix/suffix scan; nil when the buffers are identical.
    static func scanDiff(old: [unichar], new: [unichar]) -> BufferDiff? {
        let oldLen = old.count, newLen = new.count
        var p = 0
        let maxPre = min(oldLen, newLen)
        while p < maxPre, old[p] == new[p] { p += 1 }
        if p == oldLen, oldLen == newLen { return nil }
        var s = 0
        let maxSuf = maxPre - p
        while s < maxSuf, old[oldLen - 1 - s] == new[newLen - 1 - s] { s += 1 }
        return BufferDiff(changeStart: p, changeEndOld: oldLen - s, changeEndNew: newLen - s, delta: newLen - oldLen)
    }

    /// Does any LINE touched by `[lo, hi)` contain a `$$` or ``` that can ripple?
    /// Line-expanded, not just ±3 around the edit: block delimiters are
    /// line-classified with a TRIMMED prefix (`isBlockLatexOpen`), so editing
    /// the leading whitespace of an indented `$$` opener flips the pairing
    /// from arbitrarily far away from the literal `$$`. The boundary walk is
    /// capped; hitting the cap reports a delimiter (conservative full parse).
    static func hasBlockDelimiter(_ buf: [unichar], _ lo: Int, _ hi: Int, fences: [[unichar]] = []) -> Bool {
        let cap = 4096
        var start = max(0, lo - 3)
        var steps = 0
        while start > 0, buf[start - 1] != 0x0A, buf[start - 1] != 0x0D {
            start -= 1
            steps += 1
            if steps > cap { return true }
        }
        var end = min(buf.count, hi + 3)
        steps = 0
        while end < buf.count, buf[end] != 0x0A, buf[end] != 0x0D {
            end += 1
            steps += 1
            if steps > cap { return true }
        }
        var i = start
        while i < end {
            if buf[i] == 0x24 {                                          // $
                if i + 1 < end, buf[i + 1] == 0x24 { return true }       // $$
            } else if buf[i] == 0x60 || buf[i] == 0x7E, i + 2 < end,
                      buf[i + 1] == buf[i], buf[i + 2] == buf[i] {
                return true                                              // ```
            }
            // Extension fences pair with a distant partner exactly like ``` —
            // an edit touching one must force the full reparse too.
            for fence in fences where !fence.isEmpty && buf[i] == fence[0] {
                if i + fence.count <= end {
                    var match = true
                    for (k, u) in fence.enumerated() where buf[i + k] != u { match = false; break }
                    if match { return true }
                }
            }
            i += 1
        }
        return false
    }

    /// Splice-parse against a precomputed change region (descriptor- or scan-derived):
    /// reparse the affected block window, splice between untouched prefix/suffix; nil to fall back to full.
    static func incrementalParse(oldChars o: [unichar], oldBlocks: [Block], newChars n: [unichar], newNS: NSString, diff: BufferDiff, registry: ExtensionRegistry = .empty) -> (blocks: [Block], window: Int)? {
        guard !oldBlocks.isEmpty else { return nil }
        let oldLen = o.count, newLen = n.count
        guard oldLen > 0, newLen > 0 else { return nil }

        let delta = diff.delta
        let changeStart = diff.changeStart
        let changeEnd = diff.changeEndOld       // [changeStart, changeEnd) in old
        guard changeStart >= 0, changeEnd <= oldLen, diff.changeEndNew <= newLen,
              changeStart <= changeEnd, changeStart <= diff.changeEndNew else { return nil }

        // A fence/block-LaTeX/extension delimiter in the edit can pair with a distant partner → full reparse.
        let fences = registry.blockEntries.map(\.fenceChars)
        if hasBlockDelimiter(o, changeStart, changeEnd, fences: fences)
            || hasBlockDelimiter(n, changeStart, diff.changeEndNew, fences: fences) {
            return nil
        }

        // A delimiter can be far from the edit which first turns an
        // introductory line into a key. Never recognize a header at the
        // start of an arbitrary splice or scan the body of a known header
        // on a keystroke below it.
        let previous = oldBlocks.first?.kind == .frontMatter ? oldBlocks.first?.range : nil
        let previousEnd = previous.map(NSMaxRange)
        if previousEnd.map({ changeStart < $0 || oldLen == $0 }) ?? true {
            let current = MarkdownFrontMatter.range(in: newNS)
            if MarkdownFrontMatter.changed(old: previous, new: current, diff: diff) { return nil }
        }

        // 2. Affected old-block window (±1 block margin for merges/splits).
        // Blocks tile the document in order — binary search instead of the
        // linear walks that cost O(#blocks) per keystroke in large documents.
        var lo = 0, hi = oldBlocks.count - 1
        while lo < hi {                       // last block starting <= changeStart
            let m = (lo + hi + 1) / 2
            if oldBlocks[m].range.location <= changeStart { lo = m } else { hi = m - 1 }
        }
        let firstIdx = lo
        if oldBlocks[firstIdx].kind == .table,
           preservesBodyRow(oldBlocks[firstIdx].range, old: o, new: n, diff: diff) ||
           appendsBlankRow(to: oldBlocks[firstIdx].range.upperBound, old: o, new: n, diff: diff) {
            var result = oldBlocks
            let original = oldBlocks[firstIdx].range
            result[firstIdx] = Block(kind: .table, range: NSRange(location: original.location, length: original.length + delta))
            if delta != 0 {
                for index in (firstIdx + 1)..<result.count { result[index] = result[index].shifted(by: delta) }
            }
            return (result, 1)
        }
        lo = 0; hi = oldBlocks.count - 1
        while lo < hi {                       // first block ending >= changeEnd
            let m = (lo + hi) / 2
            if NSMaxRange(oldBlocks[m].range) >= changeEnd { hi = m } else { lo = m + 1 }
        }
        let lastIdx = lo
        let winFirst = max(0, min(firstIdx, lastIdx) - 1)
        let winLast = min(oldBlocks.count - 1, max(firstIdx, lastIdx) + 1)

        // 3. Opaque multi-line blocks (fences / block LaTeX) in the window are
        // fine for INTERIOR edits: the window contains each block wholly, the
        // ±3 delimiter guard above already bailed on any edit that creates,
        // destroys, or touches a ``` / $$ pairing, and an edit that UN-closes
        // a block (trailing chars on its closer line) makes the reparsed block
        // reach the window end — caught by the trailing guard below. Typing
        // inside a code block used to fall back to a full O(doc) reparse on
        // every keystroke because of an unconditional bail here.

        // 4. Window → new-text range (window start is before the edit → unchanged).
        let winStart = oldBlocks[winFirst].range.location
        let winEndNew = NSMaxRange(oldBlocks[winLast].range) + delta
        guard winStart >= 0, winEndNew >= winStart, winEndNew <= newLen else { return nil }

        // 5. Reparse just the window substring, shift to absolute new coords.
        let windowText = newNS.substring(with: NSRange(location: winStart, length: winEndNew - winStart))
        let reparsed = computeBlocks(windowText, registry: registry, atDocumentStart: winStart == 0).map { $0.shifted(by: winStart) }
        // A trailing fence/latex/extension block reaching the window end might continue past it.
        if let last = reparsed.last, NSMaxRange(last.range) >= winEndNew {
            switch last.kind {
            case .fencedCode, .blockLatex, .ext: return nil
            case .table:
                // Deleting a gap can join a previously separate pipe row to
                // the table. The first line outside the window would be lost
                // from the grid even though the block ranges still tile.
                if winEndNew < newLen {
                    let line = newNS.lineRange(for: NSRange(location: winEndNew, length: 0))
                    if isTableRow(newNS.substring(with: line)) { return nil }
                }
            case .paragraph:
                // The edit may have dissolved the separator that used to end
                // this paragraph (backspace-joining two paragraphs): if the
                // suffix ALSO starts with a paragraph, the two would need to
                // MERGE — a full parse never yields adjacent paragraphs. The
                // splice can't merge across the cut, so fall back.
                if winLast + 1 < oldBlocks.count, oldBlocks[winLast + 1].kind == .paragraph {
                    return nil
                }
            default: break
            }
        }

        // Keep the entire suffix in the final array. A keystroke near the start
        // of a long document can shift hundreds of thousands of ranges.
        let suffix = oldBlocks[(winLast + 1)...]
        var result: [Block] = []
        result.reserveCapacity(winFirst + reparsed.count + suffix.count)
        result.append(contentsOf: oldBlocks[..<winFirst])
        result.append(contentsOf: reparsed)
        if delta == 0 {
            result.append(contentsOf: suffix)
        } else {
            for block in suffix { result.append(block.shifted(by: delta)) }
        }

        // 7. Validate gap-free tiling of [0, newLen); else full reparse.
        var cursor = 0
        for b in result {
            if b.range.location != cursor { return nil }
            cursor = NSMaxRange(b.range)
        }
        guard cursor == newLen else { return nil }
        return (result, reparsed.count)
    }

    static func computeBlocks(_ text: String, registry: ExtensionRegistry = .empty, atDocumentStart: Bool = true) -> [Block] {
        let nsText = text as NSString
        let length = nsText.length
        guard length > 0 else { return [] }

        // 1. Slice into physical lines (each includes its trailing newline).
        var lines: [NSRange] = []
        let header = atDocumentStart ? MarkdownFrontMatter.range(in: nsText) : nil
        var cursor = header.map(NSMaxRange) ?? 0
        while cursor < length {
            let r = nsText.lineRange(for: NSRange(location: cursor, length: 0))
            lines.append(r)
            cursor = NSMaxRange(r)
        }

        func lineText(_ i: Int) -> String { nsText.substring(with: lines[i]) }

        // A table rule needs at least "-|-", or "|-|" for one column.
        // Look only at that line's prefix before scanning a long paragraph
        // for pipes. Keep Unicode whitespace for the full check below.
        func possibleRule(after index: Int) -> Bool {
            guard index + 1 < lines.count else { return false }
            let rule = lines[index + 1]
            guard rule.length >= 3 else { return false }
            switch nsText.character(at: rule.location) {
            case 45, 58, 124, 9...13, 32, 128...: return true
            default: return false
            }
        }

        // Once a run has no closer, a later run of at least the same
        // length cannot have one either. Avoid rescanning malformed input.
        var unmatched: [UInt8: Int] = [:]
        func fenceCloseIndex(from start: Int, opening: CodeFence) -> Int? {
            guard opening.count < unmatched[opening.marker, default: Int.max] else { return nil }
            for scan in (start + 1)..<lines.count {
                if let fence = CodeFence(lineText(scan)), fence.closes(opening) { return scan }
            }
            unmatched[opening.marker] = opening.count
            return nil
        }

        /// Line index of the `$$` closing a block-LaTeX run opened at `start`; nil if none.
        func blockLatexCloseIndex(from start: Int) -> Int? {
            let open = lineText(start).trimmingCharacters(in: .whitespacesAndNewlines)
            if open.dropFirst(2).contains("$$") { return start }
            var j = start + 1
            while j < lines.count { if lineText(j).contains("$$") { return j }; j += 1 }
            return nil
        }

        func blankLine(_ index: Int) -> Bool {
            switch nsText.character(at: lines[index].location) {
            case 10, 13: return true
            case 33...126: return false
            default: return isBlank(lineText(index))
            }
        }

        // An ASCII letter at column zero can start prose, a table or an
        // extension block. Avoid building a bridged String for plain prose.
        func definitelyProse(_ index: Int) -> Bool {
            guard registry.blockEntries.isEmpty else { return false }
            switch nsText.character(at: lines[index].location) {
            case 65...90, 97...122: return !possibleRule(after: index)
            default: return false
            }
        }

        // Paragraph: merge consecutive plain (non-blank, non-special) lines.
        func paragraphEnd(_ i: Int) -> Int {
            var end = i
            while end + 1 < lines.count {
                if blankLine(end + 1) { break }
                if definitelyProse(end + 1) { end += 1; continue }
                let next = lineText(end + 1)
                if isThematicBreak(next) || isHeading(next) || isBlockquote(next) || isListItem(next) { break }
                // A table (row + separator), a CLOSED code fence, a
                // block-LaTeX run, or an extension fence interrupts it —
                // an unclosed opener stays part of the paragraph.
                if let opening = CodeFence(next), fenceCloseIndex(from: end + 1, opening: opening) != nil { break }
                if possibleRule(after: end + 1), tableHeader(next, separator: lineText(end + 2)) { break }
                if isBlockLatexOpen(next), blockLatexCloseIndex(from: end + 1) != nil { break }
                if registry.blockEntry(opening: next) != nil { break }
                end += 1
            }
            return end
        }

        // 2. Classify + group.
        var blocks: [Block] = []
        if let header { blocks.append(Block(kind: .frontMatter, range: header)) }
        var i = 0
        while i < lines.count {
            if blankLine(i) {
                var end = i
                while end + 1 < lines.count, blankLine(end + 1) { end += 1 }
                blocks.append(Block(kind: .blank, range: union(lines[i...end])))
                i = end + 1
                continue
            }
            if definitelyProse(i) {
                let end = paragraphEnd(i)
                blocks.append(Block(kind: .paragraph, range: union(lines[i...end])))
                i = end + 1
                continue
            }
            let line = lineText(i)

            if let opening = CodeFence(line), let end = fenceCloseIndex(from: i, opening: opening) {
                blocks.append(Block(kind: .fencedCode, range: union(lines[i...end])))
                i = end + 1

            } else if isThematicBreak(line) {
                blocks.append(Block(kind: .thematicBreak, range: lines[i]))
                i += 1

            } else if isHeading(line) {
                blocks.append(Block(kind: .heading, range: lines[i]))
                i += 1

            } else if isBlockquote(line) {
                var end = i
                while end + 1 < lines.count, isBlockquote(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .blockquote, range: union(lines[i...end])))
                i = end + 1

            } else if isListItem(line) {
                // Consecutive list-item lines form one list block; per-item detail is parsed in DocumentAST.
                var end = i
                while end + 1 < lines.count, isListItem(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .list, range: union(lines[i...end])))
                i = end + 1

            } else if possibleRule(after: i), tableHeader(line, separator: lineText(i + 1)) {
                var end = i + 1
                while end + 1 < lines.count, isTableRow(lineText(end + 1)) { end += 1 }
                blocks.append(Block(kind: .table, range: union(lines[i...end])))
                i = end + 1

            } else if isBlockLatexOpen(line), let end = blockLatexCloseIndex(from: i) {
                // Block LaTeX `$$…$$` — a single line or a `$$`-delimited run.
                blocks.append(Block(kind: .blockLatex, range: union(lines[i...end])))
                i = end + 1

            } else if let entry = registry.blockEntry(opening: line) {
                // Extension fenced block: consume through the closing fence
                // line (or to EOF if none) — mirrors ``` semantics. Built-ins
                // classify first, so a fence colliding with a built-in line
                // form never reaches here.
                var end = lines.count - 1
                var scan = i + 1
                while scan < lines.count {
                    if lineText(scan).hasPrefix(entry.fence) { end = scan; break }
                    scan += 1
                }
                blocks.append(Block(kind: .ext(entry.id), range: union(lines[i...end])))
                i = end + 1

            } else {
                let end = paragraphEnd(i)
                blocks.append(Block(kind: .paragraph, range: union(lines[i...end])))
                i = end + 1
            }
        }
        return blocks
    }

    // MARK: - Line classification

    /// Inspect only the start for the common case of prose. Repeatedly
    /// trimming and counting a whole Unicode line dominated the block pass.
    private static func firstContent(_ line: String) -> Unicode.Scalar? {
        line.unicodeScalars.first { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private static func isBlank(_ line: String) -> Bool {
        firstContent(line) == nil
    }

    /// `^\s*(-{3,}|\*{3,}|_{3,})\s*$` — a solid run of 3+ of one of `- * _`.
    private static func isThematicBreak(_ line: String) -> Bool {
        guard let marker = firstContent(line), marker == "-" || marker == "*" || marker == "_" else { return false }
        let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = t.first, first == "-" || first == "*" || first == "_", t.count >= 3 else { return false }
        return t.allSatisfy { $0 == first }
    }

    /// `^\s*#{1,6} +…` — 1–6 hashes after optional indent, then at least one space.
    private static func isHeading(_ line: String) -> Bool {
        var rest = Substring(line).drop { $0 == " " || $0 == "\t" }
        var hashes = 0
        while let c = rest.first, c == "#" { hashes += 1; rest = rest.dropFirst() }
        guard (1...6).contains(hashes) else { return false }
        return rest.first == " "
    }

    /// `^[ \t]{0,3}>…` — up to 3 leading spaces/tabs, then a `>`.
    private static func isBlockquote(_ line: String) -> Bool {
        var rest = Substring(line)
        var indent = 0
        while indent < 3, let c = rest.first, c == " " || c == "\t" {
            rest = rest.dropFirst(); indent += 1
        }
        return rest.first == ">"
    }

    /// A list-item line: optional indent, a bullet (`-`/`*`/`+`) or ordered marker (`1.`/`1)`), then a space/tab.
    static func isListItem(_ line: String) -> Bool {
        var rest = Substring(line).drop { $0 == " " || $0 == "\t" }
        guard let first = rest.first else { return false }
        if first == "-" || first == "*" || first == "+" {
            rest = rest.dropFirst()
        } else if first.isNumber {
            var digits = 0
            while let c = rest.first, c.isNumber, digits < 9 { rest = rest.dropFirst(); digits += 1 }
            guard let d = rest.first, d == "." || d == ")" else { return false }
            rest = rest.dropFirst()
        } else {
            return false
        }
        // A space/tab must follow the marker — a bare `-`/`*`/`1.` stays literal (pre-AST bullet behavior).
        guard let after = rest.first else { return false }
        return after == " " || after == "\t"
    }

    /// Only try the alignment rule for a header containing a pipe. Most
    /// paragraphs never need to materialize the following line here.
    private static func tableHeader(_ line: String, separator: @autoclosure () -> String) -> Bool {
        guard line.utf8.contains(0x7C) else { return false }
        let rule = separator().trimmingCharacters(in: .whitespacesAndNewlines)
        guard rule.utf8.contains(0x7C) else { return false }
        var body = rule[...]
        if body.first == "|" { body.removeFirst() }
        if body.last == "|" { body.removeLast() }
        let cells = body.split(separator: "|", omittingEmptySubsequences: false)
        for cell in cells {
            var bytes = cell.utf8[...]
            while bytes.first == 32 || bytes.first == 9 { bytes.removeFirst() }
            while bytes.last == 32 || bytes.last == 9 { bytes.removeLast() }
            if bytes.first == 58 { bytes.removeFirst() }
            if bytes.last == 58 { bytes.removeLast() }
            guard !bytes.isEmpty, bytes.allSatisfy({ $0 == 45 }) else { return false }
        }
        let title = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cells.count > 1 || (hasOuterPipes(title) && hasOuterPipes(rule)) else { return false }
        return TableSourceRow(title).columnCount == cells.count
    }

    /// Tab inserts a complete empty row just before the optional final LF.
    /// The new line has outer pipes, so it belongs to the same table.
    static func appendsBlankRow(to upperBound: Int, old: [unichar], new: [unichar], diff: BufferDiff) -> Bool {
        guard upperBound > 0, upperBound <= old.count, diff.delta >= 4,
              diff.changeStart == diff.changeEndOld else { return false }
        let start = upperBound - (old[upperBound - 1] == 10 ? 1 : 0)
        let end = start + diff.delta
        guard start > 0, old[start - 1] == 124, diff.changeStart == start,
              end == diff.changeEndNew, end <= new.count, new[start] == 10,
              new[start + 1] == 124, new[end - 1] == 124 else { return false }
        return new[(start + 2)..<(end - 1)].allSatisfy { $0 == 32 || $0 == 124 }
    }

    /// A change strictly inside an outer-pipe data row cannot affect its
    /// header or its neighbours. Reject line breaks and changed delimiters.
    private static func preservesBodyRow(_ table: NSRange, old: [unichar], new: [unichar], diff: BufferDiff) -> Bool {
        let start = diff.changeStart, end = diff.changeEndOld
        guard start > table.location, end < NSMaxRange(table),
              let first = old[table.location..<start].firstIndex(of: 10),
              let second = old[(first + 1)..<start].firstIndex(of: 10),
              start > second + 1 else { return false }
        // NSString.lineRange also splits at bare CR and Unicode line
        // separators. Only the two confirmed LF boundaries above may
        // conservatively exclude a table from the fast path.
        func breaksLine(_ unit: unichar) -> Bool {
            switch unit {
            case 10...13, 0x85, 0x2028, 0x2029: return true
            default: return false
            }
        }
        let row = (old[(second + 1)..<start].lastIndex(where: breaksLine) ?? second) + 1
        guard row < start, old[row] == 124 else { return false }
        func safe(_ units: ArraySlice<unichar>) -> Bool {
            !units.contains { breaksLine($0) || $0 == 124 }
        }
        guard safe(old[start..<end]), safe(new[start..<diff.changeEndNew]) else { return false }
        let last = old[end..<NSMaxRange(table)].firstIndex(where: breaksLine) ?? NSMaxRange(table)
        guard end < last, old[last - 1] == 124, last + diff.delta - row >= 3 else { return false }
        return hasOuterPipes(String(decoding: new[row..<(last + diff.delta)], as: UTF16.self))
    }

    private static func hasOuterPipes(_ line: String) -> Bool {
        line.hasPrefix("|") && line.hasSuffix("|") && line.utf8.count >= 3
    }

    /// Keep adjacent prose, code and list items out of the table. An escaped
    /// delimiter or a pipe inside inline code cannot make prose into a row.
    private static func isTableRow(_ line: String) -> Bool {
        guard line.utf8.contains(0x7C) else { return false }
        let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if hasOuterPipes(value) { return true }
        return !startsOtherBlock(value) && TableSourceRow(value).columnCount >= 2
    }

    static func startsOtherBlock(_ line: String) -> Bool {
        isHeading(line) || isBlockquote(line) || isListItem(line) ||
            CodeFence(line) != nil || isBlockLatexOpen(line)
    }

    /// A block-LaTeX opener: a line whose content starts with `$$`.
    private static func isBlockLatexOpen(_ line: String) -> Bool {
        firstContent(line) == "$" && line.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("$$")
    }

    private static func union(_ ranges: ArraySlice<NSRange>) -> NSRange {
        let lo = ranges.first!.location
        let hi = NSMaxRange(ranges.last!)
        return NSRange(location: lo, length: hi - lo)
    }
}

private extension Block {
    /// A copy with the range moved by `d` UTF-16 units.
    func shifted(by d: Int) -> Block {
        Block(kind: kind, range: NSRange(location: range.location + d, length: range.length))
    }
}
