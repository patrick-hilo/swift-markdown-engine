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

/// The dimension being reordered by a gesture at a rendered table edge.
public enum TableMoveAxis: Sendable {
    case row, column
}

/// An editor host may supply these actions from its window controller. The
/// host owns the source (including hidden data) and performs one undoable edit.
/// A nil handler keeps the standard text selection behaviour at that edge.
@MainActor public protocol MarkdownTableActions: AnyObject {
    /// Handle forward Tab in the final cell, returning true when consumed.
    /// The host may defer the command until the current cell edit has settled.
    func handleTabAtEnd(of target: TableCommandTarget, in view: NSTextView) -> Bool
    /// Provide commands for the clicked cell without changing the selection.
    func tableMenu(for target: TableCommandTarget, in view: NSTextView) -> NSMenu?
    /// Capture the current document revision. The closure receives the
    /// final index once on drop. Row zero is always the fixed header.
    func beginTableMove(from target: TableCommandTarget, axis: TableMoveAxis,
                        in view: NSTextView) -> (@MainActor (_ destination: Int) -> Void)?
}

public extension MarkdownTableActions {
    /// By default, Tab leaves the table after the last cell.
    func handleTabAtEnd(of target: TableCommandTarget, in view: NSTextView) -> Bool { false }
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
