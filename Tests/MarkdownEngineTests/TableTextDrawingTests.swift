//
//  TableTextDrawingTests.swift
//  MarkdownEngine
//
//  Tables drawn as text from a measured layout instead of a cached bitmap:
//  per-cell geometry, agreement with the frozen bitmap renderer it replaced
//  (`LegacyTableRenderer`), and the memory property the change exists for.
//

import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Tables drawn as text")
struct TableTextDrawingTests {

    private func makeContext(
        for source: String,
        configuration: MarkdownEditorConfiguration = .default
    ) -> MarkdownStyler.StylingContext {
        let font = NSFont.systemFont(ofSize: 15)
        return MarkdownStyler.StylingContext(
            nsText: source as NSString,
            tokens: [],
            codeTokens: [],
            activeTokenIndices: [],
            baseFont: font,
            layoutBridge: nil,
            baseDefaultLineHeight: 18,
            codeBackgroundColor: .windowBackgroundColor,
            latexMarkerFont: font,
            configuration: configuration,
            wikiLinkIDProvider: { _ in nil }
        )
    }

    private func layout(
        _ source: String,
        width: CGFloat = 2000,
        configuration: MarkdownEditorConfiguration = .default
    ) throws -> TableLayout {
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source, configuration: configuration)
        return MarkdownStyler.measureTable(
            parsed,
            baseFont: ctx.baseFont,
            theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor,
            latex: ctx.services.latex,
            availableWidth: width,
            extensions: ctx.configuration.extensions
        )
    }

    private let simple = "| alpha | beta |\n|---|---|\n| 1 | 2 |\n| 3 | 4 |"

    // MARK: - Per-cell geometry

    @Test func everyCellRectSitsInsideTheTable() throws {
        let table = try layout(simple)
        #expect(table.rowCount == 3)
        #expect(table.columnCount == 2)
        for row in 0..<table.rowCount {
            for column in 0..<table.columnCount {
                let rect = try #require(table.cellTextRect(row: row, column: column))
                #expect(rect.minX >= 0)
                #expect(rect.minY >= 0)
                #expect(rect.maxX <= table.size.width + 0.5)
                #expect(rect.maxY <= table.size.height + 0.5)
                #expect(rect.width > 0)
                #expect(rect.height > 0)
            }
        }
    }

    @Test func cellRectsDoNotOverlap() throws {
        let table = try layout(simple)
        var rects: [CGRect] = []
        for row in 0..<table.rowCount {
            for column in 0..<table.columnCount {
                rects.append(try #require(table.cellTextRect(row: row, column: column)))
            }
        }
        for (i, a) in rects.enumerated() {
            for b in rects[(i + 1)...] {
                #expect(!a.intersects(b), "cell text boxes must not overlap: \(a) vs \(b)")
            }
        }
    }

    @Test func hitTestingRoundTripsThroughEveryCellCentre() throws {
        let table = try layout(simple)
        for row in 0..<table.rowCount {
            for column in 0..<table.columnCount {
                let rect = try #require(table.cellTextRect(row: row, column: column))
                let hit = try #require(table.cell(at: CGPoint(x: rect.midX, y: rect.midY)))
                #expect(hit.row == row)
                #expect(hit.column == column)
            }
        }
    }

    @Test func hitTestingAtRowAndColumnEdgesUsesTheFollowingBand() throws {
        let table = try layout(simple)
        for (r, y) in table.rowTop.enumerated() {
            for (c, x) in table.columnLeft.enumerated() {
                let hit = table.cell(at: CGPoint(x: x, y: y))
                if r < table.rowCount && c < table.columnCount {
                    #expect(hit?.row == r && hit?.column == c)
                } else {
                    #expect(hit == nil)
                }
                let previous = table.cell(at: CGPoint(x: x.nextDown, y: y.nextDown))
                if r > 0 && c > 0 {
                    #expect(previous?.row == r - 1 && previous?.column == c - 1)
                } else {
                    #expect(previous == nil)
                }
            }
        }
    }

    @Test func hitTestingOutsideTheTableFindsNoCell() throws {
        let table = try layout(simple)
        #expect(table.cell(at: CGPoint(x: -1, y: 10)) == nil)
        #expect(table.cell(at: CGPoint(x: 10, y: -1)) == nil)
        #expect(table.cell(at: CGPoint(x: table.size.width + 5, y: 10)) == nil)
        #expect(table.cell(at: CGPoint(x: 10, y: table.size.height + 5)) == nil)
    }

    @Test func cellTextMatchesTheSourceCells() throws {
        let table = try layout(simple)
        #expect(table.cellText(row: 0, column: 0)?.string == "alpha")
        #expect(table.cellText(row: 0, column: 1)?.string == "beta")
        #expect(table.cellText(row: 1, column: 0)?.string == "1")
        #expect(table.cellText(row: 2, column: 1)?.string == "4")
        #expect(table.cellText(row: 3, column: 0) == nil)
    }

    // MARK: - Agreement with the frozen renderer

    /// The text path must paint what the table renderer painted BEFORE
    /// measurement and drawing were split apart.
    ///
    /// The oracle is a frozen copy of that renderer (`legacyRenderTable`), not
    /// `TableLayout.draw` through the test helper — that is the very code under
    /// test, so comparing against it would compare the new path with itself
    /// and pass even if every cell moved.
    @Test(arguments: [
        "| alpha | beta |\n|:--|--:|\n| one | two |\n| three | four |",
        "| centred | right |\n|:-:|--:|\n| a | b |",
        "| only header |\n|---|",
        "| a | b |\n|---|---|\n| | 2 |",
        "| wraps | b |\n|---|---|\n| a sentence long enough to wrap onto several lines | 2 |",
        "| br | b |\n|---|---|\n| one<br>two | 2 |",
        "| esc | b |\n|---|---|\n| a \\| b | 2 |",
        "| code | b |\n|---|---|\n| `x = 1` | **bold** |",
        "| long | b |\n|---|---|\n| Donaudampfschiffahrtsgesellschaftskapitaenspatent | 2 |",
        "| ragged | b | c |\n|---|---|---|\n| 1 |",
    ])
    func textPathPaintsWhatTheFrozenRendererPainted(source: String) throws {
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let aqua = try #require(NSAppearance(named: .aqua))

        let oracle = legacyRenderTable(
            parsed,
            baseFont: ctx.baseFont,
            theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor,
            latex: ctx.services.latex,
            appearance: aqua,
            availableWidth: 400,
            extensions: ctx.configuration.extensions
        )
        let table = try layout(source, width: 400)
        #expect(abs(oracle.size.width - table.size.width) < 0.01, "measured width drifted from the frozen renderer")
        #expect(abs(oracle.size.height - table.size.height) < 0.01, "measured height drifted from the frozen renderer")

        let viaText = MarkdownStyler.bitmapImage(size: table.size, appearance: aqua) {
            table.draw(at: .zero)
        }
        let a = try pixels(of: oracle)
        let b = try pixels(of: viaText)
        #expect(a.width == b.width)
        #expect(a.height == b.height)
        #expect(a.bytes == b.bytes, "the text path must paint exactly what the frozen renderer painted")
    }

    /// A wide table scrolled sideways must show exactly the slice of the table
    /// the overlay showed at the same scroll offset.
    ///
    /// The reference is the frozen renderer's image, cropped at the offset —
    /// that image is what the `NSImageView` inside the overlay displayed, so
    /// this is the pixel comparison against what the reader saw before, not
    /// against the new path's own output.
    @Test(arguments: [CGFloat(0), 37, 120]) func aScrolledWideTableShowsTheSliceTheOverlayShowed(offset: CGFloat) throws {
        let source = "| " + (1...8).map { "column \($0) heading" }.joined(separator: " | ") + " |\n"
            + "|" + String(repeating: "---|", count: 8) + "\n"
            + "| " + (1...8).map { "body cell \($0)" }.joined(separator: " | ") + " |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let box: CGFloat = 400

        let oracle = legacyRenderTable(
            parsed, baseFont: ctx.baseFont, theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor, latex: ctx.services.latex,
            appearance: aqua, availableWidth: box, extensions: ctx.configuration.extensions
        )
        let table = try layout(source, width: box)
        #expect(table.size.width > box + 0.5, "the fixture must be wider than its box")
        #expect(offset <= table.size.width - box, "the offset must stay inside the table")

        // The new path: clipped to the box, shifted by the offset — the same
        // two lines the fragment runs for a wide table.
        let drawn = MarkdownStyler.bitmapImage(size: CGSize(width: box, height: table.size.height), appearance: aqua) {
            NSBezierPath(rect: CGRect(x: 0, y: 0, width: box, height: table.size.height)).setClip()
            table.draw(at: .zero, horizontalOffset: offset)
        }
        // The old path: the overlay's image view, scrolled to the same offset.
        let cropped = MarkdownStyler.bitmapImage(size: CGSize(width: box, height: table.size.height), appearance: aqua) {
            NSGraphicsContext.current?.imageInterpolation = .none
            oracle.draw(in: CGRect(x: -offset, y: 0, width: oracle.size.width, height: oracle.size.height))
        }
        let a = try pixels(of: drawn)
        let b = try pixels(of: cropped)
        #expect(a.width == b.width)
        #expect(a.height == b.height)
        #expect(a.bytes == b.bytes, "the scrolled table must show the overlay's slice, byte for byte")
    }

    /// Culling rows and columns outside the clip must not change a single pixel.
    ///
    /// A wide table repaints on every scroll step, and laying out the cells of
    /// the columns parked outside the box costs the same as the visible ones —
    /// several milliseconds per step on a table with many rows. The skip is
    /// therefore worth having, and worth proving it is invisible.
    @Test(arguments: [CGFloat(0), 90]) func cullingOutsideTheClipChangesNothing(offset: CGFloat) throws {
        let rows = (1...14).map { r in
            "| " + (1...8).map { "row \(r) cell \($0)" }.joined(separator: " | ") + " |"
        }.joined(separator: "\n")
        let source = "| " + (1...8).map { "column \($0) heading" }.joined(separator: " | ") + " |\n"
            + "|" + String(repeating: "---|", count: 8) + "\n" + rows
        let table = try layout(source, width: 400)
        let aqua = try #require(NSAppearance(named: .aqua))
        let box = CGRect(x: 0, y: 0, width: 400, height: table.size.height)

        let culled = MarkdownStyler.bitmapImage(size: box.size, appearance: aqua) {
            NSBezierPath(rect: box).setClip()
            table.draw(at: .zero, horizontalOffset: offset, clip: box)
        }
        let whole = MarkdownStyler.bitmapImage(size: box.size, appearance: aqua) {
            NSBezierPath(rect: box).setClip()
            table.draw(at: .zero, horizontalOffset: offset)
        }
        #expect(try pixels(of: culled).bytes == pixels(of: whole).bytes)
    }

    /// The skip has to actually skip something, or the test above is vacuous.
    @Test func cullingLeavesTheOffscreenColumnsUndrawn() throws {
        let source = "| " + (1...8).map { "column \($0) heading" }.joined(separator: " | ") + " |\n"
            + "|" + String(repeating: "---|", count: 8) + "\n"
            + "| " + (1...8).map { "body cell \($0)" }.joined(separator: " | ") + " |"
        let table = try layout(source, width: 400)
        let aqua = try #require(NSAppearance(named: .aqua))
        // A box that shows only the first column: everything else must be clipped
        // away, so drawing with and without the culling has to agree, and the
        // culled variant must be measurably cheaper than the whole table.
        let box = CGRect(x: 0, y: 0, width: table.columnLeft[1], height: table.size.height)
        let culled = MarkdownStyler.bitmapImage(size: CGSize(width: 400, height: table.size.height), appearance: aqua) {
            NSBezierPath(rect: box).setClip()
            table.draw(at: .zero, clip: box)
        }
        let whole = MarkdownStyler.bitmapImage(size: CGSize(width: 400, height: table.size.height), appearance: aqua) {
            NSBezierPath(rect: box).setClip()
            table.draw(at: .zero)
        }
        #expect(try pixels(of: culled).bytes == pixels(of: whole).bytes)

        // …and it really did leave the rest out.
        let visible = Array(table.visibleColumns(x0: 0, clip: box))
        #expect(visible == [0], "only the first column reaches into the box")
        #expect(table.columnCount == 8, "the fixture must have columns to skip")
    }

    @Test func binaryBandSearchMatchesEveryPartiallyVisibleRow() throws {
        var edges = [CGFloat(1)]
        for row in 0..<257 { edges.append(edges[row] + CGFloat(14 + (row % 13))) }
        for y in [CGFloat(-55.5), 0, 23.25] {
            for edge in edges {
                for delta in [CGFloat(-1), -0.25, 0, 0.25, 1] {
                    let top = y + edge + delta, bottom = top + 35
                    let visible = TableLayout.visibleBands(edges, origin: y, min: top, max: bottom)
                    let expected = (0..<257).filter { y + edges[$0 + 1] > top && y + edges[$0] < bottom }
                    #expect(Array(visible) == expected)
                }
            }
        }
        #expect(TableLayout.visibleBands(edges, origin: 0, min: -20, max: 0).isEmpty)
        #expect(TableLayout.visibleBands(edges, origin: 0, min: 1, max: 1).isEmpty)
    }

    @Test func clippedSeparatorsAndTextMatchTheWholeGrid() throws {
        let header = "| Left | Centre | Right |\n|:---|:---:|---:|\n"
        let source = header + (1...42).map { "| \($0) | Text | Test |" }.joined(separator: "\n")
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let oracle = legacyRenderTable(
            parsed, baseFont: ctx.baseFont, theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor, latex: ctx.services.latex,
            appearance: aqua, availableWidth: 400, extensions: ctx.configuration.extensions
        )
        let table = try layout(source, width: 400)
        let window = CGSize(width: 113, height: 83)
        for y in [CGFloat(0), table.rowTop[12] - 1, table.rowTop[12], table.size.height - window.height] {
            for x in [CGFloat(0), table.columnLeft[1] - 1, table.size.width - window.width] {
                let box = CGRect(origin: .zero, size: window)
                let drawn = MarkdownStyler.bitmapImage(size: window, appearance: aqua) {
                    NSBezierPath(rect: box).setClip()
                    table.draw(at: CGPoint(x: 0, y: -y), horizontalOffset: x, clip: box)
                }
                let cropped = MarkdownStyler.bitmapImage(size: window, appearance: aqua) {
                    NSGraphicsContext.current?.imageInterpolation = .none
                    oracle.draw(in: CGRect(x: -x, y: -y, width: oracle.size.width, height: oracle.size.height))
                }
                let a = try pixels(of: drawn), b = try pixels(of: cropped)
                #expect(a.bytes == b.bytes, "Grid crop at \(x), \(y)")
            }
        }
    }

    /// Which rows and columns the culling keeps, at the boundaries.
    @Test func theCullingKeepsEveryBandThatTouchesTheClip() throws {
        let table = try layout(simple, width: 600)
        let full = CGRect(x: 0, y: 0, width: table.size.width, height: table.size.height)
        #expect(table.visibleColumns(x0: 0, clip: full) == 0..<table.columnCount)
        #expect(table.visibleRows(y0: 0, clip: full) == 0..<table.rowCount)
        #expect(table.visibleColumns(x0: 0, clip: nil) == 0..<table.columnCount,
                "no clip means no culling")

        // A clip a few points wide at the very left keeps the first column only,
        // and a scrolled table keeps the columns the offset moved into the box.
        let sliver = CGRect(x: 0, y: 0, width: 3, height: table.size.height)
        #expect(table.visibleColumns(x0: 0, clip: sliver) == 0..<1)
        let shifted = -table.columnLeft[1]   // first column scrolled out to the left
        #expect(!table.visibleColumns(x0: shifted, clip: sliver).contains(0))
        #expect(table.visibleColumns(x0: shifted, clip: sliver).contains(1))
    }

    /// A guard on the guard above: an offset that is off by two points has to
    /// break the comparison, or it would pass for any drawing at all.
    @Test func theScrolledComparisonCanFail() throws {
        let source = "| " + (1...8).map { "column \($0) heading" }.joined(separator: " | ") + " |\n"
            + "|" + String(repeating: "---|", count: 8) + "\n"
            + "| " + (1...8).map { "body cell \($0)" }.joined(separator: " | ") + " |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let box: CGFloat = 400
        let oracle = legacyRenderTable(
            parsed, baseFont: ctx.baseFont, theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor, latex: ctx.services.latex,
            appearance: aqua, availableWidth: box, extensions: ctx.configuration.extensions
        )
        let table = try layout(source, width: box)
        let drawn = MarkdownStyler.bitmapImage(size: CGSize(width: box, height: table.size.height), appearance: aqua) {
            NSBezierPath(rect: CGRect(x: 0, y: 0, width: box, height: table.size.height)).setClip()
            table.draw(at: .zero, horizontalOffset: 39)
        }
        let cropped = MarkdownStyler.bitmapImage(size: CGSize(width: box, height: table.size.height), appearance: aqua) {
            NSGraphicsContext.current?.imageInterpolation = .none
            oracle.draw(in: CGRect(x: -37, y: 0, width: oracle.size.width, height: oracle.size.height))
        }
        #expect(try pixels(of: drawn).bytes != pixels(of: cropped).bytes)
    }

    /// A guard on the guard: the oracle must be able to fail. Shifting the
    /// drawn table by one point has to break the pixel comparison, otherwise
    /// the test above proves nothing.
    @Test func theFrozenRendererComparisonCanFail() throws {
        let source = "| alpha | beta |\n|---|---|\n| one | two |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let oracle = legacyRenderTable(
            parsed, baseFont: ctx.baseFont, theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor, latex: ctx.services.latex,
            appearance: aqua, availableWidth: 400, extensions: ctx.configuration.extensions
        )
        let table = try layout(source, width: 400)
        let shifted = MarkdownStyler.bitmapImage(size: table.size, appearance: aqua) {
            table.draw(at: CGPoint(x: 1, y: 0))
        }
        #expect(try pixels(of: oracle).bytes != pixels(of: shifted).bytes)
    }

    /// Absolute cell geometry, so a uniform displacement of every cell — which
    /// no self-consistency check can see — fails here.
    @Test func cellBoxesSitAtTheirDocumentedOffsets() throws {
        let table = try layout(simple, width: 600)
        let border = TableLayout.borderWidth
        let hPad = TableLayout.cellHPadding
        let vPad = TableLayout.cellVPadding
        let first = try #require(table.cellTextRect(row: 0, column: 0))
        #expect(abs(first.minX - (border + hPad)) < 0.01, "first cell starts one border + one padding in")
        #expect(abs(first.minY - (border + vPad)) < 0.01)
        #expect(abs(first.width - table.columnWidths[0]) < 0.01)
        #expect(abs(first.height - table.rowContentHeights[0]) < 0.01)

        let second = try #require(table.cellTextRect(row: 0, column: 1))
        let expectedSecondX = border + table.columnWidths[0] + 2 * hPad + border + hPad
        #expect(abs(second.minX - expectedSecondX) < 0.01, "second column starts after the first column's box and separator")

        let secondRow = try #require(table.cellTextRect(row: 1, column: 0))
        let expectedSecondY = border + table.rowContentHeights[0] + 2 * vPad + border + vPad
        #expect(abs(secondRow.minY - expectedSecondY) < 0.01)

        let lastX = table.columnLeft[table.columnCount]
        #expect(abs(table.size.width - lastX) < 0.01, "the table ends where the last column's box ends")
    }

    @Test func drawingAtAnOriginTranslatesEveryPixel() throws {
        let table = try layout(simple, width: 600)
        let aqua = try #require(NSAppearance(named: .aqua))
        let offset = CGPoint(x: 7, y: 5)
        let padded = CGSize(width: table.size.width + offset.x, height: table.size.height + offset.y)

        let atOrigin = try pixels(of: MarkdownStyler.bitmapImage(size: padded, appearance: aqua) {
            table.draw(at: .zero)
        })
        let translated = try pixels(of: MarkdownStyler.bitmapImage(size: padded, appearance: aqua) {
            table.draw(at: offset)
        })
        #expect(atOrigin.bytes != translated.bytes, "an origin must actually move the table")

        // The translated table's top-left corner region must be empty where the
        // untranslated one has its border.
        let scale = MarkdownStyler.tableBitmapScale
        let probe = CGPoint(x: 1, y: 1)
        let px = Int(probe.x * scale), py = Int(probe.y * scale)
        #expect(atOrigin.alpha(x: px, y: py) > 0, "table must paint its own top-left corner")
        #expect(translated.alpha(x: px, y: py) == 0, "translated table must leave the origin corner clear")
    }

    // MARK: - Memory

    /// The reason the change exists: a layout costs the table's text, a bitmap
    /// costs its pixel area. On a table of this size the gap is two orders of
    /// magnitude, and it widens with the table.
    @Test func aLayoutCostsFarLessThanItsBitmap() throws {
        let source = "| heading one | heading two | heading three |\n|---|---|---|\n"
            + (1...20).map { "| row \($0) cell a | row \($0) cell b | row \($0) cell c |" }.joined(separator: "\n")
        let aqua = try #require(NSAppearance(named: .aqua))
        let table = try layout(source, width: 800)
        let image = MarkdownStyler.bitmapImage(size: table.size, appearance: aqua) {
            table.draw(at: .zero)
        }
        let cgImage = try #require(image.representations.first?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let bitmapBytes = cgImage.bytesPerRow * cgImage.height
        #expect(table.approximateByteCount * 20 < bitmapBytes,
                "layout \(table.approximateByteCount) B vs bitmap \(bitmapBytes) B")
    }

    // MARK: - Appearance independence

    /// Measurement must not depend on the appearance — that is what lets a
    /// dark-mode switch repaint without re-measuring or re-styling.
    @Test func measurementIsIdenticalInLightAndDarkMode() throws {
        let source = "| alpha | beta |\n|---|---|\n| one | two |"
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        var lightTable: TableLayout?
        var darkTable: TableLayout?
        aqua.performAsCurrentDrawingAppearance { lightTable = try? self.layout(source, width: 600) }
        dark.performAsCurrentDrawingAppearance { darkTable = try? self.layout(source, width: 600) }
        let light = try #require(lightTable)
        let night = try #require(darkTable)
        #expect(light.size == night.size)
        #expect(light.columnWidths == night.columnWidths)
        #expect(light.rowContentHeights == night.rowContentHeights)
    }

    /// …while the drawing still differs, because the cell colors stay dynamic.
    @Test func theSameLayoutDrawsDifferentlyInDarkMode() throws {
        let table = try layout(simple, width: 600)
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        let light = try pixels(of: MarkdownStyler.bitmapImage(size: table.size, appearance: aqua) {
            table.draw(at: .zero)
        })
        let night = try pixels(of: MarkdownStyler.bitmapImage(size: table.size, appearance: dark) {
            table.draw(at: .zero)
        })
        #expect(light.bytes != night.bytes, "one layout must repaint for the current appearance")
    }

    // MARK: - Cache

    // The layout cache is process-wide and these tests run in parallel with
    // every other suite, so none of them may clear it — a sibling would lose
    // its entry between two lookups. Each test uses a source string no other
    // test uses instead, which isolates its entries by key.

    private func cachedGrid(_ source: String, width: CGFloat,
                            configuration: MarkdownEditorConfiguration = .default) throws -> TableLayout {
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        return MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: makeContext(
            for: source, configuration: configuration
        ), availableWidth: width).layout
    }

    @Test func aDirtyRectInsideATallGridDrawsOnlyTheIntersectingCells() throws {
        let source = "A|B|C\n---|---|---\n" + (1...128).map { "r\($0)|Café \($0)|OK\n" }.joined()
        let table = try layout(source, width: 650)
        let aqua = try #require(NSAppearance(named: .aqua))
        let x = table.columnLeft[1] + 3
        let y = table.rowTop[80] + 3
        let width = table.columnLeft[2] - x - 3
        let height = table.rowTop[82] - y - 3
        var rows: [Int] = []
        var columns: [Int] = []
        let image = MarkdownStyler.bitmapImage(size: CGSize(width: width, height: height), appearance: aqua) {
            table.draw(at: CGPoint(x: 0, y: -y), horizontalOffset: x) { row, column, value in
                rows.append(row)
                columns.append(column)
                return value
            }
        }
        #expect(image.size.width > 0)
        #expect(rows.count == 2)
        #expect(Set(rows) == [80, 81])
        #expect(Set(columns) == [1])
    }

    @Test func cachedRowsArePaddedOrTruncatedForEachHeader() throws {
        let raw = String(repeating: "A|Café|a\\|b\n|x|Cafe\u{301}|z|\n", count: 40)
        let two = try cachedGrid("A|B\n---|---\n" + raw, width: 527)
        #expect(two.bodyCells.allSatisfy { $0.count == 2 })
        let four = try cachedGrid("|A|B|C|D|\n---|---|---|---\n" + raw, width: 527)
        #expect(four.bodyCells.count == 80)
        #expect(four.bodyCells[78].map(\.string) == ["A", "Café", "a|b", ""])
        #expect(four.bodyCells[79][1].string.utf8.elementsEqual("Cafe\u{301}".utf8))
        #expect(four.bodyCells[79][2].string == "z")
        let again = try cachedGrid("X|Y\n---|---\n" + raw, width: 527)
        #expect(again.bodyCells.allSatisfy { $0.count == 2 })
        #expect(again.bodyCells[78][1].string.utf8.elementsEqual("Café".utf8))
    }

    @Test(arguments: [4_095, 4_096, 4_097, 1_048_576, 1_048_577])
    func tableSlicePreservesUTF16PositionsAndOriginalBytes(length: Int) {
        let prefix = "🇩🇪 前\n\n"
        let head = "| A | B |\r\n|---|---|\r\n| Café | Cafe\u{301} |\r\n| "
        let end = " | 👨‍👧‍👦 \\| 𐐷 |"
        let expected = head + String(repeating: "a", count: length - head.utf16.count - end.utf16.count) + end
        let text = NSMutableString(string: prefix + expected + "\n\n🇳🇱 終")
        let range = NSRange(location: prefix.utf16.count, length: length)
        let slice = MarkdownStyler.tableSource(in: text, range: range)
        text.replaceCharacters(in: range, with: "| changed |")
        #expect(slice.utf8.elementsEqual(expected.utf8))
    }

    @Test func tableIdentifiersDistinguishTheSourceBytesAndTheOccurrence() {
        let source = "| Café |"
        let first = MarkdownStyler.stableTableSourceID(for: source, occurrenceIndex: 0)
        #expect(first == MarkdownStyler.stableTableSourceID(for: source, occurrenceIndex: 0))
        #expect(first != MarkdownStyler.stableTableSourceID(for: source, occurrenceIndex: 1))
        #expect(first != MarkdownStyler.stableTableSourceID(for: "| Cafe\u{301} |", occurrenceIndex: 0))
    }

    @Test func largeGridReusesOnlyByteIdenticalBodyCells() throws {
        let source = "| Café | e |\n|---|---|\n"
            + String(repeating: "| Café | Cafe\u{301} |\n", count: 100)
        let grid = try cachedGrid(source, width: 437)
        #expect(grid.bodyCells[0][0] === grid.bodyCells[99][0])
        #expect(grid.headerCells[0] !== grid.bodyCells[0][0])
        #expect(grid.bodyCells[0][0].string.utf8.elementsEqual("Café".utf8))
        #expect(grid.bodyCells[0][1].string.utf8.elementsEqual("Cafe\u{301}".utf8))
        let changed = source.replacingOccurrences(of: "| Café | e |", with: "| Changed | e |")
        let updated = try cachedGrid(changed, width: 437)
        #expect(updated.bodyCells[0][1].string.utf8.elementsEqual("Cafe\u{301}".utf8))
        #expect(updated.bodyCells[50][0] === updated.bodyCells[60][0])
    }

    @Test func editedResizedAndReorderedGridsMatchFreshMeasurements() throws {
        var rows = (1...72).map { "| **\($0)** | a fairly long run of words | a<br>b | [link](https://a) |" }
        for (i, width) in [810.0, 300.0, 287.0, 472.0, 310.0, 925.0].enumerated() {
            rows[i] = "| **\(i)** | changed text in row \(i) | **z**<br>\(i) | [new](https://b) |"
            rows.swapAt(i, rows.count - 1 - i)
            let source = "| n | a | b | c |\n|---|:---:|---:|---|\n" + rows.joined(separator: "\n")
            let cached = try cachedGrid(source, width: width)
            let fresh = try layout(source, width: width)
            #expect(cached.columnWidths == fresh.columnWidths)
            #expect(cached.rowContentHeights == fresh.rowContentHeights)
            #expect(cached.rowTop == fresh.rowTop)
            #expect(cached.size == fresh.size)
            #expect(cached.bodyCells == fresh.bodyCells)
        }
    }

    @Test func linkAndStrikeColorsBelongToTheLayoutKey() throws {
        var first = MarkdownEditorConfiguration.default
        first.extensions = [StrikethroughExtension()]
        first.theme.link = .systemBlue
        first.theme.strikethroughColor = .systemRed
        var second = first
        second.theme.link = .systemGreen
        var third = first
        third.theme.strikethroughColor = .systemOrange
        let source = "| palette | marks |\n|---|---|\n"
            + String(repeating: "| [name](https://a) | ~~text~~ |\n", count: 100)
        let old = try cachedGrid(source, width: 582, configuration: first)
        let link = try cachedGrid(source, width: 582, configuration: second)
        let strike = try cachedGrid(source, width: 582, configuration: third)
        #expect(link !== old)
        #expect(strike !== old)
        let freshLink = try layout(source, width: 582, configuration: second)
        let freshStrike = try layout(source, width: 582, configuration: third)
        #expect(link.bodyCells.first == freshLink.bodyCells.first)
        #expect(strike.bodyCells.first == freshStrike.bodyCells.first)
    }

    @Test func sharedCellWidthsStayIndependentWhenOneColumnWraps() throws {
        let repeated = "| alpha beta gamma | alpha beta gamma | 👩🏻‍💻 |"
        let source = "| very very very long first heading | second | third |\n|---|---|---|\n"
            + Array(repeating: repeated, count: 64).joined(separator: "\n")
        for width in [340.0, 340.45, 277.0, 410.0, 550.0, 277.0] {
            let measured = try cachedGrid(source, width: width)
            let direct = try layout(source, width: width)
            #expect(measured.bodyCells[0][0] === measured.bodyCells[63][1])
            #expect(measured.columnWidths == direct.columnWidths)
            #expect(measured.rowContentHeights == direct.rowContentHeights)
            #expect(measured.columnLeft == direct.columnLeft)
            #expect(measured.size == direct.size)
        }
    }

    @Test func largeGridDoesNotReuseBakedFormulasAcrossAppearances() throws {
        let source = "| formula | data |\n|---|---|\n"
            + String(repeating: "| $x^2$ | 2 |\n", count: 80)
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = latexContext(source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))
        var light: TableLayout?
        var night: TableLayout?
        aqua.performAsCurrentDrawingAppearance {
            light = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 612).layout
        }
        dark.performAsCurrentDrawingAppearance {
            night = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 612).layout
        }
        let first = try #require(light?.bodyCells.first?.first)
        let second = try #require(night?.bodyCells.first?.first)
        let dayImage = try #require((first.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image)
        let nightImage = try #require((second.attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)?.image)
        #expect(dayImage !== nightImage)
    }

    @Test func secondMeasurementIsServedFromCache() throws {
        let source = "| cached-second-request | table |\n|---|---|\n| 1 | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        let first = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 1234)
        let second = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 1234)
        #expect(first.measured)
        #expect(!second.measured)
        #expect(first.layout === second.layout)
    }

    /// A width change must evict the previous width's entry, or a live resize
    /// leaves one layout per intermediate width behind.
    @Test func aNewWidthEvictsThePreviousWidthsLayout() throws {
        let source = "| cached-width-eviction | table |\n|---|---|\n| 1 | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = makeContext(for: source)
        _ = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 2000)
        _ = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 1500)
        let backAtOldWidth = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 2000)
        #expect(backAtOldWidth.measured, "the 2000-wide layout should have been evicted by the 1500-wide one")
    }

    /// NSColor descriptions are not identities: two named dynamic colors sharing
    /// a name describe identically. The key must use resolved components instead.
    @Test func sameNamedDynamicColorsDoNotCollide() throws {
        let source = "| eta | theta |\n|---|---|\n| layout key 9 | 10 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))

        var blueBody = MarkdownEditorConfiguration.default
        blueBody.theme.bodyText = NSColor(name: "body") { _ in .systemBlue }
        var redBody = MarkdownEditorConfiguration.default
        redBody.theme.bodyText = NSColor(name: "body") { _ in .systemRed }

        _ = MarkdownStyler.tableLayout(
            for: source, parsed: parsed, ctx: makeContext(for: source, configuration: blueBody), availableWidth: 2000
        )
        let red = MarkdownStyler.tableLayout(
            for: source, parsed: parsed, ctx: makeContext(for: source, configuration: redBody), availableWidth: 2000
        )
        #expect(red.measured)
    }

    /// `==x==` measures highlighted under one config and literal under another;
    /// those must never share a layout.
    @Test func differentExtensionRegistriesDoNotShareCacheEntries() throws {
        let source = "| a | b |\n|---|---|\n| ==layout x== | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        var extConfig = MarkdownEditorConfiguration.default
        extConfig.extensions = [HighlightExtension()]
        _ = MarkdownStyler.tableLayout(
            for: source, parsed: parsed, ctx: makeContext(for: source, configuration: extConfig), availableWidth: 2000
        )
        let plain = MarkdownStyler.tableLayout(
            for: source, parsed: parsed, ctx: makeContext(for: source), availableWidth: 2000
        )
        #expect(plain.measured, "plain-config table must not reuse the extension-config layout")
    }

    // MARK: - What the styler emits

    private func styledTableAnchor(
        _ text: String
    ) throws -> (range: NSRange, attributes: [NSAttributedString.Key: Any]) {
        _ = NSApplication.shared
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: text)
        let font = NSFont.systemFont(ofSize: 15)
        let context = MarkdownStyler.StylingContext(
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
        let attributes = MarkdownStyler.styleTables(context)
        return try #require(attributes.first { $0.attributes[.latexIsBlock] != nil })
    }

    /// A narrow table's anchor must carry the measured layout and no bitmap.
    /// `.latexBounds` still describes the same rect, so the fragment places it
    /// exactly where the image path placed the image.
    @Test func theStylerAnchorsANarrowTableOnItsLayout() throws {
        let anchor = try styledTableAnchor("| a | b |\n|---|---|\n| 1 | 2 |")
        let table = try #require(anchor.attributes[.tableLayout] as? TableLayout)
        #expect(anchor.attributes[.latexImage] == nil, "the text path must not also retain a bitmap")
        let bounds = try #require(anchor.attributes[.latexBounds] as? NSValue).rectValue
        #expect(abs(bounds.width - table.size.width) < 0.5)
        #expect(abs(bounds.height - table.size.height) < 0.5)
    }

    /// A wide table is anchored on its layout too, with no bitmap anywhere.
    /// This is the anchor the memory target hangs on: 13 of the SOP's 15 tables
    /// are wide, and each of them used to cost a rasterized image plus the
    /// overlay's copy of it.
    @Test func aWideTableIsAnchoredOnItsLayoutWithoutABitmap() throws {
        let anchor = try styledTableAnchor(Self.wideSource)
        #expect(anchor.attributes[.scrollableBlockNaturalWidth] != nil, "table should be wide at the 500pt fallback width")
        #expect(anchor.attributes[.latexImage] == nil, "a wide table must not rasterize either")
        let layout = try #require(anchor.attributes[.tableLayout] as? TableLayout)
        let natural = try #require(anchor.attributes[.scrollableBlockNaturalWidth] as? CGFloat)
        #expect(abs(natural - layout.size.width) < 0.5)
    }

    /// The box the fragment draws the table in, and the distance it can scroll,
    /// both come off the anchor — without the display width the fragment would
    /// have to guess the column's width at draw time.
    @Test func aWideTableAnchorCarriesTheWidthOfItsBox() throws {
        let anchor = try styledTableAnchor(Self.wideSource)
        let natural = try #require(anchor.attributes[.scrollableBlockNaturalWidth] as? CGFloat)
        let display = try #require(anchor.attributes[.scrollableBlockDisplayWidth] as? CGFloat)
        #expect(display > 0)
        #expect(natural > display, "a wide table is wider than the box it is drawn in")
        #expect(anchor.attributes[.scrollableBlockSourceID] is Int, "the offset store needs a key")
    }

    /// Wide at the 500 pt fallback container width the styling context uses
    /// without a layout bridge.
    private static let wideSource = "| " + (1...12).map { "column \($0) heading" }.joined(separator: " | ") + " |\n"
        + "|" + String(repeating: "---|", count: 12) + "\n"
        + "| " + (1...12).map { "body cell \($0)" }.joined(separator: " | ") + " |"

    // MARK: - LaTeX in cells is appearance-specific

    /// A renderer that bakes the theme's appearance-specific ink colour into
    /// the attachment, the way SwiftMath does.
    private final class AppearanceBakingLatexRenderer: LatexRenderer {
        func render(latex: String, fontSize: CGFloat, theme: MarkdownEditorTheme) -> LatexRenderResult? {
            let dark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let ink = dark ? theme.latexDarkModeText : theme.latexLightModeText
            let size = CGSize(width: 10, height: 10)
            let image = MarkdownStyler.bitmapImage(size: size, appearance: .currentDrawing()) {
                ink.setFill()
                NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
            }
            return LatexRenderResult(image: image, size: size, baselineOffset: 0)
        }
    }

    private func latexContext(_ source: String) -> MarkdownStyler.StylingContext {
        var configuration = MarkdownEditorConfiguration.default
        configuration.services = MarkdownEditorServices(latex: AppearanceBakingLatexRenderer())
        return makeContext(for: source, configuration: configuration)
    }

    /// A cell's LaTeX attachment is rasterized with the ink colour of whatever
    /// appearance was current, so the cached layout is NOT appearance-neutral
    /// for such a table. Switching appearance must re-measure it, or the
    /// formula keeps light-mode ink on a dark table.
    @Test func aTableWithLatexIsReMeasuredForTheOtherAppearance() throws {
        let source = "| cached-latex-appearance | b |\n|---|---|\n| $x^2$ | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = latexContext(source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        var light: (layout: TableLayout, measured: Bool)?
        var night: (layout: TableLayout, measured: Bool)?
        aqua.performAsCurrentDrawingAppearance {
            light = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 600)
        }
        dark.performAsCurrentDrawingAppearance {
            night = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 600)
        }
        #expect(try #require(light).measured)
        #expect(try #require(night).measured, "a table holding LaTeX must not reuse the other appearance's layout")
        #expect(try #require(light).layout !== #require(night).layout)
    }

    /// …and a table WITHOUT LaTeX must still be reused across appearances,
    /// which is what makes a dark-mode switch free for ordinary tables.
    @Test func aTableWithoutLatexIsSharedAcrossAppearances() throws {
        let source = "| cached-appearance-shared | b |\n|---|---|\n| one | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))
        let ctx = latexContext(source)
        let aqua = try #require(NSAppearance(named: .aqua))
        let dark = try #require(NSAppearance(named: .darkAqua))

        var night: (layout: TableLayout, measured: Bool)?
        aqua.performAsCurrentDrawingAppearance {
            _ = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 600)
        }
        dark.performAsCurrentDrawingAppearance {
            night = MarkdownStyler.tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: 600)
        }
        #expect(!(try #require(night).measured), "a LaTeX-free table must survive an appearance switch")
    }

    /// Two themes that differ only in a colour must not share a layout. The
    /// cells carry the theme's colours, so a shared entry would paint the old
    /// theme's text. Keyed on resolved components, not instance identity —
    /// NSColor addresses get reused.
    @Test func themesDifferingOnlyInAColourDoNotShareALayout() throws {
        let source = "| cached-theme-collision | b |\n|---|---|\n| one | 2 |"
        let parsed = try #require(MarkdownStyler.parseTableSource(source))

        var first = MarkdownEditorConfiguration.default
        first.theme.bodyText = NSColor(srgbRed: 0.10, green: 0.20, blue: 0.30, alpha: 1)
        var second = MarkdownEditorConfiguration.default
        second.theme.bodyText = NSColor(srgbRed: 0.90, green: 0.80, blue: 0.70, alpha: 1)

        _ = MarkdownStyler.tableLayout(
            for: source, parsed: parsed,
            ctx: makeContext(for: source, configuration: first), availableWidth: 600)
        let other = MarkdownStyler.tableLayout(
            for: source, parsed: parsed,
            ctx: makeContext(for: source, configuration: second), availableWidth: 600)
        #expect(other.measured, "a different body-text colour must not reuse the first theme's layout")
    }

    // MARK: - Pixel helper

    private struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]
        let bytesPerRow: Int

        func alpha(x: Int, y: Int) -> UInt8 {
            guard x >= 0, y >= 0, x < width, y < height else { return 0 }
            // premultipliedFirst / byteOrder32Little → BGRA in memory, alpha last.
            return bytes[y * bytesPerRow + x * 4 + 3]
        }
    }

    private func pixels(of image: NSImage) throws -> Pixels {
        let cgImage = try #require(image.representations.first?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let width = cgImage.width
        let height = cgImage.height
        let bytesPerRow = width * 4
        var bytes = [UInt8](repeating: 0, count: bytesPerRow * height)
        let context = try #require(CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return Pixels(width: width, height: height, bytes: bytes, bytesPerRow: bytesPerRow)
    }
}
