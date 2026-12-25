import AppKit

/// Snapshot of the focused cell. The range is in the host's displayed
/// UTF-16 string. Row zero is always the header, never the separator.
public struct TableCommandTarget: Equatable, Sendable {
    public let range: NSRange
    public let row: Int
    public let column: Int
    public let rowCount: Int
    public let columnCount: Int
}

/// Host menu validation is read-only. End the cell editor only once the
/// host has validated the edit, then reopen it at the destination cell.
@MainActor public protocol MarkdownTableEditing: AnyObject {
    var tableCommandTarget: TableCommandTarget? { get }
    func endTableCommandEditing()
    func openTableCell(at start: Int, row: Int, column: Int) -> Bool
}

extension NativeTextView: MarkdownTableEditing {
    public var tableCommandTarget: TableCommandTarget? {
        guard configuration.editsTableCells, isEditable, !configuration.rawSourceMode, !hasMarkedText(),
              let responder = window?.firstResponder else { return nil }
        let table: RenderedTable
        let row: Int
        let column: Int
        if let field = tableCellEditor {
            guard responder === field, !field.publishing, !field.hasMarkedText(),
                  let active = renderedTable(at: field.cell.tableRange.location), active.range == field.cell.tableRange else { return nil }
            (table, row, column) = (active, field.cell.row, field.cell.column)
        } else {
            guard responder === self, let selection = selectedTableCell(includingEnd: false) else { return nil }
            (table, row, column) = (selection.table, selection.row, selection.column)
        }
        guard row < table.layout.rowCount, column < table.layout.columnCount else { return nil }
        return TableCommandTarget(range: table.range, row: row, column: column,
                                  rowCount: table.layout.rowCount, columnCount: table.layout.columnCount)
    }

    public func endTableCommandEditing() {
        guard tableCellEditor?.hasMarkedText() != true else { return }
        endTableCellEditing()
    }

    public func openTableCell(at start: Int, row: Int, column: Int) -> Bool {
        guard start >= 0, start < (string as NSString).length, window?.firstResponder === self,
              isEditable, configuration.editsTableCells, !configuration.rawSourceMode, !hasMarkedText(),
              let table = renderedTable(at: start), (0..<table.layout.rowCount).contains(row),
              focusTableCell(in: table, row: row, column: column) else { return false }
        if let editor = tableCellEditor?.enclosingScrollView { scrollToVisible(editor.frame) }
        return true
    }
}
