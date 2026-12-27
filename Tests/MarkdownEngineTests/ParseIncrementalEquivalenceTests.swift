//
//  ParseIncrementalEquivalenceTests.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 11.07.26.
//
//  Differential fuzz for the incremental parse pipeline: after every random
//  edit, DocumentParseState (descriptor-driven and scan-driven) must produce
//  tokens identical to a from-scratch full parse, and the incremental backtick
//  census must equal the full scan. The incremental paths may fall back —
//  equivalence is the only contract.
//

import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Incremental parse ≡ full parse")
struct ParseIncrementalEquivalenceTests {

    // Deterministic PRNG (SplitMix64) — reproducible failures.
    private struct Rng {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func int(_ upper: Int) -> Int { upper <= 0 ? 0 : Int(next() % UInt64(upper)) }
        mutating func pick<T>(_ a: [T]) -> T { a[int(a.count)] }
    }

    private static let lineTemplates = [
        "Plain prose with **bold** and *italic* text here.",
        "# Heading level one",
        "## Second heading",
        "- list item with `inline code`",
        "1. ordered item",
        "> a blockquote line",
        "| a | b |", "|---|---|", "| 1 | 2 |",
        "```swift", "let x = 1", "```",
        "$$", "E = mc^2", "$$",
        "A [[Wiki Link]] and ==highlight== and ~~strike~~.",
        "Inline $x^2$ latex and an ![[embed.png]] image.",
        "",
    ]

    private static let editSnippets = [
        "x", "ab", " ", "\n", "`", "``", "```", "$", "$$", "**", "- ", "# ",
        "| c |", "[[N]]", "\n\n", "word and more",
    ]

    private func makeDoc(_ rng: inout Rng, lines: Int) -> String {
        var out: [String] = []
        for _ in 0..<lines { out.append(rng.pick(Self.lineTemplates)) }
        return out.joined(separator: "\n")
    }

    /// Comparable dump — MarkdownToken has no Equatable conformance.
    private func dump(_ tokens: [MarkdownToken]) -> [String] {
        tokens.map {
            "\($0.kind)|\($0.range)|\($0.contentRange)|\($0.markerRanges.map { r in "\(r)" }.joined(separator: ","))"
        }
    }

    private func groundTruth(_ text: String) -> [String] {
        let ns = text as NSString
        return dump(MarkdownTokenizer.fullTokens(blocks: BlockParser.computeBlocks(text), ns: ns))
    }

    private func runFuzz(seed: UInt64, useDescriptor: Bool, widen: Bool = false) {
        var rng = Rng(state: seed)
        let state = DocumentParseState()
        var text = makeDoc(&rng, lines: 40)

        // Seed the state with the initial document.
        _ = state.tokens(for: text, edit: nil)

        for step in 0..<250 {
            let ns = NSMutableString(string: text)
            let loc = rng.int(ns.length + 1)
            let removeLen = min(rng.int(6), ns.length - loc)
            let insert = rng.int(4) == 0 ? "" : rng.pick(Self.editSnippets)
            ns.replaceCharacters(in: NSRange(location: loc, length: removeLen), with: insert)
            text = ns as String

            var edit: ParseEditDescriptor?
            if useDescriptor {
                var range = NSRange(location: loc, length: (insert as NSString).length)
                if widen {
                    // A containing region must be just as correct as the minimal one.
                    let grow = rng.int(3)
                    let lo = max(0, range.location - grow)
                    let hi = min(ns.length, NSMaxRange(range) + grow)
                    range = NSRange(location: lo, length: hi - lo)
                }
                edit = ParseEditDescriptor(editedRange: range, delta: (insert as NSString).length - removeLen)
            }

            let incremental = dump(state.tokens(for: text, edit: edit))
            let full = groundTruth(text)
            #expect(incremental == full,
                    "seed \(seed) step \(step): incremental tokens diverged (edit at \(loc), removed \(removeLen), inserted \(insert.debugDescription))")
            if incremental != full { return }   // stop at first divergence, keep output readable
        }
    }

    @Test func editingLongDocumentsPreservesAllOffsets() throws {
        for newline in ["\n", "\r\n"] {
            let gap = newline + newline
            let part = String(repeating: "# Überschrift 📌" + gap + "Ein **Wort**" + gap, count: 100)
            for (prefix, suffix) in [("", part), (part, part), (part, "")] {
                let previous = prefix + "Hier XX im Satz." + gap + suffix
                let range = (previous as NSString).range(of: "XX")
                let old = BlockParser.computeBlocks(previous)
                for insert in ["", "XY", "👩‍💻", "A" + gap + "# Kapitel" + gap + "B"] {
                    let updated = (previous as NSString).replacingCharacters(in: range, with: insert)
                    let diff = BufferDiff(changeStart: range.location, changeEndOld: range.upperBound,
                                          changeEndNew: range.location + insert.utf16.count,
                                          delta: insert.utf16.count - range.length)
                    let actual = try #require(BlockParser.incrementalParse(
                        oldChars: Array(previous.utf16), oldBlocks: old, newChars: Array(updated.utf16),
                        newNS: updated as NSString, diff: diff))
                    #expect(actual.blocks == BlockParser.computeBlocks(updated))
                }
            }
        }
    }

    @Test func tableEditsMatchFullBlocksAndTokenRanges() {
        let header = "Intro 📌\n\n| Name | Info |\n| :--- | ---: |\n"
        let tail = "\n| [[später]] | End |\n\n# Tail\n\nParagraph **bold** and [[target]]."
        let bodies = [
            "| Red | XX |\n| [[June]] | Later |",
            "| [[First]] | XX |", "| XX | [[Last]] |",
            "| XX | Other |", "| [[XX]] | [[another]] |",
            "| \u{0065}\u{301} | XX |", "| \u{00e9} | XX |",
            "| *unfinished | XX |\n| closes* | _end_ |",
            "| \u{0060}unclosed | XX |", "| ==mark== | XX |",
            "A | XX", "| XX | **strong** |", "| ] | XX |",
        ]
        let inserts = ["", "Text", "ab", "↑", "👩‍💻", "a\u{301}", "Änderung 123",
                       "[[label]]", "**bold**", "==hi==", "\\|", "a | b", "\n# Stop\n", "\n| a | b |\n",
                       "\r\n", "⟦test⟧", "![a](b)", "<u>x</u>", "~~", "\u{0060}", "$$"]
        let registry = ExtensionRegistry(extensions: [HighlightExtension(), ParenthesizedMathExtension()],
                                         referenceLinks: true)
        for body in bodies {
            for suffix in [tail, ""] {
                let initial = header + body + suffix
                let range = (initial as NSString).range(of: "XX")
                for insert in inserts {
                    let text = (initial as NSString).replacingCharacters(in: range, with: insert)
                    let blocks = BlockParser.computeBlocks(text, registry: registry)
                    let full = MarkdownTokenizer.fullTokens(blocks: blocks, ns: text as NSString, registry: registry)
                    for descriptor in [true, false] {
                        let state = DocumentParseState()
                        _ = state.tokens(for: initial, edit: nil, registry: registry)
                        let edit = ParseEditDescriptor(
                            editedRange: NSRange(location: range.location, length: insert.utf16.count),
                            delta: insert.utf16.count - range.length)
                        let actual = state.tokens(for: text, edit: descriptor ? edit : nil, registry: registry)
                        #expect(state.currentBlocks == blocks, "Block mismatch after replacing XX by \(insert) in \(body)")
                        #expect(dump(actual) == dump(full), "Token mismatch after replacing XX by \(insert) in \(body)")
                    }
                }
            }
        }
    }

    private struct CellDelimiter: MarkdownExtension {
        let id: String
        let inline: InlineSyntax?
        func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
        func html(childrenHTML: String) -> String { childrenHTML }
    }

    @Test func tableEditsMatchCustomDelimitersAndAdjacentWikiLinks() {
        let custom = ExtensionRegistry(extensions: [
            CellDelimiter(id: "underline", inline: InlineSyntax(open: "<u>", close: "</u>")),
            CellDelimiter(id: "letter", inline: InlineSyntax(open: "qq", close: "zz")),
            CellDelimiter(id: "tag", inline: InlineSyntax(open: "«", close: "»")),
            CellDelimiter(id: "note", inline: InlineSyntax(open: "[^", close: "]", isFootnoteReference: true)),
        ], referenceLinks: true)
        let header = "## Start\n\n| A | B |\n|---|---|\n"
        let suffix = "\n| [[Next]] | ok |\n\n[org]: https://example.org\n\n[^note]: Text"
        let fragments = ["<u>", "</u>", "qq", "zz", "«", "»", "\\", "!", "[", "]", "(", ")", "=", "*", "/", "_",
                         "[^note]", "[[Page|id]]", "[link][org]", "<https://example.org>", "🪁", "e\u{301}", "\u{0060}", ""]
        for (lhs, rhs) in [("[[A]]", "[[B]]"), ("[[A]]", "Z"), ("AB", "[[B]]"), ("[[A]]", "zz"),
                           ("A", "»"), ("<u>[[A]]", "Z"), ("[[A]]", "</u>"), ("\\", "[[A]]")] {
            for before in ["", "c", "\u{0060}", "«Z", "[^X]", "<u>a</u>"] {
                let left = header + "| " + lhs
                let right = rhs + " | [[end]] |" + suffix
                let initial = left + before + right
                for replacement in fragments {
                    let updated = left + replacement + right
                    let state = DocumentParseState()
                    _ = state.tokens(for: initial, edit: nil, registry: custom)
                    let edit = ParseEditDescriptor(
                        editedRange: NSRange(location: left.utf16.count, length: replacement.utf16.count),
                        delta: replacement.utf16.count - before.utf16.count)
                    let actual = state.tokens(for: updated, edit: edit, registry: custom)
                    let blocks = BlockParser.computeBlocks(updated, registry: custom)
                    let expected = MarkdownTokenizer.fullTokens(blocks: blocks, ns: updated as NSString, registry: custom)
                    #expect(state.currentBlocks == blocks)
                    #expect(dump(actual) == dump(expected), "Replacing \(before) with \(replacement) between \(lhs) and \(rhs)")
                }
            }
        }
    }

    @Test func cellEditsRespectLineEndingsInsideATable() {
        for separator in ["\r", "\u{0085}", "\u{2028}", "\u{2029}", "\n", "\r\n"] {
            let prefix = "| A | B |\n|---|---|\n| First | data |"
            let suffix = "| Last | value |\n\n# End\n"
            for (middle, replacement) in [(separator + "| Saved | item |\n", "No row"),
                                          ("| Same | item |\n", separator + "No row" + separator)] {
                let initial = prefix + middle + suffix
                let cut = NSRange(location: prefix.utf16.count + (middle.hasPrefix(separator) ? separator.utf16.count : 0),
                                  length: middle.hasPrefix(separator) ? "| Saved | item".utf16.count : 0)
                let updated = (initial as NSString).replacingCharacters(in: cut, with: replacement)
                let state = DocumentParseState()
                _ = state.tokens(for: initial, edit: nil)
                let edit = ParseEditDescriptor(editedRange: NSRange(location: cut.location, length: replacement.utf16.count),
                                               delta: replacement.utf16.count - cut.length)
                let actual = state.tokens(for: updated, edit: edit)
                #expect(state.currentBlocks == BlockParser.computeBlocks(updated), "Separator \(separator.debugDescription)")
                #expect(dump(actual) == groundTruth(updated), "Tokens for \(separator.debugDescription)")
            }
        }
    }

    @Test func appendingAndRemovingEmptyRowsMatchesTheEntireTable() {
        let header = "## Start\n\n| A | B |\n|:---|---:|"
        let registry = ExtensionRegistry(extensions: [
            HighlightExtension(), ParenthesizedMathExtension(),
            CellDelimiter(id: "angle", inline: InlineSyntax(open: "<u>", close: "</u>"))
        ], referenceLinks: true)
        for last in ["", "\n| [[First]] | [[Last]] |", "\n| **bold** | [[末尾]] |", "\n  | One | Two |",
                     "\n| 未 | \\| |", "\n| <u>ok | End |", "\nName | Last", "\n| a | b |\r"] {
            let start = header + last
            for tail in ["", "\n", "\n\n# End\n\n[[Destination]].", "\n| Also | Here |\n\nText.", "\r\n\nText."] {
                for addition in ["\n|  |  |", "\n|  |", "\n|||", "\n| |  |", "\n  |  |  |", "\r\n|  |  |",
                                 "\n| | \u{2028} |", "\n\n| x |", "\n|[[Link]]| |", "\n| | |a", "| | |\n"] {
                    for descriptor in [true, false] {
                        let state = DocumentParseState()
                        let original = start + tail, changed = start + addition + tail
                        _ = state.tokens(for: original, edit: nil, registry: registry)
                        for (source, size, delta) in [(changed, addition.utf16.count, addition.utf16.count),
                                                     (original, 0, -addition.utf16.count)] {
                            let edit = ParseEditDescriptor(
                                editedRange: NSRange(location: start.utf16.count, length: size), delta: delta)
                            let tokens = state.tokens(for: source, edit: descriptor ? edit : nil, registry: registry)
                            let blocks = BlockParser.computeBlocks(source, registry: registry)
                            let full = MarkdownTokenizer.fullTokens(blocks: blocks, ns: source as NSString, registry: registry)
                            #expect(state.currentBlocks == blocks, "Blocks after \(addition.debugDescription) in \(source.debugDescription)")
                            #expect(dump(tokens) == dump(full), "Tokens after \(addition.debugDescription) in \(source.debugDescription)")
                        }
                    }
                }
            }
        }
    }

    @Test func tableTypingAtEveryBoundaryMatchesFreshParse() {
        let start = "Head\n\n| A | B |\n|---|---|\n| [[One]] | B |\n| Val | [[Two]] |\n\nTail"
        for source in [start, start.replacingOccurrences(of: "\n", with: "\r\n")] {
            let beginning = (source as NSString).range(of: "| A |").location
            let stop = (source as NSString).range(of: "Tail").location
            for index in beginning..<stop {
                for (length, replacement) in [(0, "x"), (1, ""), (1, "*"), (0, "|"), (0, "\n")] {
                    let state = DocumentParseState()
                    _ = state.tokens(for: source, edit: nil)
                    let edited = (source as NSString).replacingCharacters(in: NSRange(location: index, length: length),
                                                                           with: replacement)
                    let edit = ParseEditDescriptor(editedRange: NSRange(location: index, length: replacement.utf16.count),
                                                   delta: replacement.utf16.count - length)
                    let changed = state.tokens(for: edited, edit: edit)
                    #expect(state.currentBlocks == BlockParser.computeBlocks(edited), "Blocks at \(index) after \(replacement)")
                    #expect(dump(changed) == groundTruth(edited), "Tokens at \(index) after \(replacement)")
                }
            }
        }
    }

    @Test func descriptorDrivenMatchesFullParse() {
        runFuzz(seed: 0xA11CE, useDescriptor: true)
        runFuzz(seed: 0xB0B, useDescriptor: true)
    }

    @Test func widenedDescriptorMatchesFullParse() {
        runFuzz(seed: 0xC0FFEE, useDescriptor: true, widen: true)
    }

    @Test func scanDrivenMatchesFullParse() {
        runFuzz(seed: 0xD00D, useDescriptor: false)
    }

    // MARK: - Backtick census

    @Test func windowCensusComposesExactly() {
        // Boundary cases: completing ``` between existing backticks, joining
        // fences by deleting the separator, runs of 4/6/7.
        let cases: [(before: String, edit: NSRange, insert: String)] = [
            ("a``b", NSRange(location: 2, length: 0), "`"),     // `` + ` → ```
            ("```\n```", NSRange(location: 3, length: 1), ""),  // join to ``````
            ("````x````", NSRange(location: 4, length: 1), "`"),
            ("abc", NSRange(location: 1, length: 0), "```"),
            ("`````", NSRange(location: 2, length: 1), ""),
        ]
        for c in cases {
            let beforeNS = c.before as NSString
            let oldWindow = MarkdownDetection.backtickWindowCount(in: beforeNS, around: c.edit)
            let after = beforeNS.replacingCharacters(in: c.edit, with: c.insert) as NSString
            let newRange = NSRange(location: c.edit.location, length: (c.insert as NSString).length)
            let newWindow = MarkdownDetection.backtickWindowCount(in: after, around: newRange)
            let composed = MarkdownDetection.tripleBacktickCount(in: beforeNS) - oldWindow + newWindow
            #expect(composed == MarkdownDetection.tripleBacktickCount(in: after),
                    "census composition failed for \(c.before.debugDescription) + \(c.insert.debugDescription)")
        }
    }

    @Test func windowCensusFuzz() {
        var rng = Rng(state: 0xFACE)
        let alphabet = ["`", "a", "\n", "``", "b`"]
        var text = (0..<60).map { _ in rng.pick(alphabet) }.joined()
        for step in 0..<400 {
            let ns = text as NSString
            let loc = rng.int(ns.length + 1)
            let removeLen = min(rng.int(4), ns.length - loc)
            let insert = rng.int(4) == 0 ? "" : rng.pick(alphabet)
            let editOld = NSRange(location: loc, length: removeLen)

            let oldWindow = MarkdownDetection.backtickWindowCount(in: ns, around: editOld)
            let after = ns.replacingCharacters(in: editOld, with: insert) as NSString
            let editNew = NSRange(location: loc, length: (insert as NSString).length)
            let newWindow = MarkdownDetection.backtickWindowCount(in: after, around: editNew)

            let composed = MarkdownDetection.tripleBacktickCount(in: ns) - oldWindow + newWindow
            #expect(composed == MarkdownDetection.tripleBacktickCount(in: after), "step \(step)")
            if composed != MarkdownDetection.tripleBacktickCount(in: after) { return }
            text = after as String
        }
    }
}
