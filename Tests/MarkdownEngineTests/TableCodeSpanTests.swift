import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Table cell boundaries shared by reading and editing")
@MainActor
struct TableCodeSpanTests {
    @Test(arguments: [
        ("`a|b`", "`a|b`"),
        ("🙌 `a|b`", "🙌 `a|b`"),
        ("`a\\|b`", "`a|b`"),
        ("``a`|b``", "``a`|b``"),
        ("`left|right` and `c|d`", "`left|right` and `c|d`"),
        ("x\\|y", "x|y")
    ])
    func keepsAdjacentValue(_ entry: (String, String)) throws {
        let (raw, rendered) = entry
        let text = "| A | B |\r\n|---|---|\r\n| \(raw) | 3 |\r\n"
        let parsed = try #require(MarkdownStyler.parseTableSource(text))
        #expect(parsed.rows == [[rendered, "3"]])
        let first = try #require(TableCellSource.cell(in: text, row: 1, column: 0))
        let second = try #require(TableCellSource.cell(in: text, row: 1, column: 1))
        #expect(first.text == raw)
        #expect(second.text == "3")
        #expect((text as NSString).replacingCharacters(in: second.range, with: second.replacement(for: "9")) ==
            text.replacingOccurrences(of: "| 3 |", with: "| 9 |"))
    }

    @Test func unclosedAndEscapedTicksDoNotConsumeLaterCells() throws {
        for left in ["`open", "\\`literal", "``abc`", "extra\\\\"] {
            let text = "| A | B |\n|---|---|\n| \(left) | 3 |"
            let parsed = try #require(MarkdownStyler.parseTableSource(text))
            #expect(parsed.rows == [[left, "3"]])
            let second = try #require(TableCellSource.cell(in: text, row: 1, column: 1))
            #expect(second.text == "3")
        }
    }

    @Test func headerAndUnpaddedBodyHaveSameBoundaries() throws {
        let text = "|`a|b`|Value|\n|---|---:|\n|`x|y`|3|"
        let parsed = try #require(MarkdownStyler.parseTableSource(text))
        #expect(parsed.header == ["`a|b`", "Value"])
        #expect(parsed.rows == [["`x|y`", "3"]])
    }
}
