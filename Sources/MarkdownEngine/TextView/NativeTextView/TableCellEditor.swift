import AppKit

/// A single undo group can replace several cells and change text before
/// the table. Follow actual storage edits only until that group finishes.
/// The new lengths come from TextKit in UTF-16, including multi-unit text.
final class RestoredTables: NSObject {
    var starts = IndexSet()

    init(storage: NSTextStorage) {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(edited(_:)),
                                               name: NSTextStorage.didProcessEditingNotification, object: storage)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func edited(_ note: Notification) {
        guard let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters),
              storage.changeInLength != 0, storage.editedRange.location != NSNotFound else { return }
        let previousEnd = NSMaxRange(storage.editedRange) - storage.changeInLength
        starts.shift(startingAt: previousEnd, by: storage.changeInLength)
    }
}

/// One transient editor; the document's text view remains the source and undo owner.
final class TableCellEditor: NSTextView, NSTextViewDelegate {
    weak var owner: NativeTextView?
    var cell: RenderedTableCell
    let initialTable: String
    // TextKit includes the paragraph ending. A table token excludes CR/LF.
    // Normalize once while the field is active, even for a bridged NSString.
    private(set) lazy var initialTableToken: String = {
        let text = initialTable as NSString
        var end = text.length
        if end > 0, text.character(at: end - 1) == 10 { end -= 1 }
        if end > 0, text.character(at: end - 1) == 13 { end -= 1 }
        return MarkdownStyler.tableSource(in: text, range: NSRange(location: 0, length: end))
    }()
    var lastTable: String
    var lastInput: String
    let source: TableCellSource
    var replacementRange: NSRange
    var publishing = false
    // Present only during a one-paragraph cell replacement, never during
    // cancel, undo or a notification at the end of composition.
    var publishingRow: NSRange?
    private var changeObserver: NSObjectProtocol?

    init(owner: NativeTextView, cell: RenderedTableCell, table: String, source: TableCellSource) {
        self.owner = owner
        self.cell = cell
        initialTable = table
        lastTable = table
        lastInput = source.text
        self.source = source
        replacementRange = NSRange(location: cell.tableRange.location + source.range.location, length: source.range.length)
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: cell.rect.width, height: .greatestFiniteMagnitude))
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        super.init(frame: CGRect(origin: .zero, size: cell.rect.size), textContainer: container)
        isRichText = false
        allowsUndo = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        font = owner.baseFont
        textColor = owner.configuration.theme.bodyText
        backgroundColor = .textBackgroundColor
        textContainerInset = NSSize(width: 6, height: 6)
        container.widthTracksTextView = true
        string = source.text
        delegate = self
        setAccessibilityLabel("Table cell, row \(cell.row + 1), column \(cell.column + 1)")
        toolTip = "Edit cell Markdown. Changes update the document immediately. Tab and Shift-Tab move between cells. Return finishes. Escape restores this cell."
        changeObserver = NotificationCenter.default.addObserver(forName: NSText.didChangeNotification, object: owner, queue: .main) { [weak self] _ in
            guard let self, !self.publishing else { return }
            self.owner?.endTableCellEditing()
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let changeObserver { NotificationCenter.default.removeObserver(changeObserver) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let standard = super.menu(for: event)
        guard let commands = owner?.menuForTableCell(cell) else { return standard }
        guard let menu = standard?.copy() as? NSMenu else { return commands }
        menu.addItem(.separator())
        menu.addItem(withTitle: commands.title, action: nil, keyEquivalent: "").submenu = commands
        return menu
    }

    func textDidChange(_ notification: Notification) {
        guard !publishing, !hasMarkedText(), let owner else { return }
        if !owner.publishTableCell(self, text: string) { owner.endTableCellEditing() }
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        if !publishing, let owner {
            _ = owner.publishTableCell(self, text: string)
            if wasMarked {
                publishing = true
                NotificationCenter.default.post(name: NSText.didChangeNotification, object: owner)
                publishing = false
            }
        }
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(insertTab(_:)) || commandSelector == #selector(insertBacktab(_:)) {
            owner?.moveFromTableCell(self, backwards: commandSelector == #selector(insertBacktab(_:)))
            return true
        }
        if commandSelector == #selector(insertNewline(_:)) {
            owner?.endTableCellEditing()
            return true
        }
        if commandSelector == #selector(cancelOperation(_:)) {
            if let owner { _ = owner.restoreTableCell(self); owner.endTableCellEditing() }
            return true
        }
        return false
    }

    @objc func undo(_ sender: Any?) {
        guard let owner else { return }
        owner.endTableCellEditing()
        owner.undoManager?.undo()
    }

    @objc func redo(_ sender: Any?) {
        guard let owner else { return }
        owner.endTableCellEditing()
        owner.undoManager?.redo()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(undo(_:)) { return owner?.undoManager?.canUndo ?? false }
        if item.action == #selector(redo(_:)) { return owner?.undoManager?.canRedo ?? false }
        return super.validateUserInterfaceItem(item)
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { owner?.endTableCellEditing(restoreFocus: false) }
        return resigned
    }
}

extension NativeTextView {
    override func keyDown(with event: NSEvent) {
        if tablePointer != nil || tableEdgeMove != nil {
            cancelTableTextPointer()
            if event.keyCode == 53 { return }
        }
        if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           beginTableCellEditingForSelection(), let field = tableCellEditor {
            moveFromTableCell(field, backwards: event.modifierFlags.contains(.shift))
            return
        }
        let deletesBackward = event.keyCode == 51 || event.characters == "\u{7f}" || event.characters == "\u{8}"
        let deletesForward = event.keyCode == 117 || event.characters == "\u{f728}"
        if (deletesBackward || deletesForward),
           beginTableCellEditingForSelection(includingEnd: deletesBackward), let field = tableCellEditor {
            field.keyDown(with: event)
            return
        }
        let entersText = event.characters?.unicodeScalars.contains {
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        } ?? false
        if entersText, event.modifierFlags.intersection([.command, .control]).isEmpty,
           beginTableCellEditingForSelection(), let field = tableCellEditor {
            field.keyDown(with: event)
            return
        }
        super.keyDown(with: event)
    }

    /// With collapsed rows TextKit otherwise jumps from the end of the last
    /// cell to the header. Let its own keyboard navigation see the source
    /// paragraphs while it resolves a movement, including extended selections.
    override func doCommand(by selector: Selector) {
        guard configuration.editsTableCells, !configuration.rawSourceMode,
              let coordinator = delegate as? NativeTextViewCoordinator,
              let layout = coordinator.layoutDelegate,
              let tables = coordinator.cachedParsedDocument?.classified.table, !tables.isEmpty,
              NSStringFromSelector(selector).hasPrefix("move"),
              let scope = tableNavigationScope(in: tables) else {
            super.doCommand(by: selector)
            return
        }
        let previous = layout.tableNavigationRange
        layout.tableNavigationRange = scope
        defer { layout.tableNavigationRange = previous }
        super.doCommand(by: selector)
    }

    private func tableNavigationScope(in tables: [MarkdownStyler.IndexedToken]) -> NSRange? {
        let selection = selectedRange()
        guard selection.location != NSNotFound else { return nil }
        // Include the adjacent line break, including CRLF at a table boundary.
        let nearby = MarkdownStyler.scopedSlice(
            tables, lo: max(0, selection.location - 2), hi: NSMaxRange(selection) + 2
        )
        guard let first = nearby.first, let last = nearby.last else { return nil }
        return NSUnionRange(first.token.range, last.token.range)
    }

    /// Keyboard input at the document caret enters that cell instead of editing hidden delimiters.
    func beginTableCellEditingForSelection(includingEnd: Bool = false) -> Bool {
        let selection = selectedRange()
        guard let target = selectedTableCell(includingEnd: includingEnd) else { return false }
        let local = selection.location - target.table.range.location
        guard focusTableCell(in: target.table, row: target.row, column: target.column), let field = tableCellEditor else { return false }
        let start = min(max(0, local - target.source.range.location), (field.string as NSString).length)
        field.setSelectedRange(NSRange(location: start, length: selection.length))
        return true
    }

    func selectedTableCell(includingEnd: Bool) -> (table: RenderedTable, row: Int, column: Int, source: TableCellSource)? {
        let selection = selectedRange()
        guard configuration.editsTableCells, !configuration.rawSourceMode,
              selection.location != NSNotFound,
              let coordinator = delegate as? NativeTextViewCoordinator,
              let parsed = coordinator.cachedParsedDocument else { return nil }
        let nearby = MarkdownStyler.scopedSlice(parsed.classified.table, lo: max(0, selection.location - 1), hi: selection.location + 1)
        guard let token = nearby.first(where: {
            selection.location >= $0.1.range.location &&
                (selection.location < NSMaxRange($0.1.range) || (includingEnd && selection.location == NSMaxRange($0.1.range)))
        })?.1, let table = renderedTable(at: token.range.location) else { return nil }
        guard NSMaxRange(table.range) <= (string as NSString).length else { return nil }
        let text = (string as NSString).substring(with: table.range)
        var closest: (row: Int, column: Int, source: TableCellSource, distance: Int)?
        let local = selection.location - table.range.location
        let ns = text as NSString
        var lineStart = 0
        ns.getLineStart(&lineStart, end: nil, contentsEnd: nil, for: NSRange(location: min(local, max(0, ns.length - 1)), length: 0))
        let line = ns.substring(to: lineStart).components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.count
        let row = max(0, line - 1)
        guard let sourceRow = TableSourceRow.rows(in: text, only: row).first else { return nil }
        for column in 0..<table.layout.columnCount {
            guard let source = sourceRow.cell(column) else { continue }
            if selection.length > 0 && (local < source.range.location || local + selection.length > NSMaxRange(source.range)) {
                continue
            }
            let distance = max(source.range.location - local, local - NSMaxRange(source.range), 0)
            if distance < (closest?.distance ?? .max) { closest = (row, column, source, distance) }
        }
        guard let target = closest else { return nil }
        return (table, target.row, target.column, target.source)
    }

    /// Tab moves across cells. At the final cell the host may append a row.
    /// Shift-Tab at the start always leaves the table.
    func moveFromTableCell(_ field: TableCellEditor, backwards: Bool) {
        guard tableCellEditor === field else { return }
        if field.hasMarkedText() { field.unmarkText() }
        guard tableCellEditor === field, let table = renderedTable(at: field.cell.tableRange.location) else {
            endTableCellEditing()
            return
        }
        let columns = table.layout.columnCount
        let next = field.cell.row * columns + field.cell.column + (backwards ? -1 : 1)
        if next >= 0, next < columns * table.layout.rowCount,
           focusTableCell(in: table, row: next / columns, column: next % columns) {
            if let editor = tableCellEditor?.enclosingScrollView { scrollToVisible(editor.frame) }
            return
        }
        if !backwards, next == columns * table.layout.rowCount,
           let actions = window?.windowController as? any MarkdownTableActions,
           let target = tableCommandTarget,
           actions.handleTabAtEnd(of: target, in: self) { return }
        endTableCellEditing()
        let boundary = backwards ? table.range.location : NSMaxRange(table.range)
        setSelectedRange(NSRange(location: boundary, length: 0))
    }

    func focusTableCell(in table: RenderedTable, row: Int, column: Int) -> Bool {
        guard (0..<table.layout.columnCount).contains(column) else { return false }
        if let id = table.sourceID {
            let left = table.layout.columnLeft[column]
            let right = table.layout.columnLeft[column + 1]
            if left < table.offset || right > table.offset + table.viewport.width {
                tableHorizontalScrollOffsets[id] = min(max(0, table.layout.size.width - table.viewport.width), left)
                invalidateFragmentSurface(in: table.viewport)
            }
        }
        guard let cell = renderedTable(at: table.range.location)?.cell(row: row, column: column) else { return false }
        return beginTableCellEditing(at: CGPoint(x: cell.rect.midX, y: cell.rect.midY))
    }

    func renderedTable(at offset: Int) -> RenderedTable? {
        guard let manager = textLayoutManager, let content = manager.textContentManager,
              let location = content.location(manager.documentRange.location, offsetBy: offset),
              let fragment = manager.textLayoutFragment(for: location) as? MarkdownTextLayoutFragment else { return nil }
        let origin = fragment.layoutFragmentFrame.origin
        return fragment.renderedTables(at: CGPoint(x: origin.x + textContainerOrigin.x, y: origin.y + textContainerOrigin.y))
            .first { $0.range.location == offset }
    }

    func tableCell(at point: CGPoint) -> RenderedTableCell? {
        renderedTable(at: point)?.cell(at: point)
    }

    func renderedTable(at point: CGPoint) -> RenderedTable? {
        guard let manager = textLayoutManager else { return nil }
        let x = min(max(0, point.x - textContainerOrigin.x), max(0, (textContainer?.size.width ?? 1) - 1))
        guard let fragment = manager.textLayoutFragment(for: CGPoint(x: x, y: point.y - textContainerOrigin.y)) as? MarkdownTextLayoutFragment else { return nil }
        let origin = fragment.layoutFragmentFrame.origin
        return fragment.renderedTables(at: CGPoint(x: origin.x + textContainerOrigin.x, y: origin.y + textContainerOrigin.y))
            .first { $0.viewport.contains(point) }
    }

    func beginTableCellEditing(at point: CGPoint) -> Bool {
        guard configuration.editsTableCells, isEditable, !configuration.rawSourceMode,
              let cell = tableCell(at: point), NSMaxRange(cell.tableRange) <= (string as NSString).length else { return false }
        endTableCellEditing(restoreFocus: false)
        tableTextSelection = nil
        let table = (string as NSString).substring(with: cell.tableRange)
        guard let source = TableCellSource.cell(in: table, row: cell.row, column: cell.column) else { return false }
        let field = TableCellEditor(owner: self, cell: cell, table: table, source: source)
        let scroll = NSScrollView(frame: cell.rect)
        scroll.borderType = .bezelBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = field
        field.isVerticallyResizable = true
        field.autoresizingMask = [.width]
        tableCellEditor = field
        addSubview(scroll)
        positionTableCellEditor(field)
        window?.makeFirstResponder(field)
        field.setSelectedRange(NSRange(location: 0, length: (field.string as NSString).length))
        return true
    }

    func endTableCellEditing(restoreFocus: Bool = true) {
        guard let field = tableCellEditor else { return }
        if field.hasMarkedText() { field.unmarkText() }
        tableCellEditor = nil
        field.owner = nil
        if restoreFocus, window?.firstResponder === field { window?.makeFirstResponder(self) }
        field.enclosingScrollView?.removeFromSuperview()
    }

    private func positionTableCellEditor(_ field: TableCellEditor) {
        guard let scroll = field.enclosingScrollView else { return }
        var available = field.cell.viewport
        var y = field.cell.rect.minY
        if window?.windowController is any MarkdownTableActions {
            // Leave both grips reachable even while this cell is being edited.
            available.origin.x += 7
            available.size.width = max(1, available.width - 7)
            if field.cell.row == 0 { y = max(y, available.minY + 5) }
        }
        let width = min(max(160, field.cell.rect.width), available.width)
        let x = max(available.minX, min(field.cell.rect.minX, available.maxX - width))
        // A rendered row can be taller than the document viewport. Cap
        // only the editor's clip area. Keep the text itself scrollable.
        let visible = visibleRect
        let overlap = field.cell.rect.intersection(visible)
        let height = max(64, overlap.isEmpty ? min(field.cell.rect.height, visible.height)
                                           : overlap.maxY - max(y, overlap.minY))
        if !overlap.isEmpty {
            // Cover the entire visible cell so its rendered contents do
            // not reappear beneath a different part of the editor text.
            y = max(visible.minY, min(y, visible.maxY - height))
        }
        scroll.frame = CGRect(x: x, y: y, width: width, height: height)
        field.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        field.setFrameSize(CGSize(width: scroll.contentSize.width, height: max(scroll.contentSize.height, field.frame.height)))
    }

    @discardableResult
    func publishTableCell(_ field: TableCellEditor, text: String) -> Bool {
        guard tableCellEditor === field, NSMaxRange(field.cell.tableRange) <= (string as NSString).length else { return false }
        let current = (string as NSString).substring(with: field.cell.tableRange)
        guard NativeTextViewCoordinator.sameSource(current, field.lastTable) else { return false }
        guard !NativeTextViewCoordinator.sameSource(text, field.lastInput) else { return true }
        let replacement = field.source.replacement(for: text)
        let range = field.replacementRange
        if !NativeTextViewCoordinator.sameSource((string as NSString).substring(with: range), replacement) {
            guard replaceTableCellSource(field, range: range, replacement: replacement) else { return false }
        }
        field.lastInput = text
        field.replacementRange.length = (replacement as NSString).length
        return true
    }

    @discardableResult
    func restoreTableCell(_ field: TableCellEditor) -> Bool {
        if field.hasMarkedText() { field.unmarkText() }
        guard tableCellEditor === field, NSMaxRange(field.cell.tableRange) <= (string as NSString).length,
              NativeTextViewCoordinator.sameSource((string as NSString).substring(with: field.cell.tableRange), field.lastTable) else { return false }
        if NativeTextViewCoordinator.sameSource(field.lastTable, field.initialTable) { return true }
        return replaceTableCellSource(field, range: field.cell.tableRange, replacement: field.initialTable)
    }

    private func registerCellRestoration(at anchor: Int, restoring id: Int?, opposite: Int?, offset: CGFloat) {
        guard allowsUndo else { return }
        undoManager?.registerUndo(withTarget: self) { view in
            if let storage = view.textStorage {
                if view.tablesRestoredByUndo == nil { view.tablesRestoredByUndo = RestoredTables(storage: storage) }
                view.tablesRestoredByUndo?.starts.insert(anchor)
            }
            if let id { view.tableHorizontalScrollOffsets[id] = offset }
            view.registerCellRestoration(at: anchor, restoring: opposite, opposite: id, offset: offset)
        }
    }

    private func replaceTableCellSource(_ field: TableCellEditor, range: NSRange, replacement: String) -> Bool {
        guard let storage = textStorage, let coordinator = delegate as? NativeTextViewCoordinator else { return false }
        field.publishing = true
        let wasProgrammatic = coordinator.isProgrammaticEdit
        coordinator.isProgrammaticEdit = true
        defer { coordinator.isProgrammaticEdit = wasProgrammatic; field.publishing = false }
        let oldOffset = field.cell.sourceID.flatMap { tableHorizontalScrollOffsets[$0] } ?? 0
        guard shouldChangeText(in: range, replacementString: replacement) else { return false }
        let oldRow = (storage.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
        storage.replaceCharacters(in: range, with: replacement)
        let delta = (replacement as NSString).length - range.length
        let newLength = field.cell.tableRange.length + delta
        if range == field.replacementRange, range.upperBound <= oldRow.upperBound {
            let row = (storage.string as NSString).paragraphRange(for: NSRange(location: range.location, length: 0))
            if row.location == oldRow.location, row.length == oldRow.length + delta { field.publishingRow = row }
        }
        defer { field.publishingRow = nil }
        let newRange = NSRange(location: field.cell.tableRange.location, length: newLength)
        // Keep the document caret outside the table; only the cell field owns input here.
        setSelectedRange(NSRange(location: min(NSMaxRange(newRange), storage.length), length: 0))
        didChangeText()
        // A nonempty replacement intersects the table and textDidChange
        // already restyled its anchor. Deletion has an empty intersection.
        if replacement.isEmpty { coordinator.restyleParagraphs([newRange], in: self) }
        ensureLayout(forCharacterRange: NSRange(location: newRange.location, length: 1))
        guard var table = renderedTable(at: newRange.location) else { return false }
        if let id = table.sourceID {
            tableHorizontalScrollOffsets[id] = oldOffset
            if let refreshed = renderedTable(at: newRange.location) { table = refreshed }
        }
        guard let cell = table.cell(row: field.cell.row, column: field.cell.column) else { return false }
        registerCellRestoration(at: cell.tableRange.location, restoring: field.cell.sourceID,
                                opposite: cell.sourceID, offset: oldOffset)
        undoManager?.setActionName("Edit Table Cell")
        field.cell = cell
        field.lastTable = (storage.string as NSString).substring(with: cell.tableRange)
        positionTableCellEditor(field)
        invalidateFragmentSurface(in: table.viewport)
        return true
    }
}
