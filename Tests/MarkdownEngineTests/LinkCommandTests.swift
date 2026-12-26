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

    @Test func firstDefinitionFollowsEditsBetweenSeparateBlocks() throws {
        for newline in ["\r\n", "\n"] {
            let begin = "[Book]: <Bücher 📚.md> 'Book'\n\nWrite here"
            let end = " and [more][notes].\n\n[Notes]: <Anhang ä.md>\n[NOTES]: #duplicate\n"
            var text = (begin + end).replacingOccurrences(of: "\n", with: newline)
            let state = DocumentParseState()
            _ = state.tokens(for: text, edit: nil, registry: registry)
            let initial = state.currentReferences
            #expect(initial.lines.count == 3)
            let location = begin.replacingOccurrences(of: "\n", with: newline).utf16.count
            var length = 0
            for insert in [" an", " another", " Ä", "", " X ", " X X", " X Y", " Z 👋", ""] {
                let updated = (text as NSString).replacingCharacters(
                    in: NSRange(location: location, length: length), with: insert)
                let delta = insert.utf16.count - length
                length += delta
                let change = ParseEditDescriptor(editedRange: NSRange(location: location, length: length), delta: delta)
                _ = state.tokens(for: updated, edit: change, registry: registry)
                let fresh = DocumentParseState()
                _ = fresh.tokens(for: updated, edit: nil, registry: registry)
                let map = state.currentReferences
                let ns = updated as NSString
                #expect(map == fresh.currentReferences)
                #expect(map.hasSameTargets(as: initial))
                #expect(map.destinationRange(for: "book", in: ns) == ns.range(of: "Bücher 📚.md"))
                #expect(map.destinationRange(for: " notes ", in: ns) == ns.range(of: "Anhang ä.md"))
                text = updated
            }
        }
    }

    @Test func lookupRejectsAStaleLineOrDestination() {
        let doc = "[key]: a.md"
        let map = ReferenceLinks.parse(in: doc as NSString, blocks: BlockParser.parse(doc, registry: registry))
        for stale in ["", "[key]: x", "[xyz]: a.md", "[key]: b.md", "[key]: a.mdx", "# " + doc] {
            #expect(map.destinationRange(for: "key", in: stale as NSString) == nil)
        }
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
        let map = ReferenceLinks.parse(in: doc as NSString, blocks: blocks)
        let range = try #require(map.destinationRange(for: "here", in: doc as NSString))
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
                let map = ReferenceLinks.parse(in: ns, blocks: blocks)
                let target = try #require(map.destinationRange(for: "text name", in: ns))
                #expect(target == ns.range(of: "https://example.invalid/a(ä)"))
                #expect(map.destinationRange(for: "missing", in: ns) == nil)
            }
        }
    }
}
