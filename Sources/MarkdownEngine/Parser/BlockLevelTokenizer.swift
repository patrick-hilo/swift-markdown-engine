//
//  BlockLevelTokenizer.swift
//  MarkdownEngine
//
//  Builds the block-level MarkdownTokens (heading, blockquote, fenced code,
//  table, block LaTeX) directly from already-classified block substrings —
//  replacing the legacy `parseTokens` regexes. Inline tokens come from the AST
//  (`InlineParser` → `InlineASTAdapter`); this only covers block-level kinds.
//
//  Token shapes are reproduced 1:1 from the old regex tokenizer so every
//  downstream consumer (ContextMenu, code/LaTeX detection, the NSImage render
//  passes) sees identical tokens. A parity check pins that during the swap.
//

import Foundation

enum BlockLevelTokenizer {

    private static let dollar: unichar = 0x24
    private static let hash: unichar = 0x23
    private static let gt: unichar = 0x3E
    private static let space: unichar = 0x20
    private static let tab: unichar = 0x09
    private static let lf: unichar = 0x0A
    private static let cr: unichar = 0x0D

    private static func isWS(_ c: unichar) -> Bool { c == space || c == tab }

    /// Content end (excludes trailing CR/LF) and next-line start for the line at `start`.
    private static func line(in s: NSString, from start: Int, until limit: Int? = nil) -> (contentEnd: Int, nextStart: Int) {
        let len = limit ?? s.length
        var i = start
        while i < len, s.character(at: i) != lf, s.character(at: i) != cr { i += 1 }
        let contentEnd = i
        if i < len, s.character(at: i) == cr { i += 1 }
        if i < len, s.character(at: i) == lf { i += 1 }
        return (contentEnd, i)
    }

    /// Block-level tokens for one block substring, dispatched by its kind.
    static func tokens(for kind: BlockKind, in sub: NSString, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        switch kind {
        case .frontMatter:
            let range = NSRange(location: 0, length: sub.length)
            return [MarkdownToken(kind: .frontMatter, range: range, contentRange: range, markerRanges: [])]
        case .fencedCode:  return codeBlock(in: sub)
        case .heading:     return heading(in: sub)
        case .blockquote:  return blockquote(in: sub)
        case .table:       return table(in: sub)
        case .blockLatex:  return blockLatex(in: sub)
        case .ext(let id): return extensionBlock(in: sub, id: id,
                                                 fence: registry.blockEntry(for: id)?.fence ?? "")
        case .paragraph, .list, .thematicBreak, .blank:
            return []
        }
    }

    // MARK: - Extension fenced block  (open fence line … closing fence line / EOF)

    private static func extensionBlock(in s: NSString, id: String, fence: String) -> [MarkdownToken] {
        let len = s.length
        guard len > 0 else { return [] }
        let afterOpenLine = line(in: s, from: 0).nextStart
        // Closing fence: the LAST line, when it starts with the fence (the
        // block parser guarantees no interior fence line).
        var closeStart = -1
        var closeEnd = -1
        if afterOpenLine < len, !fence.isEmpty {
            var lineStart = afterOpenLine
            while lineStart < len {
                let (contentEnd, next) = line(in: s, from: lineStart)
                if next >= len {
                    let text = s.substring(with: NSRange(location: lineStart, length: contentEnd - lineStart))
                    if text.hasPrefix(fence) { closeStart = lineStart; closeEnd = contentEnd }
                    break
                }
                if next <= lineStart { break }
                lineStart = next
            }
        }
        let contentEnd = closeStart >= 0 ? closeStart : len
        var markers = [NSRange(location: 0, length: afterOpenLine)]
        if closeStart >= 0 { markers.append(NSRange(location: closeStart, length: closeEnd - closeStart)) }
        return [MarkdownToken(
            kind: .extensionBlock(id),
            range: NSRange(location: 0, length: len),
            contentRange: NSRange(location: afterOpenLine, length: max(0, contentEnd - afterOpenLine)),
            markerRanges: markers)]
    }

    // MARK: - Heading  (legacy `^\s*(#{1,6}) +(.*)$`)

    /// A heading without inline markers can be read directly in document
    /// coordinates. Retain the same scanner for isolated block substrings.
    static func heading(in s: NSString, range: NSRange? = nil) -> [MarkdownToken] {
        let start = range?.location ?? 0
        let len = range?.upperBound ?? s.length
        var i = start
        while i < len, isWS(s.character(at: i)) { i += 1 }
        let hashStart = i
        while i < len, s.character(at: i) == hash { i += 1 }
        let hashEnd = i
        guard hashEnd > hashStart, hashEnd - hashStart <= 6,
              hashEnd < len, s.character(at: hashEnd) == space else { return [] }
        var contentStart = hashEnd
        while contentStart < len, s.character(at: contentStart) == space { contentStart += 1 }
        let lineEnd = line(in: s, from: start, until: len).contentEnd
        let tokenRange = NSRange(location: hashStart, length: lineEnd - hashStart)
        let markers = [NSRange(location: hashStart, length: hashEnd - hashStart),
                       NSRange(location: hashEnd, length: 1)]
        let content = NSRange(location: contentStart, length: max(0, lineEnd - contentStart))
        return [MarkdownToken(kind: .heading, range: tokenRange, contentRange: content, markerRanges: markers)]
    }

    // MARK: - Blockquote  (legacy `^[ \t]{0,3}((?:>[ \t]?)+)(.*)$`, one token per line)

    private static func blockquote(in s: NSString) -> [MarkdownToken] {
        let len = s.length
        var tokens: [MarkdownToken] = []
        var lineStart = 0
        while lineStart < len {
            let (contentEnd, nextStart) = line(in: s, from: lineStart)
            var i = lineStart
            var indent = 0
            while i < contentEnd, indent < 3, isWS(s.character(at: i)) { i += 1; indent += 1 }
            let markerStart = i
            if i < contentEnd, s.character(at: i) == gt {
                while i < contentEnd, s.character(at: i) == gt {
                    i += 1
                    if i < contentEnd, isWS(s.character(at: i)) { i += 1 }
                }
                let markerEnd = i
                tokens.append(MarkdownToken(
                    kind: .blockquote,
                    range: NSRange(location: lineStart, length: contentEnd - lineStart),
                    contentRange: NSRange(location: markerEnd, length: contentEnd - markerEnd),
                    markerRanges: [NSRange(location: markerStart, length: markerEnd - markerStart)]))
            }
            if nextStart <= lineStart { break }
            lineStart = nextStart
        }
        return tokens
    }

    // MARK: - Fenced code  (legacy ```lang\n…\n```)

    private static func codeBlock(in s: NSString) -> [MarkdownToken] {
        let len = s.length
        guard len >= 3 else { return [] }
        let afterOpenLine = line(in: s, from: 0).nextStart
        let last = s.lineRange(for: NSRange(location: len - 1, length: 0))
        guard last.location >= afterOpenLine, let closing = CodeFence(s.substring(with: last)) else { return [] }
        return [MarkdownToken(
            kind: .codeBlock,
            range: NSRange(location: 0, length: last.location + closing.width),
            contentRange: NSRange(location: afterOpenLine, length: last.location - afterOpenLine),
            markerRanges: [NSRange(location: 0, length: afterOpenLine),
                           NSRange(location: last.location, length: closing.width)])]
    }

    // MARK: - Table

    /// BlockParser has already checked the header, rule and every row.
    /// The token covers exactly this block except for its final line break.
    private static func table(in s: NSString) -> [MarkdownToken] {
        var end = s.length
        if end > 0, s.character(at: end - 1) == lf { end -= 1 }
        if end > 0, s.character(at: end - 1) == cr { end -= 1 }
        guard end > 0 else { return [] }
        let range = NSRange(location: 0, length: end)
        return [MarkdownToken(kind: .table, range: range, contentRange: range, markerRanges: [])]
    }

    // MARK: - Block LaTeX  (legacy `(?s)(?<!\$)\$\$(.+?)\$\$`)

    private static func blockLatex(in s: NSString) -> [MarkdownToken] {
        let len = s.length
        var tokens: [MarkdownToken] = []
        var i = 0
        while i + 1 < len {
            if s.character(at: i) == dollar, s.character(at: i + 1) == dollar {
                if i > 0, s.character(at: i - 1) == dollar { i += 1; continue }   // (?<!\$)
                var j = i + 2
                var closeAt = -1
                while j + 1 < len {
                    if s.character(at: j) == dollar, s.character(at: j + 1) == dollar, j > i + 2 {
                        closeAt = j; break
                    }
                    j += 1
                }
                if closeAt >= 0 {
                    tokens.append(MarkdownToken(
                        kind: .blockLatex,
                        range: NSRange(location: i, length: (closeAt + 2) - i),
                        contentRange: NSRange(location: i + 2, length: closeAt - (i + 2)),
                        markerRanges: [NSRange(location: i, length: 2),
                                       NSRange(location: closeAt, length: 2)]))
                    i = closeAt + 2
                    continue
                }
            }
            i += 1
        }
        return tokens
    }
}
