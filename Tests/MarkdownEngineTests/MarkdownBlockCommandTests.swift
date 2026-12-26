import AppKit
import Testing
@testable import MarkdownEngine

struct MarkdownBlockCommandTests {
    @Test func selectionIncludesWholeBlocksAndEndsOnTheLastSelectedLine() throws {
        let cases = [
            ("One 📎\nTwo\n", "Two"),
            ("> First\n> Second\n", "First"),
            ("1. One\n2. Two\n", "Two"),
            ("| First | B |\n| --- | --- |\n| C | Two |\n", "Two"),
            ("$$\nTwo\n$$\n", "Two"),
            ("# Two\n", "Two")
        ]
        for (middle, target) in cases {
            let text = "Before\n\n" + middle + "## Next\n"
            let ns = text as NSString
            let blocks = BlockParser.parse(text)
            let range = ns.range(of: middle)
            let position = ns.range(of: target).location
            for selection in [NSRange(location: position, length: 0), NSRange(location: position, length: range.upperBound - position)] {
                let extent = try #require(MarkdownBlockExtent.resolve(selection, in: ns, blocks: blocks))
                #expect(extent.range == range)
                #expect(!extent.startsWithFrontMatter && extent.code == nil && !extent.endsWithExtension)
            }
        }
    }

    @Test func codeBodyMatchesClosedFenceNotTheActiveLine() throws {
        for sep in ["\n", "\r\n"] {
            for body in ["", "let x = 1", "📎\n~~~\nHi", "Line\n\n"] {
                let code = body.isEmpty ? "" : body.replacingOccurrences(of: "\n", with: sep) + sep
                let fence = "~~~~swift" + sep + code + "~~~~~" + sep
                let text = "Lead" + sep + fence + "End"
                let ns = text as NSString
                let blocks = BlockParser.parse(text)
                let span = ns.range(of: fence)
                for pos in [span.location, span.upperBound - 1] {
                    let selection = NSRange(location: pos, length: 0)
                    let extent = try #require(MarkdownBlockExtent.resolve(selection, in: ns, blocks: blocks))
                    #expect(extent.range == span)
                    let content = try #require(extent.code)
                    #expect(ns.substring(with: content) == code)
                }
                let mixed = try #require(MarkdownBlockExtent.resolve(NSRange(location: 1, length: span.upperBound - 1),
                                                                     in: ns, blocks: blocks))
                #expect(mixed.range == NSRange(location: 0, length: span.upperBound))
                #expect(mixed.code == nil)
            }
        }
    }

    @Test func blankLinesMetadataAndEOF() throws {
        let text = "---\ntitle: One\n---\n\n\n\nLast"
        let ns = text as NSString
        let blocks = BlockParser.parse(text)
        func extent(_ pos: Int) throws -> MarkdownBlockExtent {
            try #require(MarkdownBlockExtent.resolve(.init(location: pos, length: 0), in: ns, blocks: blocks))
        }
        let header = try extent(5)
        #expect(header.startsWithFrontMatter)
        #expect(ns.substring(with: header.range) == "---\ntitle: One\n---\n")
        let mid = header.range.upperBound + 1
        #expect(try extent(mid).range == NSRange(location: mid, length: 1))
        #expect(try extent(ns.length).range == ns.range(of: "Last"))
        for value in ["", "End\n", "E\r\n"] {
            let atEnd = NSRange(location: value.utf16.count, length: 0)
            #expect(MarkdownBlockExtent.resolve(atEnd, in: value as NSString, blocks: BlockParser.parse(value))?.range == atEnd)
        }
        for r in [NSRange(location: NSNotFound, length: 1), NSRange(location: -1, length: 0),
                  NSRange(location: 1, length: Int.max), NSRange(location: 1, length: -1)] {
            #expect(MarkdownBlockExtent.resolve(r, in: ns, blocks: blocks) == nil)
            #expect(MarkdownTaskMarker.selected(r, in: ns, blocks: blocks).isEmpty)
        }
    }

    @Test func findOnlyRealTasksEvenIfSyntaxIsRevealed() throws {
        let text = "---\ntitle: a\n- [ ] yaml\n---\n\n📎\n- [X] Yes\n  + [ ] Later\n1) [x] Done\n* [ ]\n"
            + "\n~~~\n- [ ] code\n~~~\n\n> - [ ] quoted\n\n- item [x] more\n"
        let ns = text as NSString
        let blocks = BlockParser.parse(text)
        let all = NSRange(location: 0, length: ns.length)
        let markers = MarkdownTaskMarker.selected(all, in: ns, blocks: blocks)
        #expect(markers.map(\.checked) == [true, false, true, false])
        #expect(markers.map { ns.substring(with: $0.tick) } == ["X", " ", "x", " "])
        let first = try #require(markers.first)
        let next = ns.lineRange(for: first.tick).upperBound
        let ending = NSRange(location: first.tick.location, length: next - first.tick.location)
        #expect(MarkdownTaskMarker.selected(ending, in: ns, blocks: blocks) == [first])
        #expect(MarkdownTaskMarker.selected(all, in: ns, blocks: blocks, matching: false, firstOnly: true)
            == Array(markers.filter { !$0.checked }.prefix(1)))
        for marker in markers {
            let caret = NSRange(location: marker.tick.location, length: 0)
            #expect(MarkdownTaskMarker.selected(caret, in: ns, blocks: blocks) == [marker])
        }
    }

    @Test func lastCheckboxWhenDocumentEndsHere() {
        for suffix in ["", "\n", "\r\n"] {
            let text = "- [ ] Last" + suffix
            let caret = NSRange(location: text.utf16.count, length: 0)
            let markers = MarkdownTaskMarker.selected(caret, in: text as NSString, blocks: BlockParser.parse(text))
            #expect(markers.count == (suffix.isEmpty ? 1 : 0))
        }
    }
}
