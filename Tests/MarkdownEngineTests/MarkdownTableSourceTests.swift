import MarkdownEngine
import Testing

struct MarkdownTableSourceTests {
    @Test func recognizesEditBoundaries() {
        for row in ["a | b", "| `a|b` | 3 |", "| ``a|`b`` | 3 |", " 📝\\|abc | b ", "| | |"] {
            #expect(MarkdownTableSource.columnCount(inRow: row) == 2, "\(row)")
        }
        #expect(MarkdownTableSource.columnCount(inRow: "| `a|b | 3 |") == 3)
        #expect(MarkdownTableSource.columnCount(inRow: "| a\\\\|b | 3 |") == 3)
    }

    @Test func encodesCellValuesWithoutAddingRowsOrColumns() {
        let encoded = MarkdownTableSource.encodedCellText("🦊|beta\r\ngamma\rdelta\nepsilon|\\|\\")
        #expect(encoded == "🦊\\|beta<br>gamma<br>delta<br>epsilon\\|\\|\\\\")
        #expect(MarkdownTableSource.columnCount(inRow: "|\(encoded)|3|") == 2)
        #expect(MarkdownTableSource.encodedCellText(encoded) == encoded)
        #expect(MarkdownTableSource.encodedCellText("") == "")
    }
}
