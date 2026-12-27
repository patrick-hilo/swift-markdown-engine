//
//  MarkdownStyler+Tables.swift
//  MarkdownEngine
//
//  GFM tables. The block is measured into a `TableLayout` and emitted via
//  the same collapsedSource path block-LaTeX uses, so the source stays
//  in sync with the document while the layout fragment draws the grid as
//  text; the caret inside the table reveals the source.
//

import AppKit
import Foundation

extension MarkdownStyler {

    enum TableAlignment {
        case left
        case center
        case right
    }

    struct ParsedTable {
        let header: [String]
        let alignments: [TableAlignment]
        let rows: [[String]]
    }

    /// Pixel-level fingerprint of a theme color: its sRGB components resolved
    /// under `appearance`. NSColor descriptions are not sound identities —
    /// named dynamic colors describe by name only (two providers collide),
    /// unnamed ones by per-instance UUID (never hit) — so key on what actually
    /// reaches the pixels.
    private static func colorKey(_ color: NSColor, under appearance: NSAppearance) -> String {
        var srgb: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            srgb = color.usingColorSpace(.sRGB)
        }
        guard let c = srgb else { return "\(color)" }
        return String(format: "%.4f,%.4f,%.4f,%.4f",
                      c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }

    /// Resolve dynamic colors once per palette and appearance. Keep the
    /// palette alive while its addresses form the fast lookup key.
    private static let themeKeyLock = NSLock()
    private static var themeKeyCache: [String: (prefix: String, colors: [NSColor])] = [:]

    private static func themeKeyPrefix(ctx: StylingContext, appearance: NSAppearance) -> String {
        let theme = ctx.configuration.theme
        let colors = [theme.bodyText, theme.mutedText, theme.link, theme.strikethroughColor,
                      theme.highlightColor, ctx.codeBackgroundColor,
                      theme.latexLightModeText, theme.latexDarkModeText]
        let common = "\(ctx.baseFont.fontName)|\(ctx.baseFont.pointSize)|\(appearance.name.rawValue)|"
            + "\(ObjectIdentifier(type(of: ctx.services.latex)))|"
        let identity = common + colors.map { "\(ObjectIdentifier($0))" }.joined(separator: "|")
        themeKeyLock.lock()
        if let cached = themeKeyCache[identity] {
            themeKeyLock.unlock()
            return cached.prefix
        }
        themeKeyLock.unlock()

        let prefix = common + colors.map { colorKey($0, under: appearance) }.joined(separator: "|")
        themeKeyLock.lock()
        if themeKeyCache.count >= 32 { themeKeyCache.removeAll() }
        themeKeyCache[identity] = (prefix, colors)
        themeKeyLock.unlock()
        return prefix
    }

    /// Parse + content-hash for a table source, memoized: both are pure in
    /// the source text but were recomputed for every table on every keystroke
    /// (the non-render share of styleTables). FIFO-capped like the block token
    /// memo — the cap MUST exceed a document's table count, else cyclic access
    /// over the full table set is Bélády-pessimal under FIFO (~100% miss) and
    /// every table re-parses+re-hashes every keystroke.
    private static let tableMetaCap = 8192
    private static let tableMetaLock = NSLock()
    private static var tableMetaCache: [SourceCacheKey: (parsed: ParsedTable?, hash: Int)] = [:]
    // 8,192 previous edits of one tall table would keep millions of old
    // cell strings alive. Bound both the number and the estimated footprint.
    private static let tableMetaBudget = 8 * 1024 * 1024
    private static var tableMetaBytes = 0
    private static var tableMetaOrder: [(key: SourceCacheKey, cost: Int)] = []

    static func tableMeta(for source: String) -> (parsed: ParsedTable?, hash: Int) {
        let key = SourceCacheKey(source)
        tableMetaLock.lock()
        if let cached = tableMetaCache[key] {
            tableMetaLock.unlock()
            return cached
        }
        tableMetaLock.unlock()

        let computed = (parseTableSource(source), stableTableContentHash(for: source))

        let rows = computed.0?.rows.count ?? 0
        let columns = computed.0?.header.count ?? 0
        let rowCost = 48 + columns * MemoryLayout<String>.stride
        let cost = 192 + source.utf8.count * 3 + (rows + 1) * rowCost
        guard cost <= tableMetaBudget else { return computed }
        tableMetaLock.lock()
        if tableMetaCache[key] == nil {
            tableMetaCache[key] = computed
            tableMetaOrder.append((key, cost))
            tableMetaBytes += cost
            var evicted = 0
            while tableMetaBytes > tableMetaBudget || tableMetaOrder.count - evicted > tableMetaCap {
                let old = tableMetaOrder[evicted]
                tableMetaCache[old.key] = nil
                tableMetaBytes -= old.cost
                evicted += 1
            }
            if evicted > 0 { tableMetaOrder.removeFirst(evicted) }
        }
        tableMetaLock.unlock()
        return computed
    }

    // MARK: - Measured table layouts

    /// Store the width with the result, so a resize replaces its entry
    /// instead of accumulating an extra dictionary of old source strings.
    final class CachedTableLayout {
        let width: CGFloat
        let layout: TableLayout

        let bytes: Int

        init(width: CGFloat, layout: TableLayout, bytes: Int? = nil) {
            self.width = width
            self.layout = layout
            self.bytes = bytes ?? layout.approximateByteCount
        }
    }

    // NSCache may discard a newly inserted layout before its first edit.
    // Evict older grids first, including their keys. Let macOS reclaim the
    // entire cache under pressure. Reads do not move large keys around.
    final class TableLayouts {
        private let limit: Int
        private let lock = NSLock()
        private var values: [NSData: CachedTableLayout] = [:]
        private var order: [NSData] = []
        private var cost = 0
        private let pressure = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .main)

        init(limit: Int = 16 * 1024 * 1024) {
            self.limit = limit
            pressure.setEventHandler { [weak self] in self?.clear() }
            pressure.activate()
        }

        deinit { pressure.cancel() }

        func object(forKey key: NSData) -> CachedTableLayout? {
            lock.lock()
            defer { lock.unlock() }
            return values[key]
        }

        func store(_ layout: CachedTableLayout, for key: NSData) {
            let bytes = layout.bytes + key.length
            guard bytes <= limit else { return }
            lock.lock()
            defer { lock.unlock() }
            if let prior = values[key] {
                if prior.width == layout.width { return }
                order.removeAll { $0 == key }
                cost -= prior.bytes + key.length
            }
            var drop = 0
            while drop < order.count, cost + bytes > limit || order.count - drop >= 2048 {
                let first = order[drop]
                if let old = values.removeValue(forKey: first) { cost -= old.bytes + first.length }
                drop += 1
            }
            if drop > 0 { order.removeFirst(drop) }
            values[key] = layout
            order.append(key)
            cost += bytes
        }

        private func clear() {
            lock.lock()
            values.removeAll()
            order.removeAll()
            cost = 0
            lock.unlock()
        }
    }

    private static let tableLayoutCache = TableLayouts()

    /// True when a table's source can contain inline LaTeX, i.e. anything a
    /// `$…$` span could be parsed out of.
    ///
    /// This is the one thing in a measured layout that is NOT appearance-
    /// independent: `LatexRenderer.render` bakes the ink colour into the
    /// attachment image (light vs dark theme text), and that image is stored in
    /// the cell string. Everything else in a layout is geometry or a dynamic
    /// colour resolved at draw time. Cheap and deliberately over-eager — a `$`
    /// that is not maths only costs a second cache entry per appearance, while
    /// a miss would leave black glyphs on a dark table.
    static func mayContainInlineLatex(_ source: String) -> Bool {
        source.utf8.contains(36) || (source.utf8.contains(92) && source.contains(#"\("#))
    }

    /// Cache key prefix for a measured layout.
    ///
    /// Built from resolved-sRGB fingerprints (`colorKey`), but
    /// for BOTH appearances at once: two themes differ exactly when they differ
    /// under at least one appearance, so the result identifies the theme
    /// without tying the entry to the appearance that happened to be current.
    /// That is what lets a light/dark switch repaint a table without
    /// re-measuring it.
    ///
    /// Resolved components rather than `ObjectIdentifier`: NSColor addresses are
    /// reused after release, so instance identity can collide across two themes
    /// built in sequence (`colorKey`, and `sameNamedDynamicColorsDoNotCollide`).
    private static func layoutKeyPrefix(ctx: StylingContext, mayHaveMath: Bool) -> String {
        var prefix = ""
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            guard let appearance = NSAppearance(named: name) else { continue }
            prefix += themeKeyPrefix(ctx: ctx, appearance: appearance) + "|"
        }
        prefix += "x\(ctx.configuration.extensionRegistry.fingerprint)"
        // A baked LaTeX attachment is appearance-specific; see above.
        if mayHaveMath {
            let current = ctx.layoutBridge?.firstTextContainer?.textView?.effectiveAppearance
                ?? NSAppearance.currentDrawing()
            prefix += "|tex\(current.name.rawValue)"
        }
        return prefix
    }

    /// Returns the measured layout for `source`, from cache when possible.
    /// `measured` is true only when a fresh measurement actually happened.
    static func tableLayout(
        for source: String,
        parsed: ParsedTable,
        ctx: StylingContext,
        availableWidth: CGFloat
    ) -> (layout: TableLayout, measured: Bool) {
        let prefix = layoutKeyPrefix(ctx: ctx, mayHaveMath: mayContainInlineLatex(source))
        // Cell input offsets depend on exact bytes, including composed accents.
        let key = Data((prefix + "|" + source).utf8) as NSData
        if let cached = tableLayoutCache.object(forKey: key), cached.width == availableWidth {
            return (cached.layout, false)
        }
        let count = parsed.rows.count * parsed.header.count
        let retainMeasurements = (128...32_768).contains(count) && key.length <= 1_048_576
        let layout = measureTable(
            parsed,
            baseFont: ctx.baseFont,
            theme: ctx.configuration.theme,
            codeBackgroundColor: ctx.codeBackgroundColor,
            latex: ctx.services.latex,
            availableWidth: availableWidth,
            extensions: ctx.configuration.extensions,
            reuseKey: retainMeasurements ? prefix as NSString : nil
        )
        let entry = CachedTableLayout(width: availableWidth, layout: layout)
        tableLayoutCache.store(entry, for: key)
        return (layout, true)
    }

    // TextKit may return a non-contiguous NSString even for one table.
    // Re-reading it for rows, hashes, math and the layout key would convert
    // the same UTF-16 runs each time. Copy only the table, once. Keep the
    // temporary UTF-16 buffer at or below 2 MiB even for very large documents.
    static func tableSource(in text: NSString, range: NSRange) -> String {
        guard range.length >= 4096 else { return text.substring(with: range) }
        guard range.length <= 1_048_576 else {
            var source = text.substring(with: range)
            source.makeContiguousUTF8()
            return source
        }
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: range.length) { units in
            text.getCharacters(units.baseAddress!, range: range)
            return String(decoding: units, as: UTF16.self)
        }
    }

    // An appended blank row cannot change column widths or wrapping.
    // Reuse the exact source and appearance at the same width, or if
    // all columns fit at their natural widths in the new space.
    private static func layoutFromAppendedRow(_ source: String, ctx: StylingContext, width: CGFloat) -> TableLayout? {
        guard source.hasSuffix("  |") else { return nil }
        let raw = source as NSString
        var start = 0
        raw.getLineStart(&start, end: nil, contentsEnd: nil, for: NSRange(location: raw.length - 1, length: 0))
        guard start > 1, raw.character(at: start - 1) == 10, raw.character(at: start - 2) != 13 else { return nil }
        let line = raw.substring(from: start)
        guard line.hasPrefix("|"), line.utf8.allSatisfy({ $0 == 124 || $0 == 32 }) else { return nil }
        let prefix = layoutKeyPrefix(ctx: ctx, mayHaveMath: mayContainInlineLatex(source))
        let key = Data((prefix + "|" + source).utf8) as NSData
        if let hit = tableLayoutCache.object(forKey: key), hit.width == width { return hit.layout }
        let prior = Data((prefix + "|" + raw.substring(to: start - 1)).utf8) as NSData
        guard let entry = tableLayoutCache.object(forKey: prior) else { return nil }
        let old = entry.layout
        guard entry.width == width || (old.usesNaturalWidths && old.size.width <= width),
              line == "|" + String(repeating: "  |", count: old.columnCount) else { return nil }

        let height = ceil(ctx.baseFont.ascender - ctx.baseFont.descender + ctx.baseFont.leading)
        let added = height + 2 * TableLayout.cellVPadding + TableLayout.borderWidth
        let empty = NSAttributedString(string: "")
        let body = old.bodyCells + [Array(repeating: empty, count: old.columnCount)]
        let size = NSSize(width: old.size.width, height: old.size.height + added)
        let layout = TableLayout(columnWidths: old.columnWidths,
                                 rowContentHeights: old.rowContentHeights + [height],
                                 columnLeft: old.columnLeft, rowTop: old.rowTop + [size.height],
                                 size: size, alignments: old.alignments, headerCells: old.headerCells,
                                 bodyCells: body, usesNaturalWidths: old.usesNaturalWidths, mutedText: old.mutedText)
        let bytes = entry.bytes + 2 * MemoryLayout<CGFloat>.size + old.columnCount * TableLayout.cellCost(empty)
        let changed = CachedTableLayout(width: width, layout: layout, bytes: bytes)
        tableLayoutCache.store(changed, for: key)
        return layout
    }

    // A freshly inserted cell contributes no width. For single-line typing in
    // that cell, reuse all other measurements at their natural widths. If the
    // edit could start wrapping text, take the full measurement path instead.
    private static func layoutFromEmptyCell(_ field: TableCellEditor, source: String,
                                            ctx: StylingContext, width: CGFloat) -> TableLayout? {
        guard field.publishing, field.cell.row > 0, field.source.text.isEmpty,
              field.source.range.length == 0 else { return nil }
        let changedMath = mayContainInlineLatex(source)
        let prefix = layoutKeyPrefix(ctx: ctx, mayHaveMath: changedMath)
        let changedKey = Data((prefix + "|" + source).utf8) as NSData
        if let hit = tableLayoutCache.object(forKey: changedKey), hit.width == width { return hit.layout }
        let base = field.initialTableToken
        let baseMath = mayContainInlineLatex(base)
        let originalPrefix = changedMath == baseMath ? prefix : layoutKeyPrefix(ctx: ctx, mayHaveMath: baseMath)
        let key = Data((originalPrefix + "|" + base).utf8) as NSData
        guard let entry = tableLayoutCache.object(forKey: key), entry.width == width else { return nil }
        let old = entry.layout
        let row = field.cell.row, column = field.cell.column
        guard old.usesNaturalWidths, row < old.rowCount, column >= 0, column < old.columnCount,
              old.bodyCells[row - 1][column].length == 0 else { return nil }
        let original = base as NSString, next = source as NSString
        let insertion = field.source.range.location
        guard next.length > original.length, insertion >= 0, insertion <= original.length else { return nil }
        let added = next.substring(with: NSRange(location: insertion, length: next.length - original.length))
        guard added.rangeOfCharacter(from: .newlines) == nil,
              original.replacingCharacters(in: field.source.range, with: added).utf8.elementsEqual(source.utf8)
        else { return nil }
        func cells(_ text: NSString) -> [String] {
            var start = 0, end = 0
            text.getLineStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: insertion, length: 0))
            return parseTableRow(text.substring(with: NSRange(location: start, length: end - start)))
        }
        let before = cells(original), after = cells(next)
        guard before.count == old.columnCount, after.count == before.count, before[column].isEmpty,
              before.indices.allSatisfy({ $0 == column || before[$0].utf8.elementsEqual(after[$0].utf8) })
        else { return nil }
        let value = formattedCellString(after[column], baseFont: ctx.baseFont, header: false,
                                        theme: ctx.configuration.theme, codeBackgroundColor: ctx.codeBackgroundColor,
                                        latex: ctx.services.latex, extensions: ctx.configuration.extensions)
        guard !value.string.contains("\n") else { return nil }
        let current = old.columnWidths[column]
        let needed = max(current, ceil(value.size().width))
        let delta = needed - current
        guard old.size.width + delta <= width,
              ceil(value.boundingRect(with: NSSize(width: needed, height: .greatestFiniteMagnitude),
                                      options: [.usesLineFragmentOrigin]).height) <= old.rowContentHeights[row]
        else { return nil }
        var body = old.bodyCells, widths = old.columnWidths, left = old.columnLeft
        body[row - 1][column] = value
        widths[column] = needed
        if delta > 0 {
            for i in (column + 1)..<left.count { left[i] += delta }
        }
        let updated = TableLayout(columnWidths: widths, rowContentHeights: old.rowContentHeights,
                                  columnLeft: left, rowTop: old.rowTop,
                                  size: NSSize(width: old.size.width + delta, height: old.size.height),
                                  alignments: old.alignments, headerCells: old.headerCells, bodyCells: body,
                                  usesNaturalWidths: true, mutedText: old.mutedText)
        // The text storage owns this temporary result. Caching every
        // typed prefix can evict the source of the very next edit.
        return updated
    }

    static func styleTables(_ ctx: StylingContext) -> [StyledRange] {
        let tableIndexed = ctx.tableIndexed
        let scope = ctx.scoped(tableIndexed)
        guard !scope.isEmpty else { return [] }
        var attrs: [StyledRange] = []
        // Per-content occurrence counter so identical tables get distinct sourceIDs.
        var occurrenceByContentHash: [Int: Int] = [:]
        var tableCount = 0
        var renderedCount = 0
        let tablesT0 = DispatchTime.now().uptimeNanoseconds
        // Iterate the pre-classified table array (not all document tokens).
        // The occurrence counter exists for stable duplicate-table sourceIDs,
        // and a sourceID is only CONSUMED by a table that renders this pass
        // (inactive + in scope). Equal content implies equal source length,
        // so only tables sharing a length with a rendering table can affect
        // its occurrence index — every other inactive table skips the
        // substring + parse/hash AND the .spellingState write (applied
        // UNCLIPPED, it used to touch every table in the document on every
        // keystroke). Typing prose renders no table → all tables skip.
        var neededLengths: Set<Int> = []
        for (idx, token) in scope
        where ctx.configuration.editsTableCells || !ctx.activeTokenIndices.contains(idx) {
            neededLengths.insert(token.range.length)
        }
        var skippedCount = 0
        var wideCount = 0
        var metaNanos: UInt64 = 0
        enum Content {
            case measured(TableLayout)
            case parsed(ParsedTable)
        }
        let containerWidth = effectiveTableWidth(for: ctx)
        let field = ctx.configuration.editsTableCells
            ? (ctx.layoutBridge?.firstTextContainer?.textView as? NativeTextView)?.tableCellEditor
            : nil
        // Duplicates after the last visible table cannot change any ID
        // emitted by this pass. Earlier equal lengths still count.
        for (idx, token) in tableIndexed[..<scope.endIndex] {
            tableCount += 1
            if !ctx.activeTokenIndices.contains(idx),
               !neededLengths.contains(token.range.length) {
                skippedCount += 1
                continue
            }
            // Tokenizer already drops tables overlapping fenced code, so no re-check here.
            let metaT0 = DispatchTime.now().uptimeNanoseconds
            let source = tableSource(in: ctx.nsText, range: token.range)
            let content: Content
            let hash: Int
            if let field, field.cell.tableRange.location == token.range.location,
               let layout = layoutFromEmptyCell(field, source: source, ctx: ctx, width: containerWidth) {
                content = .measured(layout)
                hash = stableTableContentHash(for: source)
            } else if ctx.configuration.editsTableCells, !ctx.outsideScope(token.range),
                      let layout = layoutFromAppendedRow(source, ctx: ctx, width: containerWidth) {
                content = .measured(layout)
                hash = stableTableContentHash(for: source)
            } else {
                let meta = tableMeta(for: source)
                guard let parsed = meta.parsed else { continue }
                content = .parsed(parsed)
                hash = meta.hash
            }
            metaNanos &+= DispatchTime.now().uptimeNanoseconds - metaT0

            // Advance occurrence index even for active/out-of-scope tables so
            // inactive duplicates keep stable sourceIDs.
            let occurrenceIndex = occurrenceByContentHash[hash, default: 0]
            occurrenceByContentHash[hash] = occurrenceIndex + 1

            guard !ctx.outsideScope(token.range) else { continue }
            attrs.append((token.range, [.spellingState: 0]))
            let isActive = ctx.activeTokenIndices.contains(idx) && !ctx.configuration.editsTableCells
            if isActive {
                // Caret inside the table — show editable source, pipes muted like other syntax.
                let muted = ctx.configuration.theme.mutedText
                let body = ctx.configuration.theme.bodyText
                attrs.append((token.range, [.foregroundColor: body, .font: ctx.baseFont]))
                // Mute each `|` so the structure stays legible while editing.
                let end = NSMaxRange(token.range)
                var i = token.range.location
                while i < end {
                    if ctx.nsText.character(at: i) == 0x7C {   // '|'
                        attrs.append((NSRange(location: i, length: 1), [.foregroundColor: muted]))
                    }
                    i += 1
                }
                continue
            }

            // Cells wrap to the container width (Obsidian-style); the layout
            // only exceeds it when the per-column floors genuinely don't fit,
            // in which case the fragment draws it clipped to the column and
            // shifted by the offset the text view keeps for it. No pixels on
            // either path.
            let layout: TableLayout
            switch content {
            case .measured(let existing):
                layout = existing
            case .parsed(let parsed):
                let ready = tableLayout(for: source, parsed: parsed, ctx: ctx, availableWidth: containerWidth)
                layout = ready.layout
                if ready.measured { renderedCount += 1 }
            }
            let naturalSize = layout.size
            let isWide = naturalSize.width > containerWidth + 0.5
            let imageBounds = CGRect(x: 0, y: 0, width: naturalSize.width, height: naturalSize.height)
            if isWide { wideCount += 1 }
            let mode: RenderedStandaloneBlockMode = isWide
                ? .collapsedSourceScrollable(
                    markerTexts: [],
                    displayWidth: containerWidth,
                    sourceID: stableTableSourceID(for: source, occurrenceIndex: occurrenceIndex)
                )
                : .collapsedSource(markerTexts: [])
            _ = appendRenderedStandaloneBlock(
                for: token,
                rawContent: source,
                image: nil,
                imageBounds: imageBounds,
                tableLayout: layout,
                paragraphSpacingBefore: ctx.baseDefaultLineHeight * 0.5,
                paragraphSpacing: ctx.baseDefaultLineHeight * 0.5,
                alignment: .left,
                mode: mode,
                restyleOnWidthChange: true,
                ctx: ctx,
                attrs: &attrs
            )
        }
        if tableCount > 0 {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - tablesT0) / 1_000_000
            let metaMs = Double(metaNanos) / 1_000_000
            PerfTrace.note { "styleTables width=\(Int(effectiveContainerWidth(for: ctx))) wide=\(wideCount) scanned=\(tableCount) tables (skipped=\(skippedCount)), measured=\(renderedCount) layout in \(String(format: "%.2f", ms))ms (substring+meta=\(String(format: "%.2f", metaMs))ms)" }
        }
        return attrs
    }

    // MARK: - Parsing

    static func parseTableSource(_ source: String) -> ParsedTable? {
        let rawLines = source.components(separatedBy: CharacterSet.newlines)
        let lines = rawLines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard lines.count >= 2 else { return nil }

        let header = parseTableRow(lines[0])
        let alignments = parseTableAlignments(lines[1])
        guard !header.isEmpty, !alignments.isEmpty else { return nil }

        let columnCount = max(header.count, alignments.count)
        let bodyLines = Array(lines.dropFirst(2))

        func pad<T>(_ array: [T], to count: Int, with fill: T) -> [T] {
            if array.count == count { return array }
            if array.count > count { return Array(array.prefix(count)) }
            return array + Array(repeating: fill, count: count - array.count)
        }

        let paddedHeader = pad(header, to: columnCount, with: "")
        let paddedAlign = pad(alignments, to: columnCount, with: .left)
        let preserveRows = bodyLines.count >= 64 && bodyLines.count * columnCount <= 32_768
        let rows = bodyLines.map { line in
            let raw = preserveRows ? measuredRow(line) : parseTableRow(line)
            return pad(raw, to: columnCount, with: "")
        }

        return ParsedTable(header: paddedHeader, alignments: paddedAlign, rows: rows)
    }

    // Parsing the cell separators in each old row is independent of every
    // other row. Cache the unpadded result so moving, resizing or changing
    // columns never reuses a padded representation.
    private final class CellRow {
        let values: [String]
        init(_ values: [String]) { self.values = values }
    }

    private static let cellRows: NSCache<NSData, CellRow> = {
        let cache = NSCache<NSData, CellRow>()
        cache.countLimit = 8192
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    private static func measuredRow(_ line: String) -> [String] {
        let key = Data(line.utf8) as NSData
        if let prior = cellRows.object(forKey: key) { return prior.values }
        let raw = parseTableRow(line)
        let cost = 192 + key.length * 3 + raw.count * MemoryLayout<String>.stride
        cellRows.setObject(CellRow(raw), forKey: key, cost: cost)
        return raw
    }

    private static func parseTableRow(_ line: String) -> [String] {
        TableSourceRow(line).displayCells
    }

    private static func parseTableAlignments(_ line: String) -> [TableAlignment] {
        let cells = parseTableRow(line)
        return cells.map { cell in
            let trimmed = cell.trimmingCharacters(in: .whitespaces)
            let leading = trimmed.hasPrefix(":")
            let trailing = trimmed.hasSuffix(":")
            switch (leading, trailing) {
            case (true, true): return .center
            case (false, true): return .right
            default: return .left
            }
        }
    }

    // MARK: - Inline-formatted cell strings

    /// `<br>` → a real newline. A GFM row IS one source line, so `<br>` is the
    /// only in-cell line break the format has; without this it drew literally.
    static func expandCellLineBreaks(_ raw: String) -> String {
        guard raw.utf8.contains(60) else { return raw }
        return raw.replacingOccurrences(
            of: #"<br\s*/?>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
    }

    /// Raw cell → `NSAttributedString`: inline markdown applied, markers stripped, LaTeX as attachments.
    static func formattedCellString(
        _ raw: String,
        baseFont: NSFont,
        header: Bool,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        extensions: [any MarkdownExtension] = []
    ) -> NSAttributedString {
        formatCell(raw, baseFont: baseFont, header: header, theme: theme,
                   codeBackgroundColor: codeBackgroundColor, latex: latex, grammar: CellGrammar(extensions))
    }

    /// Build the grammar once per table. In particular its fingerprint and
    /// extension map are identical for the header and every body cell.
    private struct CellGrammar {
        let registry: ExtensionRegistry
        let byID: [String: any MarkdownExtension]

        init(_ extensions: [any MarkdownExtension]) {
            registry = ExtensionRegistry(extensions: extensions)
            var lookup: [String: any MarkdownExtension] = [:]
            for ext in extensions { lookup[ext.id] = ext }
            byID = lookup
        }
    }

    private static func formatCell(_ raw: String, baseFont: NSFont, header: Bool,
                                   theme: MarkdownEditorTheme, codeBackgroundColor: NSColor,
                                   latex: any LatexRenderer, grammar: CellGrammar) -> NSAttributedString {
        let descriptor = baseFont.fontDescriptor
        let pointSize = baseFont.pointSize
        let codeFont = NSFont.monospacedSystemFont(ofSize: pointSize, weight: .regular)
        let startFont = header
            ? (NSFont(descriptor: descriptor.withSymbolicTraits(.bold), size: pointSize) ?? baseFont)
            : baseFont
        let out = NSMutableAttributedString()
        // Substituted BEFORE inline parsing so the AST offsets index the same
        // string that gets drawn.
        let raw = expandCellLineBreaks(raw)
        appendInlineCell(
            InlineParser.parse(raw, registry: grammar.registry),
            in: raw as NSString, into: out,
            font: startFont, baseDescriptor: descriptor, pointSize: pointSize,
            codeFont: codeFont, theme: theme, codeBackgroundColor: codeBackgroundColor, latex: latex,
            extensionsByID: grammar.byID
        )
        return out
    }

    /// Compose `current`'s bold/italic traits with `kind` so nested emphasis stacks (italic+bold).
    private static func composeEmphasis(
        _ current: NSFont, _ kind: EmphasisKind,
        baseDescriptor: NSFontDescriptor, pointSize: CGFloat
    ) -> NSFont {
        var traits = current.fontDescriptor.symbolicTraits.intersection([.bold, .italic])
        switch kind {
        case .bold: traits.insert(.bold)
        case .italic: traits.insert(.italic)
        case .boldItalic: traits.formUnion([.bold, .italic])
        }
        return NSFont(descriptor: baseDescriptor.withSymbolicTraits(traits), size: pointSize) ?? current
    }

    /// Walk the inline AST into marker-stripped runs; LaTeX as attachments, images emitted raw.
    private static func appendInlineCell(
        _ nodes: [InlineNode],
        in ns: NSString,
        into out: NSMutableAttributedString,
        font: NSFont,
        baseDescriptor: NSFontDescriptor,
        pointSize: CGFloat,
        codeFont: NSFont,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        extensionsByID: [String: any MarkdownExtension] = [:]
    ) {
        func recurse(_ children: [InlineNode], _ f: NSFont) {
            appendInlineCell(children, in: ns, into: out, font: f, baseDescriptor: baseDescriptor,
                             pointSize: pointSize, codeFont: codeFont, theme: theme,
                             codeBackgroundColor: codeBackgroundColor, latex: latex,
                             extensionsByID: extensionsByID)
        }
        func appendPlain(_ range: NSRange, _ f: NSFont) {
            out.append(NSAttributedString(string: ns.substring(with: range),
                                          attributes: [.font: f, .foregroundColor: theme.bodyText, .tableCellInputRange: NSValue(range: range)]))
        }
        /// Draw a link's label in link colour, or its source when the label is empty —
        /// `[](url)` would otherwise leave the cell blank.
        func appendLinkLabel(_ source: NSRange, _ f: NSFont, _ label: () -> Void) {
            let start = out.length
            label()
            guard out.length > start else {
                appendPlain(source, f)
                return
            }
            out.addAttribute(.foregroundColor, value: theme.link,
                             range: NSRange(location: start, length: out.length - start))
        }
        for node in nodes {
            switch node {
            case .text(let r):
                appendPlain(r, font)
            case .escape(_, let character, _):
                appendPlain(character, font)
            case .emphasis(let kind, _, _, let children):
                recurse(children, composeEmphasis(font, kind, baseDescriptor: baseDescriptor, pointSize: pointSize))
            case .ext(let extNode):
                let start = out.length
                if extNode.children.isEmpty {
                    appendPlain(extNode.contentRange, font)
                } else {
                    recurse(extNode.children, font)
                }
                if out.length > start, let ext = extensionsByID[extNode.extensionID] {
                    let span = NSRange(location: start, length: out.length - start)
                    var attributes = ext.contentAttributes(theme: theme)
                    // A cell rasterizes through NSAttributedString drawing, which
                    // knows nothing of the line-box fill the layout fragment paints
                    // — fall back to the glyph-box background so a highlight inside
                    // a table still has one.
                    if let fill = attributes.removeValue(forKey: .markdownBlockBackground) {
                        attributes[.backgroundColor] = fill
                    }
                    out.addAttributes(attributes, range: span)
                }
            case .code(_, let content):
                out.append(NSAttributedString(string: ns.substring(with: content), attributes: [
                    .font: codeFont, .backgroundColor: codeBackgroundColor, .foregroundColor: theme.bodyText,
                    .tableCellInputRange: NSValue(range: content)
                ]))
            case .inlineLatex(let range, let content, _):
                if let entry = latex.render(latex: ns.substring(with: content), fontSize: pointSize, theme: theme) {
                    let attachment = NSTextAttachment()
                    attachment.image = entry.image
                    attachment.bounds = CGRect(x: 0, y: entry.baselineOffset,
                                               width: entry.size.width, height: entry.size.height)
                    let run = NSMutableAttributedString(attachment: attachment)
                    run.addAttribute(.tableCellInputRange, value: NSValue(range: range), range: NSRange(location: 0, length: run.length))
                    out.append(run)
                } else {
                    appendPlain(range, font)   // renderer unavailable → keep raw `$…$`
                }
            case .link(let range, let textRange, _, _, let children):
                // The whole `[text](url)` used to be drawn, so one long URL decided the
                // column width. Only the label is shown, like everywhere else in the body.
                appendLinkLabel(range, font) {
                    if children.isEmpty { appendPlain(textRange, font) } else { recurse(children, font) }
                }
            case .wikiLink(let range, let name, _, _):
                appendLinkLabel(range, font) { appendPlain(name, font) }
            case .image(let range, _, _, _),
                 .imageEmbed(let range, _, _):
                // A cell rasterizes at a fixed width and has nowhere to size an image.
                appendPlain(range, font)
            }
        }
    }

    // MARK: - Rendering

    // Typesetting is pure in the raw cell and the layout style. Keep a small
    // snapshot of the last large grid per style, never a chain of revisions.
    // Tiny grids have little to amortize. A very large table still displays
    // all content, but need not allocate an additional index for every cell.
    // New height/word measurements affect only our local array of values.
    private struct MeasuredCell {
        let text: NSAttributedString
        let natural: CGFloat
        var minimum: CGFloat?
        var wrapped: (width: CGFloat, height: CGFloat)?
    }

    private final class CellSnapshot {
        let indices: [SourceCacheKey: Int]
        let cells: [MeasuredCell]

        init(indices: [SourceCacheKey: Int], cells: [MeasuredCell]) {
            self.indices = indices
            self.cells = cells
        }
    }

    private static let cellSnapshots: NSCache<NSString, CellSnapshot> = {
        let cache = NSCache<NSString, CellSnapshot>()
        cache.countLimit = 4
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Measures a parsed table at `availableWidth`: per-column widths, per-row
    /// heights and one formatted `NSAttributedString` per cell.
    ///
    /// Pure geometry — nothing is rasterized, so the result costs the table's
    /// text rather than its pixel area, and the theme colors stay dynamic.
    /// There is deliberately no `appearance` parameter: a color never moves a
    /// glyph, so the measurement is identical in light and dark mode.
    static func measureTable(
        _ table: ParsedTable,
        baseFont: NSFont,
        theme: MarkdownEditorTheme,
        codeBackgroundColor: NSColor,
        latex: any LatexRenderer,
        availableWidth: CGFloat,
        extensions: [any MarkdownExtension] = [],
        reuseKey: NSString? = nil
    ) -> TableLayout {
        let columnCount = table.alignments.count
        let cellHPadding = TableLayout.cellHPadding
        let cellVPadding = TableLayout.cellVPadding
        let borderWidth = TableLayout.borderWidth
        let baseLineHeight: CGFloat = ceil(baseFont.ascender - baseFont.descender + baseFont.leading)
        let minColumnContentWidth: CGFloat = 16

        // Pre-format every cell so width measurement and drawing share one NSAttributedString.
        let grammar = CellGrammar(extensions)
        func formatted(_ string: String, header: Bool) -> NSAttributedString {
            formatCell(string, baseFont: baseFont, header: header, theme: theme,
                       codeBackgroundColor: codeBackgroundColor, latex: latex, grammar: grammar)
        }
        // CSS automatic table layout (W3C 17.5.2.2), which is what browser-based
        // editors like Obsidian get for free: each column has a MAXIMUM width
        // (content on one line) and a MINIMUM width (MCW — content may wrap but
        // must not overflow, i.e. the widest unbreakable whitespace-separated
        // segment). Measured segment-by-segment: a too-narrow boundingRect
        // would emergency-break INSIDE words and understate the minimum.
        func widestUnbreakableSegment(_ cell: NSAttributedString) -> CGFloat {
            let str = cell.string as NSString
            let whitespace = CharacterSet.whitespacesAndNewlines
            var widest: CGFloat = 0
            var segStart = -1
            for i in 0...str.length {
                let isBreak = i == str.length || {
                    guard let scalar = Unicode.Scalar(str.character(at: i)) else { return false }
                    return whitespace.contains(scalar)
                }()
                if isBreak {
                    if segStart >= 0 {
                        let segment = cell.attributedSubstring(from: NSRange(location: segStart, length: i - segStart))
                        widest = max(widest, ceil(segment.size().width))
                        segStart = -1
                    }
                } else if segStart < 0 {
                    segStart = i
                }
            }
            return widest
        }
        // `size()` lays a cell out as ONE line, so a cell broken by `<br>`
        // would report the sum of its lines as its natural width.
        func naturalWidth(_ cell: NSAttributedString) -> CGFloat {
            guard cell.string.contains("\n") else { return ceil(cell.size().width) }
            return ceil(cell.boundingRect(
                with: NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            ).width)
        }
        // Headers have a different font. Only body cells share measurements.
        let prior = reuseKey.flatMap { cellSnapshots.object(forKey: $0) }
        var indices: [SourceCacheKey: Int] = [:]
        var cells: [MeasuredCell] = []
        func index(_ raw: String, header: Bool) -> Int {
            let key = header || reuseKey == nil ? nil : SourceCacheKey(raw)
            if let key, let known = indices[key] { return known }
            let next = cells.count
            if let key { indices[key] = next }
            if let key, let prior, let old = prior.indices[key] {
                cells.append(prior.cells[old])
            } else {
                let text = formatted(raw, header: header)
                cells.append(MeasuredCell(text: text, natural: naturalWidth(text)))
            }
            return next
        }
        let headerIndices = table.header.map { index($0, header: true) }
        let bodyIndices = table.rows.map { $0.map { index($0, header: false) } }

        func columnMaxima(_ measure: (inout MeasuredCell) -> CGFloat) -> [CGFloat] {
            var widths = [CGFloat](repeating: minColumnContentWidth, count: columnCount)
            func visit(_ row: [Int]) {
                for (i, index) in row.enumerated() where i < columnCount {
                    widths[i] = max(widths[i], measure(&cells[index]))
                }
            }
            visit(headerIndices)
            for row in bodyIndices { visit(row) }
            return widths
        }
        let maxWidths = columnMaxima { $0.natural }

        // Distribute the available width:
        // - everything fits on one line → natural (maximum) widths;
        // - too wide → shrink to the available width, but never below a
        //   column's longest unbreakable word; the slack above the minimums is
        //   distributed proportionally to each column's (max − min) stretch;
        // - even the minimums don't fit (many-column tables) → columns stay at
        //   their minimums, the table renders wider than the container, and
        //   the fragment draws it clipped to the column and scrolls it.
        let chrome = CGFloat(columnCount) * 2 * cellHPadding
            + CGFloat(columnCount + 1) * borderWidth
        let contentAvailable = availableWidth - chrome
        let sumMax = maxWidths.reduce(0, +)
        var columnWidths = maxWidths
        if contentAvailable > 0, sumMax > contentAvailable {
            // Only a table that wraps needs a second pass over every word.
            let minWidths = columnMaxima { cell in
                if let min = cell.minimum { return min }
                let min = widestUnbreakableSegment(cell.text)
                cell.minimum = min
                return min
            }
            let sumMin = minWidths.reduce(0, +)
            if sumMin >= contentAvailable {
                columnWidths = minWidths
            } else {
                let extra = contentAvailable - sumMin
                let totalStretch = sumMax - sumMin
                columnWidths = zip(minWidths, maxWidths).map { mn, mx in
                    mn + ((mx - mn) / totalStretch * extra).rounded(.down)
                }
            }
        }

        // Per-row heights: each row is as tall as its tallest (wrapped) cell.
        func cellHeight(_ index: Int, col: Int) -> CGFloat {
            let width = columnWidths[col]
            if let old = cells[index].wrapped, old.width == width { return old.height }
            let bounds = cells[index].text.boundingRect(
                with: NSSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin]
            )
            let height = ceil(bounds.height)
            cells[index].wrapped = (width, height)
            return height
        }
        let rowCount = 1 + table.rows.count // header + body rows
        var rowContentHeights = [CGFloat](repeating: baseLineHeight, count: rowCount)
        for (i, cell) in headerIndices.enumerated() where i < columnCount {
            rowContentHeights[0] = max(rowContentHeights[0], cellHeight(cell, col: i))
        }
        for (rowIdx, row) in bodyIndices.enumerated() {
            for (i, cell) in row.enumerated() where i < columnCount {
                rowContentHeights[rowIdx + 1] = max(rowContentHeights[rowIdx + 1], cellHeight(cell, col: i))
            }
        }

        let totalWidth = columnWidths.reduce(0, +)
            + CGFloat(columnCount) * 2 * cellHPadding
            + CGFloat(columnCount + 1) * borderWidth
        let totalHeight = rowContentHeights.reduce(0) { $0 + $1 + 2 * cellVPadding }
            + CGFloat(rowCount + 1) * borderWidth

        let size = NSSize(width: totalWidth, height: totalHeight)

        // Pre-compute layout offsets (top-down coords; drawing runs flipped).
        var columnLeft = [CGFloat](repeating: 0, count: columnCount + 1)
        columnLeft[0] = borderWidth
        for i in 0..<columnCount {
            columnLeft[i + 1] = columnLeft[i] + columnWidths[i] + 2 * cellHPadding + borderWidth
        }
        var rowTop = [CGFloat](repeating: 0, count: rowCount + 1)
        rowTop[0] = borderWidth
        for i in 0..<rowCount {
            rowTop[i + 1] = rowTop[i] + rowContentHeights[i] + 2 * cellVPadding + borderWidth
        }

        let layout = TableLayout(
            columnWidths: columnWidths,
            rowContentHeights: rowContentHeights,
            columnLeft: columnLeft,
            rowTop: rowTop,
            size: size,
            alignments: table.alignments,
            headerCells: headerIndices.map { cells[$0].text },
            bodyCells: bodyIndices.map { $0.map { cells[$0].text } },
            usesNaturalWidths: columnWidths == maxWidths,
            mutedText: theme.mutedText
        )
        if let reuseKey {
            let cost = layout.approximateByteCount + cells.count * 128
            if cost <= cellSnapshots.totalCostLimit {
                let snapshot = CellSnapshot(indices: indices, cells: cells)
                cellSnapshots.setObject(snapshot, forKey: reuseKey, cost: cost)
            }
        }
        return layout
    }

    // MARK: - Scrollable table helpers

    /// Container width with fallback chain for "styler runs before layout" case.
    static func effectiveContainerWidth(for ctx: StylingContext) -> CGFloat {
        if let container = ctx.layoutBridge?.firstTextContainer {
            let raw = container.size.width
            if raw.isFinite, raw > 0, raw < 100_000 { return raw }
            if let textView = container.textView {
                let inset = textView.textContainerInset
                let usable = textView.bounds.width - inset.width * 2
                if usable.isFinite, usable > 0 { return usable }
                let frameUsable = textView.frame.width - inset.width * 2
                if frameUsable.isFinite, frameUsable > 0 { return frameUsable }
            }
        }
        return 500
    }

    /// Tables can use the outer editor gutters independently of the prose container.
    static func effectiveTableWidth(for ctx: StylingContext) -> CGFloat {
        if ctx.configuration.tablesUseAvailableWidth,
           let view = ctx.layoutBridge?.firstTextContainer?.textView {
            let width = view.bounds.width - 2 * ctx.configuration.textInsets.horizontal
            if width.isFinite, width > 0 { return width }
        }
        return effectiveContainerWidth(for: ctx)
    }

    /// Content-only hash; intentionally collides for identical tables — disambiguated by occurrence index.
    static func stableTableContentHash(for source: String) -> Int {
        var hasher = Hasher()
        hasher.combine("table-overlay-v1")
        hasher.combine(SourceCacheKey(source))
        return hasher.finalize()
    }

    /// Per-instance ID = (content, nth-occurrence); stable across re-styles so scroll offsets persist.
    static func stableTableSourceID(for source: String, occurrenceIndex: Int) -> Int {
        var hasher = Hasher()
        hasher.combine("table-overlay-v2")
        hasher.combine(SourceCacheKey(source))
        hasher.combine(occurrenceIndex)
        return hasher.finalize()
    }
}
