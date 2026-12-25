import Foundation

/// Shared with host editing commands. A pipe in replacement text is part
/// of the cell value. A pasted newline must not create another table row.
public enum MarkdownTableSource {
    public static func encodedCellText(_ text: String) -> String {
        TableCellSource.encode(text)
    }

    /// Raw UTF-16 cell ranges retain spaces and every source character.
    /// The pipes that separate cells are outside these ranges.
    public static func cellRanges(inRow row: String) -> [NSRange] {
        TableSourceRow(row).rawCells
    }

    /// Editing delimiters or inline code can expose or hide a later pipe.
    /// Keep a damaged edit from changing the number of cells.
    public static func columnCount(inRow row: String) -> Int {
        TableSourceRow(row).columnCount
    }

    /// A replacement can empty an edge cell, exposing a separator as a
    /// leading or trailing border. Supply only the missing syntax. Reject a
    /// change to the column structure (for example a new inline code pair).
    public static func replacementBorders(before: String, after: String) -> (prefix: String, suffix: String)? {
        let old = TableSourceRow(before)
        let bare = after.trimmingCharacters(in: .whitespaces)
        var prefix = "", suffix = ""
        if !old.hasOpeningPipe, bare.hasPrefix("|") || BlockParser.startsOtherBlock(bare) {
            prefix = after.first?.isWhitespace == true ? "|" : "| "
        }
        let proposed = prefix + after
        if !old.hasClosingPipe && TableSourceRow(proposed).hasClosingPipe {
            suffix = after.last?.isWhitespace == true ? "|" : " |"
        }
        let row = proposed + suffix
        guard row.trimmingCharacters(in: .whitespaces) != "||",
              old.columnCount == TableSourceRow(row).columnCount else { return nil }
        return (prefix, suffix)
    }
}
