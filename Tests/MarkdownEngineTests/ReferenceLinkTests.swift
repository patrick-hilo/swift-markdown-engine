import Foundation
import Testing
@testable import MarkdownEngine

struct ReferenceLinkTests {
    private let registry = ExtensionRegistry(extensions: [], referenceLinks: true)

    @Test func forwardReferenceFirstDefinitionAndEscapedAngleURL() {
        let doc = """
        [**Text**][my  label] and [Second][].

        [MY LABEL]: <https://example.invalid/?a=1&b=2> "Optional title"
        [second]: #two
        [my label]: https://wrong.invalid

        ## Two

        <https://example.invalid/abc_def>
        """
        let html = MarkdownHTMLRenderer.html(from: doc, headingNavigation: true, referenceLinks: true)
        #expect(html.contains("<a href=\"https://example.invalid/?a=1&amp;b=2\"><strong>Text</strong></a>"))
        #expect(html.contains("<a href=\"#two\">Second</a>"))
        #expect(html.contains("<a href=\"https://example.invalid/abc_def\">https://example.invalid/abc_def</a>"))
        #expect(!html.contains("wrong.invalid"))
        let off = MarkdownHTMLRenderer.html(from: doc)
        #expect(off.contains("[my  label]"))
    }

    @Test func ignoresFencedDefinitionsFootnotesAndUnresolvedReferences() {
        let doc = """
        ---
        title: |
          [fake]: #fake
        ---

        [One][code], [Two][fake], [Three][missing] and [^a].

        ~~~
        [code]: https://bad.invalid
        ~~~

        [^a]: Note

        [First][Second](https://example.invalid)
        """
        let html = MarkdownHTMLRenderer.html(from: doc, referenceLinks: true)
        #expect(html.contains("[One][code], [Two][fake], [Three][missing] and [^a]."))
        #expect(html.contains("[^a]: Note"))
        #expect(html.contains("[First]<a href=\"https://example.invalid\">Second</a>"))
        #expect(!html.contains("href=\"#fake\""))
    }

    @Test func sameSlugForDuplicateHeadingAndHTMLAfterEmoji() {
        let source = "📝\n\n# Über **viele** Dinge\n\n# Über viele Dinge\n\n# Über viele Dinge-1\n"
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: source, registry: registry)
        let text = source as NSString
        let html = MarkdownHTMLRenderer.html(from: source, headingNavigation: true, referenceLinks: true)
        for (marker, fragment) in [("# Über **", "über-viele-dinge"), ("# Über viele Dinge\n", "über-viele-dinge-1"),
                                   ("# Über viele Dinge-1", "über-viele-dinge-1-1")] {
            #expect(HeadingIdentifiers.target(fragment, in: text, tokens: tokens, registry: registry) == text.range(of: marker).location)
            #expect(html.contains("id=\"\(fragment)\""))
        }
        #expect(HeadingIdentifiers.target("unknown", in: text, tokens: tokens, registry: registry) == nil)
    }

    @Test func targetTracksDefinitionChangesAcrossPlainEditsAndInvalidation() {
        let state = DocumentParseState()
        let input = "Plain text.\n\n[Jump][id]\n\n[id]: #first\n"
        for text in [input, "A " + input, input.replacingOccurrences(of: "first", with: "second"),
                     input.replacingOccurrences(of: "[id]:", with: "bad:"), input] {
            _ = state.tokens(for: text, edit: nil, registry: registry)
            let rebuilt = ReferenceLinks.parse(in: text as NSString, blocks: BlockParser.parse(text, registry: registry))
            #expect(state.currentReferences == rebuilt)
        }
        state.invalidate()
        #expect(state.currentReferences == .empty)
    }

    @Test func unsafeUnsupportedAndMissingDestinationsStayInert() {
        let doc = "[a]: javascript:alert\n[b]: file:///etc/hosts\n[c]: #here\n[d]: https://example.invalid\n[e]: letter.md"
        let text = doc as NSString
        let links = ReferenceLinks.parse(in: text, blocks: BlockParser.parse(doc, registry: registry))
        func url(_ id: String) -> String? {
            links.editorURL(NSRange(location: text.range(of: "[\(id)]").location + 1, length: 1), in: text)?.absoluteString
        }
        #expect(url("a") == nil)
        #expect(url("b") == nil)
        #expect(url("c") == "#here")
        #expect(url("d") == "https://example.invalid")
        #expect(url("e") == nil)
    }
}
