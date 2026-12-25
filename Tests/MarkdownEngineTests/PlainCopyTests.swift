import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Plain text selections and unstyled HTML")
struct PlainCopyTests {
    private func plain(_ markdown: String) -> String {
        MarkdownPlainTextRenderer.text(from: markdown, extensions: [HighlightExtension()], referenceLinks: true)
    }

    @Test func labelsAndReadableContentOmitMarkupAndDestinations() {
        let input = "## **Ziel** 📎 ###\n\nErste *Zeile* mit [**Zwei**](https://example.invalid)\n"
            + "==Neu== und ![Skizze](file:///private/tmp/not-opened) und [[Name|ID]]"
        #expect(plain(input) == "Ziel 📎\n\nErste Zeile mit Zwei\nNeu und Skizze und Name")
        #expect(plain("  **Ja**  ") == "  Ja  ")
        #expect(plain("A\\*B und `**Code**`") == "A*B und **Code**")
        #expect(plain("[Name][id]\n\n[id]: https://example.invalid\n").trimmingCharacters(in: .newlines) == "Name")
        #expect(plain("") == "")
    }

    @Test func listIndentationTasksAndBlankLinesSurvive() {
        let input = "5. **Foo**\n6. Bar\n\n- [x] fertig\n- [ ] noch offen\n    - *innen*\n\n> Ein *Zitat*\n> Zeile zwei\n"
        #expect(plain(input) == "5. Foo\n6. Bar\n\n☑ fertig\n☐ noch offen\n    • innen\n\nEin Zitat\nZeile zwei\n")
        #expect(plain("a\r\n\r\n## **b**\r\n") == "a\r\n\r\nb\r\n")
    }

    @Test func tableRowsAreTabSeparated() {
        let table = "| **Name** | Wert |\n| --- | ---: |\n| `a|b` | 3 |\n| x\\|y | *12* |\n"
        #expect(plain(table) == "Name\tWert\na|b\t3\nx|y\t12\n")
    }

    @Test func protectedTextIsLiteral() {
        #expect(plain("~~~txt\n**x**\n\n<hello>\n~~~") == "**x**\n\n<hello>")
        #expect(plain("```\n  a\n\n```\n\n**Next**") == "  a\n\n\nNext")
        #expect(plain("---\ntitle: '**draft**'\n---\n\nText") == "---\ntitle: '**draft**'\n---\n\nText")
        #expect(plain("Alpha e\u{301} 👋🏾\n\n---\n") == "Alpha e\u{301} 👋🏾\n\n───\n")
    }

    @MainActor @Test func codeSelectionsRemainLiteralWithoutFences() throws {
        let view = HeightBehaviorStack(viewport: NSSize(width: 520, height: 340)).textView
        let coordinator = NativeTextViewCoordinator(
            text: .constant(""), fontName: "SF Pro Text", fontSize: 14,
            isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil
        )
        view.isEditable = true
        view.delegate = coordinator
        coordinator.textView = view
        let source = "# Old\n\n```md\n**literal** <tag>\n```\n\nA `[link](here)` B"
        coordinator.rebuildTextStorageAndStyle(view, from: source)
        view.setSelectedRange((source as NSString).range(of: "**literal** <tag>"))
        #expect(view.literalSelection?.html == "<pre><code>**literal** &lt;tag&gt;</code></pre>")
        view.setSelectedRange((source as NSString).range(of: "```md\n**literal** <tag>\n```"))
        #expect(view.literalSelection?.text == "**literal** <tag>")
        view.setSelectedRange((source as NSString).range(of: "[link](here)"))
        #expect(view.literalSelection?.html == "<code>[link](here)</code>")
        view.setSelectedRange(NSRange(location: 0, length: (source as NSString).length))
        #expect(view.literalSelection == nil)
        #expect(view.string == source)
    }

    @Test func rendererCanLeavePresentationToTheReceivingPage() {
        let text = "## Topic\n\n[TOC]\n\n| Left | Right |\n| :---: | ---: |\n| **a** | 3 |\n\n$x$"
        let destinations = MarkdownHTMLRenderer.Destinations(figure: { _ in
            .init(png: Data([137,80,78,71,13,10,26,10]), width: 18, descent: 3)
        })
        let semantic = MarkdownHTMLRenderer.html(from: text, destinations: destinations,
            formattedTables: true, headingNavigation: true, inlineStyles: false)
        #expect(!semantic.contains("style="))
        #expect(semantic.contains("href=\"#topic\""))
        #expect(semantic.contains("<td><strong>a</strong></td><td>3</td>"))
        #expect(semantic.contains("class=\"math-inline\""))
        let styled = MarkdownHTMLRenderer.html(from: text, destinations: destinations,
            formattedTables: true, headingNavigation: true)
        #expect(styled.contains("margin-left:"))
        #expect(styled.contains("text-align:right"))
        #expect(styled.contains("vertical-align:"))
    }
}
