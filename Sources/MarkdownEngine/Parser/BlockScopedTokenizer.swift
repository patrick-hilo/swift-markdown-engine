//
//  BlockScopedTokenizer.swift
//  MarkdownEngine
//
//  The live tokenization pipeline. For each block from `BlockParser`:
//  block-level tokens (heading, blockquote, table, block LaTeX, code) come from
//  `BlockLevelTokenizer` (hand scanners, no regex), while ALL inline tokens come
//  from the AST (`InlineParser` → `InlineASTAdapter`). Results are offset back
//  into document coordinates. Fenced-code blocks emit only their code-block
//  token (no inline markup inside).
//

import Foundation

extension MarkdownTokenizer {

    /// Per-block memo (substring → block-relative tokens): only the edited block re-parses, O(change). FIFO-capped, locked.
    private struct BlockTokenKey: Hashable {
        let kind: BlockKind
        let excluded: [NSRange]
        let extensions: SourceCacheKey
        let source: SourceCacheKey
    }

    private static let blockTokenLock = NSLock()
    private static var blockTokenCache: [BlockTokenKey: [MarkdownToken]] = [:]
    private static var blockTokenOrder: [BlockTokenKey] = []
    private static var nextToEvict = 0
    private static let blockTokenCacheCap = 4096

    // Document-level token memo: re-tokenize only the touched blocks; the rest shift by the delta.
    private static let tokensLock = NSLock()
    private static var cachedTokenChars: [unichar]?
    private static var cachedTokens: [MarkdownToken]?
    /// Registry fingerprint the memo was computed under — a different set of
    /// registered extensions yields different tokens for identical text.
    private static var cachedTokenFingerprint: String = ""
    private static var cachedProtectedRanges: [NSRange] = []

    /// The live tokenizer: block-level tokens + inline AST tokens; fenced code emits only its code-block token.
    static func parseTokensViaAST(in text: String, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        let t0 = DispatchTime.now().uptimeNanoseconds
        defer {
            PerfTrace.note { "🗜️ tokenizer.static \(String(format: "%.2f", Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000))ms" }
        }
        let ns = text as NSString
        var registry = registry.preparingFootnoteContext(in: ns)
        let newLen = ns.length
        var newChars = [unichar](repeating: 0, count: newLen)
        if newLen > 0 { ns.getCharacters(&newChars, range: NSRange(location: 0, length: newLen)) }

        let blocks = BlockParser.parse(text, utf16Chars: newChars, registry: registry)

        tokensLock.lock()
        let prevChars = cachedTokenFingerprint == registry.fingerprint ? cachedTokenChars : nil
        let previousProtectedRanges = cachedProtectedRanges
        let prevTokens = cachedTokenFingerprint == registry.fingerprint ? cachedTokens : nil
        tokensLock.unlock()

        let result: [MarkdownToken]
        if let prevChars, let prevTokens {
            if let diff = BlockParser.scanDiff(old: prevChars, new: newChars) {
                registry.footnoteContextChanged = FootnoteContext.protectionChanged(
                    old: previousProtectedRanges, new: registry.footnoteExcludedRanges, diff: diff)
                result = incrementalTokens(oldChars: prevChars, prevTokens: prevTokens, newChars: newChars, blocks: blocks, ns: ns, diff: diff, registry: registry)?.tokens
                    ?? fullTokens(blocks: blocks, ns: ns, registry: registry, chars: newChars)
            } else {
                result = prevTokens   // identical text
            }
        } else {
            result = fullTokens(blocks: blocks, ns: ns, registry: registry, chars: newChars)
        }

        tokensLock.lock()
        cachedTokenChars = newChars; cachedTokens = result; cachedTokenFingerprint = registry.fingerprint
        cachedProtectedRanges = registry.footnoteExcludedRanges
        tokensLock.unlock()
        return result
    }

    /// Adopt an externally computed parse (DocumentParseState publishes its
    /// per-keystroke result) so static-path callers hit instead of re-splicing
    /// against a one-keystroke-stale cache.
    static func seedCache(chars: [unichar], tokens: [MarkdownToken], fingerprint: String = "", protectedRanges: [NSRange] = []) {
        tokensLock.lock()
        cachedTokenChars = chars; cachedTokens = tokens; cachedTokenFingerprint = fingerprint
        cachedProtectedRanges = protectedRanges
        tokensLock.unlock()
    }

    static func fullTokens(blocks: [Block], ns: NSString, registry: ExtensionRegistry = .empty,
                           chars: [unichar]? = nil) -> [MarkdownToken] {
        let registry = registry.preparingFootnoteContext(in: ns)
        var result: [MarkdownToken] = []
        // Repeated separators and list items are common on a full read.
        // Reuse at most one block per kind in this call only. Compare exact
        // UTF-16 slices in the existing buffer rather than allocating another
        // substring, hashing it and taking the shared memo lock on each hit.
        var last: [BlockKind: (units: ArraySlice<unichar>, tokens: [MarkdownToken])] = [:]
        for block in blocks {
            let range = block.range
            // Skip the substring and per-block memo for ordinary prose and
            // separators. Only the heading needs a block token in this set.
            if let chars {
                switch block.kind {
                case .blank, .paragraph, .thematicBreak, .list, .heading:
                    if !InlineParser.mayContainMarkup(chars[range.location..<range.upperBound], registry: registry) {
                        if block.kind == .heading {
                            result.append(contentsOf: BlockLevelTokenizer.heading(in: ns, range: range))
                        }
                        continue
                    }
                default: break
                }
            }
            let relative: [MarkdownToken]
            let local = registry.scoped(to: range)
            if let chars, range.length <= 4_096, local.footnoteExcludedRanges.isEmpty {
                let units = chars[range.location..<range.upperBound]
                if let entry = last[block.kind], entry.units.elementsEqual(units) {
                    relative = entry.tokens
                } else {
                    relative = cachedBlockTokens(kind: block.kind, sub: ns.substring(with: range), registry: local)
                    last[block.kind] = (units, relative)
                }
            } else {
                relative = cachedBlockTokens(kind: block.kind, sub: ns.substring(with: range), registry: local)
            }
            for token in relative { result.append(token.shifted(by: range.location)) }
        }
        return result
    }

    /// Reuse prefix/suffix tokens (suffix shifted) and re-tokenize only touched blocks,
    /// against a precomputed change region; nil to fall back to full.
    static func incrementalTokens(oldChars o: [unichar], prevTokens: [MarkdownToken], newChars n: [unichar], blocks: [Block], ns: NSString, diff: BufferDiff, registry: ExtensionRegistry = .empty) -> (tokens: [MarkdownToken], retok: Int)? {
        var registry = registry
        if !registry.footnoteContextPrepared {
            registry = registry.preparingFootnoteContext(in: ns)
            if registry.entries.contains(where: { $0.syntax.isFootnoteReference }) {
                registry.footnoteContextChanged = FootnoteContext.protectionChanged(
                    old: FootnoteContext.protectedRanges(in: String(utf16CodeUnits: o, count: o.count) as NSString),
                    new: registry.footnoteExcludedRanges, diff: diff)
            }
        }
        if registry.footnoteContextChanged { return nil }
        if MarkdownFrontMatter.changed(old: prevTokens.first.flatMap { $0.kind == .frontMatter ? $0.range : nil },
                                       new: blocks.first.flatMap { $0.kind == .frontMatter ? $0.range : nil },
                                       diff: diff) { return nil }
        let oldLen = o.count, newLen = n.count
        guard oldLen > 0, newLen > 0, !blocks.isEmpty else { return nil }

        let delta = diff.delta
        let changeStart = diff.changeStart, changeEndNew = diff.changeEndNew
        guard changeStart >= 0, diff.changeEndOld <= oldLen, changeEndNew <= newLen,
              changeStart <= diff.changeEndOld, changeStart <= changeEndNew else { return nil }

        // A fence/block-LaTeX/extension delimiter can pair with a distant partner and ripple far → full tokenization.
        let fences = registry.blockEntries.map(\.fenceChars)
        if BlockParser.hasBlockDelimiter(o, changeStart, diff.changeEndOld, fences: fences)
            || BlockParser.hasBlockDelimiter(n, changeStart, changeEndNew, fences: fences) { return nil }

        // New blocks touching the changed char range [changeStart, changeEndNew].
        // Blocks tile in order → the touching set is one contiguous run;
        // binary search replaces the O(#blocks) full scan per keystroke.
        var lo = 0, hi = blocks.count - 1
        while lo < hi {                       // first block ending >= changeStart
            let m = (lo + hi) / 2
            if NSMaxRange(blocks[m].range) >= changeStart { hi = m } else { lo = m + 1 }
        }
        var first = lo
        lo = 0; hi = blocks.count - 1
        while lo < hi {                       // last block starting <= changeEndNew
            let m = (lo + hi + 1) / 2
            if blocks[m].range.location <= changeEndNew { lo = m } else { hi = m - 1 }
        }
        let last = lo
        // Validate the run actually touches (mirrors the old filter exactly).
        if first > last || blocks[first].range.location > changeEndNew || NSMaxRange(blocks[last].range) < changeStart {
            return delta == 0 ? (prevTokens, 0) : nil
        }
        if first == last, blocks[first].kind == .table,
           let changed = changedTable(blocks[first].range, previous: prevTokens,
                                      old: o, new: n, diff: diff, registry: registry) {
            return (changed, 1)
        }
        lo = first
        hi = last

        // Widen the window until no previous token straddles either cut (a block's extent can change in place).
        var expanded = true
        while expanded {
            expanded = false
            for t in prevTokens {
                let cutStart = blocks[lo].range.location
                if t.range.location < cutStart, NSMaxRange(t.range) > cutStart {
                    while lo > 0, blocks[lo].range.location > t.range.location { lo -= 1; expanded = true }
                }
                let cutEndOld = NSMaxRange(blocks[hi].range) - delta
                if t.range.location < cutEndOld, NSMaxRange(t.range) > cutEndOld {
                    while hi < blocks.count - 1, NSMaxRange(blocks[hi].range) - delta < NSMaxRange(t.range) { hi += 1; expanded = true }
                }
            }
        }

        let regionStart = blocks[lo].range.location
        let regionEndOld = NSMaxRange(blocks[hi].range) - delta

        var result: [MarkdownToken] = []
        for t in prevTokens where NSMaxRange(t.range) <= regionStart { result.append(t) }   // prefix, unchanged
        for i in lo...hi {                                                                   // changed window, retokenized
            let off = blocks[i].range.location
            let rel = cachedBlockTokens(kind: blocks[i].kind, sub: ns.substring(with: blocks[i].range), registry: registry.scoped(to: blocks[i].range))
            result.append(contentsOf: rel.map { $0.shifted(by: off) })
        }
        for t in prevTokens where t.range.location >= regionEndOld { result.append(t.shifted(by: delta)) }  // suffix, shifted
        return (result, hi - lo + 1)
    }

    /// A table token spans its source except the final line break. When
    /// the only inline tokens are unchanged wiki-links and the text between
    /// them cannot introduce any markup, their UTF-16 offsets suffice.
    private static func changedTable(_ block: NSRange, previous: [MarkdownToken],
                                     old: [unichar], new: [unichar], diff: BufferDiff,
                                     registry: ExtensionRegistry) -> [MarkdownToken]? {
        let start = block.location
        guard diff.changeStart > start,
              let index = previous.firstIndex(where: { $0.range.location >= start }),
              previous[index].kind == .table, previous[index].range.location == start else { return nil }
        var end = NSMaxRange(block)
        if end > start, new[end - 1] == 10 { end -= 1 }
        if end > start, new[end - 1] == 13 { end -= 1 }
        let oldEnd = NSMaxRange(previous[index].range)
        guard end == oldEnd + diff.delta,
              (diff.changeEndOld < oldEnd && diff.changeEndNew < end) ||
              BlockParser.appendsBlankRow(to: oldEnd, old: old, new: new, diff: diff) else { return nil }

        var cursor = start
        var output = previous
        let span = NSRange(location: start, length: end - start)
        output[index] = MarkdownToken(kind: .table, range: span, contentRange: span, markerRanges: [])
        for i in (index + 1)..<previous.count {
            let item = previous[i]
            if item.range.location >= oldEnd {
                if diff.delta != 0 { output[i] = item.shifted(by: diff.delta) }
                continue
            }
            guard item.kind == .wikiLink, NSMaxRange(item.range) <= oldEnd,
                  NSMaxRange(item.range) <= diff.changeStart || item.range.location >= diff.changeEndOld else {
                return nil
            }
            let moved = item.range.location >= diff.changeEndOld && diff.delta != 0
                ? item.shifted(by: diff.delta) : item
            guard cursor <= moved.range.location,
                  !InlineParser.mayContainMarkup(new[cursor..<moved.range.location], registry: registry) else { return nil }
            output[i] = moved
            cursor = NSMaxRange(moved.range)
        }
        guard !InlineParser.mayContainMarkup(new[cursor..<end], registry: registry) else { return nil }
        return output
    }

    /// Cached block-relative tokens for `sub` (computed on miss); a pure memo over
    /// the token logic. The key carries the registry fingerprint — the same text
    /// tokenizes differently under a different extension set.
    static func cachedBlockTokens(kind: BlockKind, sub: String, registry: ExtensionRegistry = .empty) -> [MarkdownToken] {
        // A joined string would transcode every bridged substring before
        // we even know whether this block is already cached.
        let key = BlockTokenKey(kind: kind, excluded: registry.footnoteExcludedRanges,
                                extensions: SourceCacheKey(registry.fingerprint), source: SourceCacheKey(sub))
        blockTokenLock.lock()
        if let cached = blockTokenCache[key] {
            blockTokenLock.unlock()
            return cached
        }
        blockTokenLock.unlock()

        let blockLevel = BlockLevelTokenizer.tokens(for: kind, in: sub as NSString, registry: registry)
        // Fenced code is opaque — no inline markup inside it. Extension blocks
        // parse inlines over their CONTENT only (the fence lines are syntax —
        // a `$x$` in the info string must not become a latex token).
        let inline: [MarkdownToken]
        if kind == .fencedCode || kind == .frontMatter {
            inline = []
        } else if case .ext = kind, let block = blockLevel.first {
            let ns = sub as NSString
            let content = block.contentRange
            inline = content.length > 0
                ? InlineASTAdapter.tokens(from: InlineParser.parse(ns, range: content, registry: registry))
                : []
        } else {
            inline = InlineASTAdapter.tokens(from: InlineParser.parse(sub, registry: registry))
        }
        let computed = blockLevel + inline

        blockTokenLock.lock()
        if blockTokenCache[key] == nil {
            blockTokenCache[key] = computed
            if blockTokenOrder.count < blockTokenCacheCap {
                blockTokenOrder.append(key)
            } else {
                blockTokenCache[blockTokenOrder[nextToEvict]] = nil
                blockTokenOrder[nextToEvict] = key
                nextToEvict = (nextToEvict + 1) % blockTokenCacheCap
            }
        }
        blockTokenLock.unlock()
        return computed
    }
}

private extension MarkdownToken {
    /// Returns a copy with every range moved forward by `delta` UTF-16 units.
    func shifted(by delta: Int) -> MarkdownToken {
        func move(_ r: NSRange) -> NSRange {
            NSRange(location: r.location + delta, length: r.length)
        }
        return MarkdownToken(
            kind: kind,
            range: move(range),
            contentRange: move(contentRange),
            markerRanges: markerRanges.map(move)
        )
    }
}
