//
//  TableScopeSkipTests.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 12.07.26.
//
//  styleTables used to substring + parse/hash + write .spellingState for
//  EVERY table in the document per keystroke. Now a table only does that
//  work when it renders (inactive + in scope) or shares a length with a
//  rendering table (duplicate-sourceID stability). Typing prose renders no
//  table → all skip. Table sources here are unique so they never warm the
//  shared layout cache used by TableTextDrawingTests.
//

import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@Suite("styleTables scope skip")
struct TableScopeSkipTests {

    private func makeContext(
        text: String,
        scopeBounds: (lo: Int, hi: Int)?
    ) -> MarkdownStyler.StylingContext {
        _ = NSApplication.shared   // AppKit must be initialised before styling
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: text)
        let font = NSFont.systemFont(ofSize: 15)
        var ctx = MarkdownStyler.StylingContext(
            nsText: text as NSString,
            tokens: tokens,
            codeTokens: [],
            activeTokenIndices: [],
            baseFont: font,
            layoutBridge: nil,
            baseDefaultLineHeight: 18,
            codeBackgroundColor: .windowBackgroundColor,
            latexMarkerFont: font,
            configuration: .default,
            wikiLinkIDProvider: { _ in nil }
        )
        ctx.scopeBounds = scopeBounds
        return ctx
    }

    private func tableRanges(in text: String) -> [NSRange] {
        MarkdownTokenizer.parseTokensViaAST(in: text)
            .filter { $0.kind == .table }
            .map(\.range)
    }

    // Typing prose far from the tables renders none → every table skips.
    @Test func outOfScopeTablesEmitNothing() throws {
        let table = "| kappa | lambda |\n|---|---|\n| 5 | 6 |"
        let text = table + "\n\nmiddle\n\n" + table + "\n\ntrailing paragraph of prose"
        let ranges = tableRanges(in: text)
        #expect(ranges.count == 2)
        let last = try #require(ranges.last)
        let ctx = makeContext(text: text, scopeBounds: (lo: NSMaxRange(last) + 2, hi: (text as NSString).length))

        let attrs = MarkdownStyler.styleTables(ctx)

        for range in ranges {
            #expect(attrs.filter { NSIntersectionRange($0.range, range).length > 0 }.isEmpty)
        }
    }

    // A table inside the restyle scope must still emit its attributes.
    @Test func inScopeTableStillEmitsItsAttributes() throws {
        let text = "| mu | nu |\n|---|---|\n| 7 | 8 |\n\nplain paragraph text here"
        let tableRange = try #require(tableRanges(in: text).first)
        let ctx = makeContext(text: text, scopeBounds: (lo: 0, hi: NSMaxRange(tableRange)))

        let attrs = MarkdownStyler.styleTables(ctx)

        let touching = attrs.filter { NSIntersectionRange($0.range, tableRange).length > 0 }
        #expect(!touching.isEmpty)
        #expect(touching.contains { $0.attributes[.spellingState] as? Int == 0 })
    }

    private func style(_ text: String, editCells: Bool, scopedRanges: [NSRange]? = nil) -> [StyledRange] {
        _ = NSApplication.shared
        var config = MarkdownEditorConfiguration.default
        config.editsTableCells = editCells
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: text, registry: config.extensionRegistry)
        let active = Set(tokens.indices.filter { tokens[$0].kind == .table })
        return MarkdownStyler.styleAttributes(
            text: text, fontName: "Helvetica", fontSize: 15, caretLocation: 8,
            activeTokenIndices: active, precomputedTokens: tokens, scopedRanges: scopedRanges,
            configuration: config
        )
    }

    private func coloredRuns(_ styles: [StyledRange], in target: NSRange) -> [NSRange] {
        styles.compactMap { range, attrs in
            guard let color = attrs[.foregroundColor] as? NSColor, color != .clear,
                  NSIntersectionRange(range, target).length > 0 else { return nil }
            return range
        }
    }

    @Test @MainActor func hiddenTableSourceDoesNotEmitThousandsOfRedundantLinkColors() throws {
        let text = "| Name | Data |\n| --- | --- |\n" +
            (1...500).map { "| [[Name \($0)]] | [text] |" }.joined(separator: "\n")
        let table = try #require(tableRanges(in: text).first)
        let styles = style(text, editCells: true, scopedRanges: [table])
        #expect(styles.contains { $0.attributes[.tableLayout] != nil })
        #expect(coloredRuns(styles, in: table).count == 0)
        #expect(styles.count < 20)
        let index = (text as NSString).range(of: "Name 500").location
        let storage = NSMutableAttributedString(string: text)
        TextStylingService.applyStyledRanges(styles, paragraphs: [table], baseAttributes: [:], to: storage)
        #expect(storage.attribute(.foregroundColor, at: index, effectiveRange: nil) as? NSColor == .clear)
    }

    @Test @MainActor func keepBracketColorsOnBothSidesAndInRevealedTableSource() throws {
        let table = "| Col | Value |\n| --- | --- |\n| [[Name]] | [test] |"
        let text = "[before]\n\n" + table + "\n\n[after]\n\n" + table + "\n\n[unfinished"
        let ns = text as NSString
        let ranges = tableRanges(in: text)
        #expect(ranges.count == 2)
        for scopes in [[NSRange(location: 0, length: ns.length)], nil] {
            let hidden = style(text, editCells: true, scopedRanges: scopes)
            let shown = style(text, editCells: false, scopedRanges: scopes)
            for range in ranges {
                #expect(coloredRuns(hidden, in: range).count == 0)
                #expect(!coloredRuns(shown, in: ns.range(of: "Name", options: [], range: range)).isEmpty)
            }
            for word in ["before", "after", "unfinished"] {
                let target = ns.range(of: word)
                let colors = coloredRuns(shown, in: target)
                #expect(!colors.isEmpty)
                #expect(coloredRuns(hidden, in: target) == colors)
            }
        }
    }
}
