import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Closed YAML headers stay visible")
struct FrontMatterTests {
    @Test func metadataIsOneLiteralRangeInBothParsersAndHTML() {
        for end in ["---", "..."] {
            for eol in ["\n", "\r\n"] {
                let header = [
                    "---", "# Kommentar", "title: \"**Titel** 🖋️\"", "link: [URL](https://example.org)",
                    "info: [^label]", "tags:", "  - one", "  - two", end, ""
                ].joined(separator: eol)
                let md = header + eol + "**Visible**" + eol
                let tokens = MarkdownTokenizer.parseTokensViaAST(in: md)
                let inHeader = tokens.filter { $0.range.location < header.utf16.count }
                #expect(inHeader.count == 1)
                #expect(inHeader.first?.range == NSRange(location: 0, length: header.utf16.count))
                #expect(tokens.last?.kind == .bold)
                let html = MarkdownHTMLRenderer.html(from: md)
                #expect(html.contains("<pre"))
                #expect(html.contains("**Titel**"))
                #expect(html.contains("[URL](https://example.org)"))
                #expect(!html.contains("<a ") && !html.contains("<hr>"))
                #expect(html.contains("<strong>Visible</strong>"))
            }
        }
    }

    @Test func ambiguousHorizontalRulesRemainMarkdown() {
        for text in ["---\nplain **text**\n---", "---\ntitle: **text**", "---\n---\n**text**",
                     "Before\n\n---\ntitle: **text**\n---", "---\n# Head\n\n**text**\n---"] {
            let html = MarkdownHTMLRenderer.html(from: text)
            #expect(html.contains("<strong>text</strong>"))
            #expect(html.contains("<hr>"))
        }
    }

    @Test func localSplicesAndBothFencesAgreeWithIndependentFullParses() {
        let header = "---\ntitle: **bold**\nlink: https://example.org\nnote: true\n---\n"
        let tail = "\nProse\n\n---\ntitle: **plain**\n---\n\nBody\n\nEnd"
        let source = header + tail
        let state = DocumentParseState()
        for text in [source, source.replacingOccurrences(of: "plain", with: "after"),
                     String(source.dropFirst()), source,
                     String(header.dropLast(4)) + "xyz\n" + tail, source,
                     "Intro\n\n" + source, source, source + " More"] {
            let incremental = state.tokens(for: text, edit: nil)
            let full = BlockParser.computeBlocks(text)
            let expected = MarkdownTokenizer.fullTokens(blocks: full, ns: text as NSString)
            #expect(state.currentBlocks == full)
            #expect(incremental.map(\.kind) == expected.map(\.kind))
            #expect(incremental.map(\.range) == expected.map(\.range))
            let laterBold = (text as NSString).range(of: text.contains("plain") ? "**plain**" : "**after**")
            #expect(incremental.contains { $0.kind == .bold && $0.range == laterBold })
        }
    }

    @MainActor @Test func metadataSuppressesAutoLinksAndFadedMarkersEvenWhenScoped() {
        let header = "---\ntitle: **x**\nurl: https://example.com\nkey: [unfinished\n---\n"
        let source = header + "\nhttps://example.org"
        let url = (source as NSString).range(of: "https://example.com")
        let all: [NSRange]? = nil
        for scope in [all, [url]] {
            let attrs = MarkdownASTStyler.styleAttributes(text: source, fontName: "Helvetica", fontSize: 16,
                                                         scopedRanges: scope)
            let within = attrs.filter { $0.0.location < header.utf16.count }
            #expect(!within.contains { $0.1[.link] != nil || $0.1[.thematicBreak] != nil })
            #expect(within.contains { ($0.1[.font] as? NSFont)?.isFixedPitch == true })
            #expect(!within.contains { (($0.1[.font] as? NSFont)?.pointSize ?? 12) < 1 })
        }
    }
}
