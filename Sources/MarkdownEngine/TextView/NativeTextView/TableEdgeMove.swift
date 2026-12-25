import AppKit

/// Only a press at the edge allocates this state. The document remains intact
/// until the host receives a validated drop. All coordinates are view points.
@MainActor
final class TableEdgeMove {
    let target: TableCommandTarget
    let axis: TableMoveAxis
    let point: CGPoint
    let snapshot: String
    let sourceID: Int?
    let drop: @MainActor (Int) -> Void
    let preview = TableMovePreview()
    var dragging = false
    private var resignation: NSObjectProtocol?

    init(target: TableCommandTarget, axis: TableMoveAxis, point: CGPoint, source: String,
         sourceID: Int?, view: NativeTextView, drop: @escaping @MainActor (Int) -> Void) {
        self.target = target
        self.axis = axis
        self.point = point
        self.snapshot = source
        self.sourceID = sourceID
        self.drop = drop
        resignation = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                                                              object: view.window, queue: .main) { [weak view] _ in
            MainActor.assumeIsolated { view?.cancelTableTextPointer() }
        }
    }

    deinit {
        if let resignation { NotificationCenter.default.removeObserver(resignation) }
    }

    var origin: Int { axis == .row ? target.row : target.column }

    func contains(_ point: CGPoint, table: RenderedTable, visible: CGRect) -> Bool {
        let clip = table.viewport.intersection(visible)
        return !clip.isEmpty && clip.insetBy(dx: -24, dy: -24).contains(point)
    }

    func destination(at point: CGPoint, table: RenderedTable, visible: CGRect) -> Int? {
        let clip = table.viewport.intersection(visible)
        guard contains(point, table: table, visible: visible) else { return nil }
        let x = min(max(clip.minX, point.x), clip.maxX) - table.viewport.minX + table.offset
        let y = min(max(clip.minY, point.y), clip.maxY) - table.viewport.minY
        let marks = axis == .row ? table.layout.rowTop : table.layout.columnLeft
        let coordinate = axis == .row ? y : x
        // Search just the moving axis. A tall table can contain thousands of rows.
        var lower = axis == .row ? 1 : 0
        var upper = marks.count - 1
        while upper - lower > 1 {
            let middle = (upper + lower) / 2
            if marks[middle] <= coordinate { lower = middle } else { upper = middle }
        }
        return lower == origin ? nil : lower
    }

    func show(in view: NativeTextView, table: RenderedTable, point: CGPoint) {
        let clip = table.viewport.intersection(view.visibleRect)
        guard !clip.isEmpty else { preview.removeFromSuperview(); return }
        let positions = axis == .row ? table.layout.rowTop : table.layout.columnLeft
        let offset = axis == .row ? table.viewport.minY - clip.minY : table.viewport.minX - clip.minX - table.offset
        func band(_ start: CGFloat, _ length: CGFloat) -> CGRect {
            if axis == .row { return CGRect(x: 0, y: start, width: clip.width, height: length) }
            return CGRect(x: start, y: 0, width: length, height: clip.height)
        }
        let source = band(offset + positions[origin], positions[origin + 1] - positions[origin])
        let marker = destination(at: point, table: table, visible: clip).map { end in
            let index = end > origin ? end + 1 : end
            let limit = axis == .row ? clip.height : clip.width
            return band(max(0, min(limit - 3, offset + positions[index] - 1.5)), 3)
        }
        if preview.superview == nil { view.addSubview(preview) }
        preview.update(clip: clip, source: source, marker: marker)
    }
}

/// A clipped overlay, independent of the text layout and of the undo stack.
final class TableMovePreview: NSView {
    private var source = CGRect.zero
    private(set) var marker: CGRect?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func update(clip: CGRect, source: CGRect, marker: CGRect?) {
        guard frame != clip || self.source != source || self.marker != marker else { return }
        frame = clip
        self.source = source
        self.marker = marker
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let color = NSColor.controlAccentColor
        color.withAlphaComponent(0.14).setFill()
        let area = source.intersection(bounds)
        if !area.isEmpty { area.fill() }
        if let marker {
            color.setFill()
            NSBezierPath(roundedRect: marker, xRadius: 1.5, yRadius: 1.5).fill()
        }
    }
}

private extension RenderedTable {
    func moveAxis(at point: CGPoint) -> TableMoveAxis? {
        if layout.columnCount > 1, point.y < viewport.minY + 5 { return .column }
        if layout.rowCount > 2, point.x < viewport.minX + 7, point.y >= viewport.minY + layout.rowTop[1] { return .row }
        return nil
    }

    func actionTarget(for cell: RenderedTableCell) -> TableCommandTarget? {
        guard cell.tableRange == range, cell.sourceID == sourceID,
              cell.row < layout.rowCount, cell.column < layout.columnCount else { return nil }
        return TableCommandTarget(range: range, row: cell.row, column: cell.column,
                                  rowCount: layout.rowCount, columnCount: layout.columnCount)
    }
}

extension NativeTextView {
    private var tableActions: (any MarkdownTableActions)? {
        guard configuration.editsTableCells, isEditable, !configuration.rawSourceMode,
              !hasMarkedText(), tableCellEditor?.publishing != true else { return nil }
        return window?.windowController as? any MarkdownTableActions
    }

    func isOverTableEdge(_ event: NSEvent) -> Bool {
        guard configuration.editsTableCells, isEditable, !configuration.rawSourceMode,
              (delegate as? NativeTextViewCoordinator)?.cachedParsedDocument?.classified.table.isEmpty == false,
              event.modifierFlags.intersection([.command, .option, .shift, .control]).isEmpty,
              window?.windowController is any MarkdownTableActions, !hasMarkedText() else { return false }
        let point = convert(event.locationInWindow, from: nil)
        return renderedTable(at: point)?.moveAxis(at: point) != nil
    }

    func menuForTableCell(_ cell: RenderedTableCell) -> NSMenu? {
        guard let host = tableActions, let table = renderedTable(at: cell.tableRange.location),
              let target = table.actionTarget(for: cell) else { return nil }
        return host.tableMenu(for: target, in: self)
    }

    func beginTableEdgeMove(at point: CGPoint, cell: RenderedTableCell, table: RenderedTable, source: String) -> Bool {
        guard let axis = table.moveAxis(at: point), let host = tableActions, let target = table.actionTarget(for: cell),
              let drop = host.beginTableMove(from: target, axis: axis, in: self) else { return false }
        cancelTableTextPointer()
        endTableCellEditing()
        guard window?.makeFirstResponder(self) == true else { return true }
        tableTextSelection = nil
        tableEdgeMove = TableEdgeMove(target: target, axis: axis, point: point, source: source,
                                      sourceID: table.sourceID, view: self, drop: drop)
        return true
    }

    private func liveTable(for move: TableEdgeMove) -> RenderedTable? {
        guard window?.firstResponder === self, tableActions != nil,
              let table = renderedTable(at: move.target.range.location), table.range == move.target.range,
              table.sourceID == move.sourceID, table.layout.rowCount == move.target.rowCount,
              table.layout.columnCount == move.target.columnCount else { return nil }
        return table
    }

    func updateTableMove(_ move: TableEdgeMove, at point: CGPoint) {
        guard let table = liveTable(for: move) else { cancelTableTextPointer(); return }
        move.show(in: self, table: table, point: point)
    }

    func finishTableMove(_ move: TableEdgeMove, at point: CGPoint) {
        cancelTableTextPointer()
        guard let table = liveTable(for: move), NSMaxRange(table.range) <= (string as NSString).length,
              NativeTextViewCoordinator.sameSource((string as NSString).substring(with: table.range), move.snapshot)
        else { return }
        if !move.dragging {
            _ = beginTableCellEditing(at: move.point)
        } else if let end = move.destination(at: point, table: table, visible: visibleRect) {
            move.drop(end)
        }
    }
}
