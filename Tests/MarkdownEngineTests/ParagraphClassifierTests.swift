import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Classifying prose before optional table rules")
struct ParagraphClassifierTests {
    private struct BlockExtension: MarkdownExtension {
        let id = "callout"
        var block: BlockSyntax? { BlockSyntax(fence: "CALLOUT") }
        func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
        func html(childrenHTML: String) -> String { childrenHTML }
    }

    @Test func letterAtColumnZeroMayStillOpenAnExtension() {
        let registry = ExtensionRegistry(extensions: [BlockExtension()])
        for start in ["","Prior\nSecond\n","Prior\n\n"] {
            let text = start + "CALLOUT\nA|B\n-|-\nZ|Q\nCALLOUT\nAfter"
            let blocks = BlockParser.computeBlocks(text, registry: registry)
            #expect(Array(blocks.map(\.kind).suffix(2)) == [.ext("callout"), .paragraph])
            #expect(blocks.first(where: { $0.kind == .ext("callout") })?.range.location == start.utf16.count)
        }
    }

    @Test func mixedLineBreaksAndWhitespaceKeepTheTableBoundary() throws {
        for end in ["\r", "\n", "\r\n", "\u{2028}", "\u{2029}", "\u{85}"] {
            for indent in ["", "  ", "\t", "\u{a0}", "\u{2003}"] {
                let lead = "One" + end + "Zwei 🧭" + end
                let body = "A|B" + end + indent + "-|-" + end + "4|b" + end
                let text = lead + body + end + "Tail"
                let blocks = BlockParser.computeBlocks(text)
                try #require(blocks.map(\.kind) == [.paragraph, .table, .blank, .paragraph])
                #expect(blocks[1].range == NSRange(location: lead.utf16.count, length: body.utf16.count))
                #expect(NSMaxRange(blocks.last!.range) == text.utf16.count)
            }
        }
        let one = "A paragraph\n|a|\n|-|"
        #expect(BlockParser.computeBlocks(one).map(\.kind) == [.paragraph, .table])
        #expect(BlockParser.computeBlocks("A|B\n-|-").map(\.kind) == [.table])
    }

    @Test func proseStillStopsForEachBuiltInBlock() {
        let cases: [(String, BlockKind)] = [
            ("# Heading", .heading), ("---", .thematicBreak), ("- entry", .list),
            ("12. entry", .list), ("> note", .blockquote), ("~~~\ncode\n~~~", .fencedCode),
            ("$$x$$", .blockLatex), ("A | B\n:---|---:\nA|B", .table)
        ]
        for (next, kind) in cases {
            let source = "First\nsecond\nZebra\n" + next
            #expect(BlockParser.computeBlocks(source).map(\.kind) == [.paragraph, kind])
        }
    }
}
