import AppKit
import Testing
@testable import MarkdownEngine

private struct ScriptMarker: MarkdownExtension {
    let marker: String
    let element: String
    let tight: Bool

    init(_ marker: String, _ element: String, tight: Bool = true) {
        self.marker = marker
        self.element = element
        self.tight = tight
    }

    var id: String { "test." + element }
    var inline: InlineSyntax? {
        InlineSyntax(open: marker, close: marker, rejectsCloserRun: true, isSubOrSuperscript: tight)
    }
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { "<\(element)>\(childrenHTML)</\(element)>" }
}

struct ScriptSpanTests {
    private let rules: [any MarkdownExtension] = [
        StrikethroughExtension(), ScriptMarker("~", "sub"), ScriptMarker("^", "sup")
    ]

    private func render(_ input: String) -> String {
        MarkdownHTMLRenderer.html(from: input, extensions: rules)
    }

    @Test func markersCannotConsumeFootnoteReferencesOrDefinitions() {
        let html = render("A[^a] and B[^b].\n\n[^a]: x^2^ and H~2~O")
        #expect(html.contains("A[^a] and B[^b]"))
        #expect(html.contains("[^a]: x<sup>2</sup> and H<sub>2</sub>O"))
        #expect(!render("x^bad[^n]").contains("<sup>"))
    }

    @Test func scriptSpacesAreLocalToTheirSpans() {
        let input = #"A\ B X~long\ text~ x^n\ plus\ one^"#
        let html = render(input)
        #expect(html.contains(#"A\ B X<sub>long text</sub> x<sup>n plus one</sup>"#))
        #expect(MarkdownPlainTextRenderer.text(from: input, extensions: rules) == #"A\ B Xlong text xn plus one"#)
        #expect(!render("~10 and ~20 or ^a b^").contains("<sub>"))
        #expect(!render("~10 and ~20 or ^a b^").contains("<sup>"))
    }

    @Test func longerRunsEscapesAndCodeKeepTheirPrecedence() {
        #expect(render("~~old~~ and H~2~O").contains("<del>old</del> and H<sub>2</sub>O"))
        for text in ["~~~", "^^^", "~~old~~~", "\\~no~", "\\^no^", "\u{60}a^2^\u{60}", "a~x\nb~"] {
            let html = render(text)
            #expect(!html.contains("<sub>") && !html.contains("<sup>"))
        }
        let source = "x^2^ [^n] H~2~O"
        let linked = MarkdownHTMLRenderer.html(from: source, extensions: rules, referenceLinks: true)
        #expect(linked.contains("x<sup>2</sup> [^n] H<sub>2</sub>O"))
    }

    @Test func eachInlineOptionHasItsOwnCacheEntry() {
        struct Rule: MarkdownExtension {
            let id = "test.options"
            var inline: InlineSyntax?
            func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
            func html(childrenHTML: String) -> String { childrenHTML }
        }
        let fingerprints = (0..<64).map { flags in
            let syntax = InlineSyntax(
                open: "^", close: "^",
                parsesContent: flags & 1 != 0,
                requiresNonEmptyContent: flags & 2 != 0,
                rejectsOpenerRun: flags & 4 != 0,
                rejectsCloserRun: flags & 8 != 0,
                isFootnoteReference: flags & 16 != 0,
                isSubOrSuperscript: flags & 32 != 0
            )
            return ExtensionRegistry(extensions: [Rule(inline: syntax)]).fingerprint
        }
        #expect(Set(fingerprints).count == 64)
    }

    @Test func unenrolledExtensionsKeepTheirOriginalGrammar() {
        let other = [ScriptMarker("^", "sup", tight: false)]
        #expect(MarkdownHTMLRenderer.html(from: "^a b^", extensions: other).contains("<sup>a b</sup>"))
        let old = ExtensionRegistry(extensions: other)
        let new = ExtensionRegistry(extensions: [ScriptMarker("^", "sup")])
        #expect(old.fingerprint != new.fingerprint)
    }
}
