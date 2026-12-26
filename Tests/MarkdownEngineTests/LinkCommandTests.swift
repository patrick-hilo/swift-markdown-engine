import AppKit
import Testing
@testable import MarkdownEngine

struct LinkCommandTests {
    private let registry = ExtensionRegistry(extensions: [], referenceLinks: true)

    @Test func inlineTitlesDoNotBecomePartOfTheAddress() {
        let doc = """
        [One](https://example.invalid/a(b)?a=1&b=2 "Title (part 2)")
        [Two](<https://example.invalid/book> 'Other')
        [Three](#chapter (Here))
        """
        let html = MarkdownHTMLRenderer.html(from: doc, headingNavigation: true, referenceLinks: true)
        #expect(html.contains("<a href=\"https://example.invalid/a(b)?a=1&amp;b=2\">One</a>"))
        #expect(html.contains("<a href=\"https://example.invalid/book\">Two</a>"))
        #expect(html.contains("<a href=\"#chapter\">Three</a>"))
    }

    @Test func addressOnlyPreservesRelativePositionAndLeavesImperfectTextAlone() {
        for (raw, target) in [
            ("  <https://example.invalid/ä(z)> \"a\"  ", "https://example.invalid/ä(z)"),
            ("https://example.invalid 👉", nil),
            ("#foo (a name)", "#foo"),
            ("<url", nil), ("<a>b", nil), ("url \"unfinished", nil), ("", nil)
        ] {
            let addr = ReferenceLinks.address(raw)
            #expect(addr.map(String.init) == target)
            if let addr {
                #expect((raw as NSString).substring(with: NSRange(addr.startIndex..<addr.endIndex, in: raw)) == target)
            }
        }
    }

    @Test func spacedAngleDestinationsRoundTripInDefinitionAndLink() throws {
        let doc = """
        Read [Direct](<Folder 1/Brief 2.md> "Chapter 1) title") and [Ref][here].

        [here]: <Folder 1/Brief 2.md> 'with a title'
        """
        let html = MarkdownHTMLRenderer.html(from: doc, headingNavigation: true, referenceLinks: true)
        #expect(html.contains("<a href=\"Folder%201/Brief%202.md\">Direct</a> and <a href=\"Folder%201/Brief%202.md\">Ref</a>."))
        let blocks = BlockParser.parse(doc, registry: registry)
        let range = try #require(ReferenceLinks.destinationRange(for: "here", in: doc as NSString, blocks: blocks))
        #expect(range == (doc as NSString).range(of: "Folder 1/Brief 2.md", options: .backwards))
        #expect(ReferenceLinks.address("<bad name>missing-space") == nil)
        #expect(ReferenceLinks.address("<bad\nname> \"title\"") == nil)
        #expect(ReferenceLinks.address("<bad <name>> \"title\"") == nil)
        #expect(ReferenceLinks.address("bad name") == nil)
    }

    @Test func definitionPositionIsFreshCaseInsensitiveAndSkipsExamples() throws {
        for prefix in ["", "📚 e\u{301}\n\n"] {
            for eol in ["\n", "\r\n"] {
                let body = """
                \u{60}\u{60}\u{60}
                [TEXT NAME]: https://wrong.invalid
                \u{60}\u{60}\u{60}

                [a]: #other
                 [Text  Name]: <https://example.invalid/a(ä)> 'Title'
                [text name]: https://later.invalid
                """
                let source = (prefix + body).replacingOccurrences(of: "\n", with: eol)
                let ns = source as NSString
                let blocks = BlockParser.parse(source, registry: registry)
                let target = try #require(ReferenceLinks.destinationRange(for: "text name", in: ns, blocks: blocks))
                #expect(target == ns.range(of: "https://example.invalid/a(ä)"))
                #expect(ReferenceLinks.destinationRange(for: "missing", in: ns, blocks: blocks) == nil)
            }
        }
    }
}
