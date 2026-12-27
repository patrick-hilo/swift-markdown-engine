import AppKit

/// Host integration for rendered table text; all ranges index the editor's existing string.
@MainActor public protocol MarkdownTableTextAccess: AnyObject {
    func copySelectedTableText(to pasteboard: NSPasteboard) -> Bool
    func tableSearchResults(for query: String) -> (tables: [NSRange], matches: [NSRange])
    /// Marks the host's find matches, prose and table alike; `current` is drawn stronger.
    func setFindHighlights(_ ranges: [NSRange], current: NSRange?)
    /// Scrolls a rendered table sideways until `range` shows and returns the matched
    /// text's rect in view coordinates, for the host to bring into the viewport the
    /// way it reveals prose. `nil` when `range` is not inside a rendered table.
    func revealTableText(in range: NSRange) -> CGRect?
}

struct TableTextSelection {
    let tableRange: NSRange
    let snapshot: String
    let sourceRange: NSRange
    let text: String
}

struct TablePointer {
    let tableRange: NSRange
    let point: CGPoint
    let snapshot: String
    var selection: (anchor: Int, content: TableTextContent)?
    var dragging: Bool { selection != nil }
}

/// The display string and its UTF-16 offsets are needed only for a drag.
/// Build a projection only for cells that actually intersect the selection.
struct TableTextContent {
    let text: NSString
    private let starts: [Int]
    private let rows: [TableSourceRow]
    private let layout: TableLayout

    init(table: RenderedTable, source: String) {
        layout = table.layout
        rows = TableSourceRow.rows(in: source)
        var output = ""
        var offsets: [Int] = []
        var length = 0
        for row in 0..<min(rows.count, table.layout.rowCount) {
            for column in 0..<table.layout.columnCount {
                if column > 0 || row > 0 {
                    output += column > 0 ? "\t" : "\n"
                    length += 1
                }
                // Bridging the growing output to NSString for each offset is quadratic.
                offsets.append(length)
                guard let cell = table.layout.cellText(row: row, column: column) else { continue }
                output += cell.string
                length += cell.length
            }
        }
        text = output as NSString
        starts = offsets
    }

    func start(row: Int, column: Int) -> Int? {
        let index = row * layout.columnCount + column
        return starts.indices.contains(index) ? starts[index] : nil
    }

    func sourceRange(for selected: NSRange) -> NSRange? {
        guard selected.length > 0 else { return nil }
        var lo = 0, hi = starts.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if starts[mid] <= selected.location { lo = mid + 1 } else { hi = mid }
        }
        var first: NSRange?, last: NSRange?
        for i in max(0, lo - 1)..<starts.count {
            let start = starts[i]
            if start >= NSMaxRange(selected) { break }
            let row = i / layout.columnCount, column = i % layout.columnCount
            guard let formatted = layout.cellText(row: row, column: column) else { continue }
            let overlap = NSIntersectionRange(selected, NSRange(location: start, length: formatted.length))
            guard overlap.length > 0, let source = rows[row].cell(column) else { continue }
            let projection = TableCellProjection(source: source, formatted: formatted)
            let local = NSRange(location: overlap.location - start, length: overlap.length)
            if let span = projection.sourceRange(for: local) {
                if first == nil { first = span }
                last = span
            }
        }
        guard let first, let last else { return nil }
        return NSRange(location: first.location, length: NSMaxRange(last) - first.location)
    }
}

extension NativeTextView: MarkdownTableTextAccess {
    func validTableSelection() -> TableTextSelection? {
        guard !configuration.rawSourceMode, configuration.editsTableCells,
              let selected = tableTextSelection, selected.sourceRange == selectedRange(),
              NSMaxRange(selected.tableRange) <= (string as NSString).length,
              NativeTextViewCoordinator.sameSource((string as NSString).substring(with: selected.tableRange), selected.snapshot) else { return nil }
        return selected
    }

    public func copySelectedTableText(to pasteboard: NSPasteboard) -> Bool {
        guard let selected = validTableSelection() else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(selected.text, forType: .string)
    }

    func beginTableTextPointer(with event: NSEvent) -> Bool {
        guard configuration.editsTableCells, !configuration.rawSourceMode,
              event.clickCount == 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard let cell = tableCell(at: point), let table = renderedTable(at: cell.tableRange.location) else { return false }
        let source = (string as NSString).substring(with: table.range)
        if beginTableEdgeMove(at: point, cell: cell, table: table, source: source) { return true }
        cancelTableTextPointer()
        endTableCellEditing()
        tableTextSelection = nil
        tablePointer = TablePointer(tableRange: table.range, point: point, snapshot: source)
        window?.makeFirstResponder(self)
        return true
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let move = tableEdgeMove {
            guard move.dragging || hypot(point.x - move.point.x, point.y - move.point.y) >= 3 else { return }
            if !move.dragging, window?.isKeyWindow == true { NSCursor.closedHand.set() }
            move.dragging = true
            startTableDrag(with: event)
            updateTableMove(move, at: point)
            return
        }
        guard var pointer = tablePointer else { super.mouseDragged(with: event); return }
        guard pointer.dragging || hypot(point.x - pointer.point.x, point.y - pointer.point.y) >= 3 else { return }
        if !pointer.dragging {
            guard let table = renderedTable(at: pointer.tableRange.location), table.range == pointer.tableRange,
                  unchangedTable(pointer) else { cancelTableTextPointer(); return }
            let content = TableTextContent(table: table, source: pointer.snapshot)
            guard let index = tableTextIndex(at: pointer.point, table: table, content: content) else {
                cancelTableTextPointer()
                return
            }
            pointer.selection = (index, content)
            tablePointer = pointer
        }
        startTableDrag(with: event)
        updateTableDragSelection(at: point)
    }

    private func startTableDrag(with event: NSEvent) {
        tableDragWindowPoint = event.locationInWindow
        if tableDragTimer == nil {
            let timer = Timer(timeInterval: 1.0 / configuration.dragSelection.ticksPerSecond, repeats: true) { [weak self] _ in
                self?.performTableDragTick()
            }
            tableDragTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func unchangedTable(_ pointer: TablePointer) -> Bool {
        guard let storage = textStorage, NSMaxRange(pointer.tableRange) <= storage.length else { return false }
        let source = (storage.string as NSString).substring(with: pointer.tableRange)
        return NativeTextViewCoordinator.sameSource(source, pointer.snapshot)
    }

    private func updateTableDragSelection(at point: CGPoint) {
        guard let pointer = tablePointer, let (anchor, content) = pointer.selection,
              let table = renderedTable(at: pointer.tableRange.location), table.range == pointer.tableRange,
              unchangedTable(pointer) else { cancelTableTextPointer(); return }
        guard let focus = tableTextIndex(at: point, table: table, content: content) else { return }
        let source = pointer.snapshot
        var selection = NSRange(location: min(anchor, focus), length: abs(focus - anchor))
        if selection.length > 0 { selection = content.text.rangeOfComposedCharacterSequences(for: selection) }
        guard let local = content.sourceRange(for: selection) else {
            tableTextSelection = nil
            setSelectedRange(NSRange(location: table.range.location, length: 0))
            invalidateFragmentSurface(in: table.viewport)
            return
        }
        let range = NSRange(location: table.range.location + local.location, length: local.length)
        setSelectedRange(range)
        tableTextSelection = TableTextSelection(tableRange: table.range, snapshot: source, sourceRange: range,
                                                text: content.text.substring(with: selection))
        invalidateFragmentSurface(in: table.viewport)
    }

    override func mouseUp(with event: NSEvent) {
        if let move = tableEdgeMove {
            finishTableMove(move, at: convert(event.locationInWindow, from: nil))
            return
        }
        guard let pointer = tablePointer else { super.mouseUp(with: event); return }
        cancelTableTextPointer()
        if !pointer.dragging, unchangedTable(pointer),
           renderedTable(at: pointer.tableRange.location)?.range == pointer.tableRange {
            _ = beginTableCellEditing(at: pointer.point)
        }
    }

    func cancelTableTextPointer() {
        tableDragTimer?.invalidate(); tableDragTimer = nil
        tablePointer = nil; tableDragWindowPoint = nil
        if let move = tableEdgeMove {
            move.preview.removeFromSuperview()
            if move.dragging, window?.isKeyWindow == true { NSCursor.iBeam.set() }
            tableEdgeMove = nil
        }
    }

    func performTableDragTick() {
        guard window != nil, !configuration.rawSourceMode,
              tableEdgeMove?.dragging == true || tablePointer?.dragging == true,
              let start = tableEdgeMove?.target.range.location ?? tablePointer?.tableRange.location,
              let held = tableDragWindowPoint, let scroll = enclosingScrollView, let table = renderedTable(at: start) else {
            cancelTableTextPointer(); return
        }
        let point = convert(held, from: nil)
        let edge = configuration.dragSelection.edgeTriggerDistance
        let visible = visibleRect
        if let move = tableEdgeMove {
            guard isEditable, window?.firstResponder === self,
                  table.range == move.target.range, table.sourceID == move.sourceID else {
                cancelTableTextPointer(); return
            }
            guard move.contains(point, table: table, visible: visible) else { return }
        }
        let vertical: CGFloat = point.y < visible.minY + edge ? -1 : point.y > visible.maxY - edge ? 1 : 0
        var moved = false
        if vertical != 0, tableEdgeMove?.axis != .column {
            let clip = scroll.contentView
            let old = clip.bounds.origin
            var step = configuration.dragSelection.scrollStepPerTick
            if tableEdgeMove != nil {
                let remaining = vertical > 0 ? table.viewport.maxY - visible.maxY : visible.minY - table.viewport.minY
                step = min(step, max(0, remaining))
            }
            let desired = old.y + vertical * step
            let constrained = clip.constrainBoundsRect(CGRect(origin: CGPoint(x: old.x, y: desired), size: clip.bounds.size))
            if constrained.origin != old {
                (scroll as? ClampedScrollView)?.cancelPendingScrollRestore()
                clip.scroll(to: constrained.origin)
                scroll.reflectScrolledClipView(clip)
                (scroll as? ClampedScrollView)?.clampToInsets()
                moved = true
            }
        }
        if tableEdgeMove?.axis != .row, let id = table.sourceID {
            let step: CGFloat = point.x < table.viewport.minX + edge ? -24 : point.x > table.viewport.maxX - edge ? 24 : 0
            let offset = min(max(0, table.offset + step), max(0, table.layout.size.width - table.viewport.width))
            if offset != table.offset {
                tableHorizontalScrollOffsets[id] = offset
                if tableEdgeMove != nil { invalidateFragmentSurface(in: table.viewport) }
                moved = true
            }
        }
        guard moved else { return }
        let current = convert(held, from: nil)
        if let move = tableEdgeMove { updateTableMove(move, at: current) }
        else { updateTableDragSelection(at: current) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { cancelTableTextPointer() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if validTableSelection() != nil {
            let menu = NSMenu()
            menu.addItem(withTitle: "Copy", action: #selector(copy(_:)), keyEquivalent: "")
            return menu
        }
        let point = convert(event.locationInWindow, from: nil)
        if let cell = tableCell(at: point), let menu = menuForTableCell(cell) { return menu }
        // AppKit selects the word under the pointer before invoking the
        // text delegate. Revealing the source can move the drawn image.
        // Capture the original hit before asking for the standard menu.
        if let add = onImageContextMenu, let window, event.window === window,
           event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           let image = renderedMarkdownImage(at: point) {
            let menu = super.menu(for: event) ?? NSMenu()
            add(menu, self, image)
            return menu
        }
        return super.menu(for: event)
    }

    private func tableTextIndex(at point: CGPoint, table: RenderedTable, content: TableTextContent) -> Int? {
        let local = CGPoint(x: min(max(0, point.x - table.viewport.minX + table.offset), table.layout.size.width - 1),
                            y: min(max(0, point.y - table.viewport.minY), table.layout.size.height - 1))
        guard let target = table.layout.cell(at: local),
              let formatted = table.layout.cellText(row: target.row, column: target.column),
              let rect = table.layout.cellTextRect(row: target.row, column: target.column) else { return nil }
        guard let start = content.start(row: target.row, column: target.column) else { return nil }
        let geometry = TableCellTextGeometry(formatted, size: rect.size, alignment: table.layout.alignments[target.column])
        return start + geometry.insertionIndex(at: CGPoint(x: local.x - rect.minX, y: local.y - rect.minY))
    }

    public func tableSearchResults(for query: String) -> (tables: [NSRange], matches: [NSRange]) {
        guard !configuration.rawSourceMode, let storage = textStorage,
              let coordinator = delegate as? NativeTextViewCoordinator,
              let parsed = coordinator.cachedParsedDocument, !parsed.classified.table.isEmpty else { return ([], []) }
        var tables: [NSRange] = [], matches: [NSRange] = []
        let text = storage.string as NSString
        for (_, token) in parsed.classified.table {
            // Search needs cell text, not viewport geometry. The same layout
            // used to draw a table is already on its text storage anchor.
            guard NSMaxRange(token.range) <= storage.length else { continue }
            storage.enumerateAttribute(.tableLayout, in: token.range, options: .longestEffectiveRangeNotRequired) { value, anchor, stop in
                guard let layout = value as? TableLayout,
                      let range = storage.currentBlockRange(at: anchor.location),
                      range.location == token.range.location else { return }
                stop.pointee = true
                tables.append(range)
                guard !query.isEmpty else { return }
                var rows: [TableSourceRow]?
                for row in 0..<layout.rowCount {
                    for column in 0..<layout.columnCount {
                        guard let formatted = layout.cellText(row: row, column: column) else { continue }
                        let cell = formatted.string as NSString
                        var hit = cell.range(of: query, options: .caseInsensitive)
                        guard hit.location != NSNotFound else { continue }
                        // Unmatched cells need no UTF-16 projection. Skip the
                        // entire source scan for tables with no match.
                        if rows == nil { rows = TableSourceRow.rows(in: text.substring(with: range)) }
                        guard let rows, row < rows.count, let span = rows[row].cell(column) else { continue }
                        let projection = TableCellProjection(source: span, formatted: formatted)
                        while hit.location != NSNotFound && hit.length > 0 {
                            if let source = projection.sourceRange(for: hit) {
                                matches.append(NSRange(location: range.location + source.location, length: source.length))
                            }
                            let next = NSMaxRange(hit)
                            guard next < cell.length else { break }
                            hit = cell.range(of: query, options: .caseInsensitive, range: NSRange(location: next, length: cell.length - next))
                        }
                    }
                }
            }
        }
        return (tables, matches)
    }

    public func setFindHighlights(_ ranges: [NSRange], current: NSRange?) {
        findRanges = ranges; findCurrent = current
        invalidateFragmentSurface(in: visibleRect)
    }

    public func revealTableText(in range: NSRange) -> CGRect? {
        guard !configuration.rawSourceMode, range.location != NSNotFound, range.length > 0,
              let coordinator = delegate as? NativeTextViewCoordinator,
              let parsed = coordinator.cachedParsedDocument else { return nil }
        let nearby = MarkdownStyler.scopedSlice(parsed.classified.table, lo: range.location, hi: NSMaxRange(range) + 1)
        guard let token = nearby.first(where: { NSIntersectionRange($0.1.range, range).length > 0 })?.1 else { return nil }
        endTableCellEditing()
        ensureLayout(forCharacterRange: NSRange(location: token.range.location, length: 1))
        guard let table = renderedTable(at: token.range.location) else { return nil }
        let overlap = NSIntersectionRange(range, table.range)
        guard overlap.length > 0 else { return nil }
        let local = NSRange(location: overlap.location - table.range.location, length: overlap.length)
        let rows = TableSourceRow.rows(in: (string as NSString).substring(with: table.range))
        for (row, line) in rows.enumerated() where NSIntersectionRange(line.sourceRange, local).length > 0 {
            for column in 0..<table.layout.columnCount {
                guard let span = line.cell(column), NSIntersectionRange(span.range, local).length > 0,
                      let cellRect = table.layout.cellTextRect(row: row, column: column),
                      let formatted = table.layout.cellText(row: row, column: column) else { continue }
                let projection = TableCellProjection(source: span, formatted: formatted)
                guard let display = projection.displayRanges(for: local).first else { continue }
                let geometry = TableCellTextGeometry(formatted, size: cellRect.size, alignment: table.layout.alignments[column])
                let rect = geometry.rect(for: display).offsetBy(dx: cellRect.minX, dy: cellRect.minY)
                return revealCellRect(rect, in: table)
            }
        }
        return nil
    }

    private func revealCellRect(_ rect: CGRect, in table: RenderedTable) -> CGRect {
        if let id = table.sourceID {
            var offset = table.offset
            if rect.minX < offset { offset = rect.minX }
            if rect.maxX > offset + table.viewport.width { offset = rect.maxX - table.viewport.width }
            tableHorizontalScrollOffsets[id] = max(0, min(offset, table.layout.size.width - table.viewport.width))
        }
        invalidateFragmentSurface(in: table.viewport)
        return CGRect(x: table.viewport.minX, y: table.viewport.minY + rect.minY, width: table.viewport.width, height: rect.height)
    }

    /// Resolve the source rows and colors once per draw. In particular,
    /// the cells at the end of a table must not each rescan all earlier rows.
    func tableCellDecorator(in table: NSRange) -> ((Int, Int, NSAttributedString) -> NSAttributedString)? {
        let selection = tableCellEditor == nil ? selectedRange() : NSRange()
        let selected = NSIntersectionRange(selection, table)
        let matches = findRanges.filter { NSIntersectionRange($0, table).length > 0 }
        guard selected.length > 0 || !matches.isEmpty,
              let storage = textStorage, NSMaxRange(table) <= storage.length else { return nil }
        let rows = TableSourceRow.rows(in: (storage.string as NSString).substring(with: table))
        let matchColor = configuration.theme.findMatchHighlight.withAlphaComponent(0.35)
        let currentColor = configuration.theme.findCurrentMatchHighlight
        let current = findCurrent
        return { row, column, cell in
            guard rows.indices.contains(row), let source = rows[row].cell(column) else { return cell }
            let span = NSRange(location: table.location + source.range.location, length: source.range.length)
            var painted: NSMutableAttributedString?
            var projection: TableCellProjection?
            func highlight(_ range: NSRange, color: NSColor) {
                let overlap = NSIntersectionRange(range, span)
                guard overlap.length > 0 else { return }
                let local = NSRange(location: overlap.location - table.location, length: overlap.length)
                if projection == nil { projection = TableCellProjection(source: source, formatted: cell) }
                for mapped in projection?.displayRanges(for: local) ?? [] {
                    if painted == nil { painted = NSMutableAttributedString(attributedString: cell) }
                    painted?.addAttribute(.backgroundColor, value: color, range: mapped)
                }
            }
            // Paint the current match last, also when the host selects it.
            if selected.length > 0 { highlight(selected, color: .selectedTextBackgroundColor) }
            for range in matches { highlight(range, color: matchColor) }
            if let current { highlight(current, color: currentColor) }
            return painted ?? cell
        }
    }

    func highlightedTableCell(_ cell: NSAttributedString, tableRange: NSRange, row: Int, column: Int) -> NSAttributedString {
        tableCellDecorator(in: tableRange)?(row, column, cell) ?? cell
    }
}
