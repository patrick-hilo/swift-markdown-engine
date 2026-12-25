import Foundation

/// Shared with host editing commands. A pipe in replacement text is part
/// of the cell value. A pasted newline must not create another table row.
public enum MarkdownTableSource {
    public static func encodedCellText(_ text: String) -> String {
        TableCellSource.encode(text)
    }

    /// Editing delimiters or inline code can expose or hide a later pipe.
    /// Keep a damaged edit from changing the number of cells.
    public static func columnCount(inRow row: String) -> Int {
        TableSourceRow(row).columnCount
    }
}
