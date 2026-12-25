import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Tables with optional outer delimiters")
@MainActor
struct OptionalTablePipeTests {
    private let header = "Name | Count"
    private let rule = ":--- | ---:"

    @Test func headerDelimiterAndRowsChooseBordersIndependently() throws {
        for h in ["Name | Count", "|Name | Count|", "|Name | Count", "Name | Count|"] {
            for s in [":--- | ---:", "|:--- | ---:|", "|:--- | ---:", ":--- | ---:|"] {
                for eol in ["\n", "\r\n"] {
                    let lead = "Intro 📄" + eol
                    let body = [h, s, "A\\|B | 23", "| Ana | 4", "Ada | 8 |", "| Eve | 9 |"].joined(separator: eol)
                    let text = lead + body + eol + "Tail"
                    let blocks = BlockParser.parse(text)
                    try #require(blocks.map(\.kind) == [.paragraph, .table, .paragraph], "\(h), \(s)")
                    let tables = MarkdownTokenizer.parseTokensViaAST(in: text).filter { $0.kind == .table }
                    try #require(tables.count == 1)
                    #expect(tables[0].range == NSRange(location: (lead as NSString).length, length: (body as NSString).length))
                    let model = try #require(MarkdownStyler.parseTableSource(body))
                    #expect(model.header == ["Name", "Count"])
                    #expect(model.rows == [["A|B", "23"], ["Ana", "4"], ["Ada", "8"], ["Eve", "9"]])
                    let html = MarkdownHTMLRenderer.html(from: text, formattedTables: true)
                    #expect(html.contains("<table"))
                    #expect(html.contains("23</td>"))
                    #expect(MarkdownPlainTextRenderer.text(from: text).contains("Ana\t4"))
                }
            }
        }
    }

    @Test func inlineDelimitersDoNotStartFalseTables() {
        for h in ["No pipe at all", "X\\|Y", "A | B | C", "# Foo | bar", "> A | B", "- A | B", "1. A | B"] {
            let text = h + "\n" + rule + "\nA | 1"
            #expect(!BlockParser.parse(text).contains { $0.kind == .table }, "\(h)")
            #expect(!MarkdownTokenizer.parseTokensViaAST(in: text).contains { $0.kind == .table }, "\(h)")
        }
        for bad in ["---", ": | -", "- | :-:-:", "- | --- | -", "---- | nope"] {
            #expect(!BlockParser.parse(header + "\n" + bad).contains { $0.kind == .table }, "\(bad)")
        }
        #expect(BlockParser.parse("```\nName | Count\n- | -\nJoe | 3\n```").map(\.kind) == [.fencedCode])
    }

    @Test func codeAndEscapesAgreeAcrossCopyAndEditing() throws {
        let text = "`a|b` | C\n--- | ---\n`a|b` | 📰\\|4"
        try #require(BlockParser.parse(text).map(\.kind) == [.table])
        let first = try #require(TableCellSource.cell(in: text, row: 1, column: 0))
        let second = try #require(TableCellSource.cell(in: text, row: 1, column: 1))
        #expect(first.text == "`a|b`")
        #expect(second.text == "📰\\|4")
        #expect(MarkdownPlainTextRenderer.text(from: text) == "a|b\tC\na|b\t📰|4")
        let html = MarkdownHTMLRenderer.html(from: text, formattedTables: true)
        #expect(html.contains("<code>a|b</code>"))
        #expect(html.contains("📰|4</td>"))
    }

    @Test func nextBlockCannotDisappearIntoBody() throws {
        for tail in ["# Left | Right", "> a | b", "- a | b", "1. a | b", "```sh\necho a | sort\n```", "A\\|B", "`x|y`"] {
            let table = header + "\n" + rule + "\n🦊 | 3"
            let text = table + "\n" + tail
            let first = try #require(BlockParser.parse(text).first)
            #expect(first.kind == .table)
            #expect(first.range.length == (table as NSString).length + 1)
            let token = try #require(MarkdownTokenizer.parseTokensViaAST(in: text).first { $0.kind == .table })
            #expect(token.range.length == (table as NSString).length)
        }
    }

    @Test func clearingAndRefillingBareEdgeCellsNeverDropsAColumn() throws {
        let table = header + "\n" + rule + "\nAda | 3"
        for row in 0...1 {
            for column in 0...1 {
                let cell = try #require(TableCellSource.cell(in: table, row: row, column: column))
                for value in ["", "  ", "🔧", "# title", "> note", "```swift", "- item", "1. one", "x|y"] {
                    let next = (table as NSString).replacingCharacters(in: cell.range, with: cell.replacement(for: value))
                    #expect(BlockParser.parse(next).map(\.kind) == [.table], "\(next)")
                    let rows = TableSourceRow.rows(in: next)
                    #expect(rows.map(\.columnCount) == [2, 2], "\(next)")
                    #expect(rows[row].displayCells.last == (column == 1 ? value.trimmingCharacters(in: .whitespaces) :
                                                           (row == 0 ? "Count" : "3")))
                }
            }
        }
    }

    @Test func firstCellClearsAndReopensWithoutLosingItsNeighbour() throws {
        for row in 0...1 {
            for column in 0...1 {
                let initial = "Intro.\n\nName | Count\n:--- | ---:\nAda | 8\n\nTail."
                let h = try TableCellEditorTests.Harness(initial)
                defer { h.close() }
                let index = (initial as NSString).range(of: "Name").location
                guard let table = h.view.renderedTable(at: index) else {
                    Issue.record("The parsed table was not rendered")
                    return
                }
                #expect(table.range.location == index)
                #expect(h.view.focusTableCell(in: table, row: row, column: column))
                let editor = try #require(h.view.tableCellEditor)
                let prior = row == 0 ? ["Name", "Count"] : ["Ada", "8"]
                #expect(editor.string == prior[column])
                editor.selectAll(nil)
                editor.deleteBackward(nil)
                try #require(h.view.tableCellEditor === editor)
                #expect(editor.string == "")
                let cleared = try #require(h.view.renderedTable(at: index))
                #expect(cleared.layout.columnCount == 2)
                #expect(cleared.layout.cellText(row: row, column: 1 - column)?.string == prior[1 - column])
                editor.insertText("Öl", replacementRange: NSRange(location: 0, length: 0))
                #expect(h.view.string == initial.replacingOccurrences(of: prior[column], with: "Öl"))
                #expect(h.view.tableCellEditor === editor)
                #expect(h.view.restoreTableCell(editor))
                #expect(h.view.string.utf8.elementsEqual(initial.utf8))
            }
        }
    }

    @Test func addingAndRemovingDelimitersKeepsTheIncrementalPassInSync() {
        let middle = [
            "Name | Count\n:--- | ---:\nAda | 3", "Name | Count\n:--- | -x-:\nAda | 3",
            "Name | Count\n:--- | ---:\nAda | 3", "Name \\| Count\n:--- | ---:\nAda | 3",
            "Name | Count\n:--- | ---:\nAda | 3", "Name | Count\n:--- | ---:\n# Ada | 3"
        ]
        for sequence in [middle, Array(middle.reversed())] {
            for section in sequence {
                let text = "# A\nFirst line.\n" + section + "\n# B\n\nText | prose\n\n|Later|\n|---|\n|value|"
                let blocks = BlockParser.computeBlocks(text)
                #expect(BlockParser.parse(text) == blocks)
                let tokens = MarkdownTokenizer.parseTokensViaAST(in: text).filter { $0.kind == .table }
                let expected = blocks.filter { $0.kind == .table }.map {
                    let end = NSMaxRange($0.range)
                    let ending = (text as NSString).character(at: end - 1) == 10 ? 1 : 0
                    return NSRange(location: $0.range.location, length: $0.range.length - ending)
                }
                #expect(tokens.map(\.range) == expected, "\(section)")
            }
        }
    }

    @Test func replacingContentRestoresJustTheRequiredBorders() {
        for (start, replacement, expected) in [
            ("A | B", " | B", "| | B"),
            ("A | B", "A | ", "A | |"),
            ("A|B", "|", "| | |"),
            ("A|B", "> note|3", "| > note|3"),
            ("A|B", "A|x\\|", "A|x\\|"),
            ("| A | B |", "|  |  |", "|  |  |"),
            ("A | 🐦", "B | 🐦", "B | 🐦")
        ] {
            let edges = MarkdownTableSource.replacementBorders(before: start, after: replacement)
            #expect(edges.map { $0.prefix + replacement + $0.suffix } == expected, "\(start) \(replacement)")
        }
        #expect(MarkdownTableSource.replacementBorders(before: "|a|b|", after: "|`a|b`|") == nil)
        #expect(MarkdownTableSource.replacementBorders(before: "|a|", after: "||") == nil)
    }

    @Test func aLocalEditCannotLeaveAStaleTableAcrossABlockBoundary() {
        let variants = ["", "Heading", "A | B", "| A | B |", ":-- | --:", " | --- | --- |",
                        "1. x | 2", "> quote | end", "`m|d`", "🧩 | 3", "# Q | R", "---", "More text."]
        let fixture = ["# Lead", "Alpha", "Label|Value", ":-|-:", "A|1", "B | 2", "Text here",
                       "- Item | price", "Some | title", "--- | ---", "| 3 | € |", "Tail.", "# C"]
        for i in fixture.indices {
            for next in variants {
                var lines = fixture
                lines[i] = next
                let before = fixture.joined(separator: "\n"), text = lines.joined(separator: "\n")
                _ = BlockParser.parse(before)
                let expected = BlockParser.computeBlocks(text)
                #expect(BlockParser.parse(text) == expected, "Line \(i) replaced by \(next)")
                _ = MarkdownTokenizer.parseTokensViaAST(in: before)
                let tokens = MarkdownTokenizer.parseTokensViaAST(in: text).filter { $0.kind == .table }
                let actual = tokens.map { (text as NSString).substring(with: $0.range) }
                let tables = expected.filter { $0.kind == .table }.map {
                    (text as NSString).substring(with: $0.range).trimmingCharacters(in: .newlines)
                }
                #expect(actual == tables, "Line \(i) replaced by \(next)")
            }
        }
    }
}
