import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Offline figures in HTML")
struct FigureHTMLTests {
    @Test func onlyRealFormulasAndDiagramFencesReachTheHost() {
        let md = #"""
        Example $x^2$ and \(a+b\) and `$literal$`.

        $$
        \frac{1}{2}
        $$

        ```mermaid
        graph TD
        A --> B
        ```

        ```swift
        let a = "$not-a-formula$"
        ```
        """#
        let regular = MarkdownHTMLRenderer.html(from: md, extensions: [ParenthesizedMathExtension()])
        #expect(!regular.contains("data:image/"))
        #expect(regular.contains("$x^2$"))
        var requests: [MarkdownHTMLRenderer.Figure] = []
        let options = MarkdownHTMLRenderer.Destinations(figure: { figure in
            requests.append(figure)
            if case .code(let language, _) = figure, language != "mermaid" { return nil }
            return .init(png: Data([137, 80, 78, 71, 13, 10, 26, 10]), width: 42, descent: 3)
        })
        let html = MarkdownHTMLRenderer.html(from: md, extensions: [ParenthesizedMathExtension()], destinations: options)
        #expect(requests == [
            .math("x^2", block: false), .math("a+b", block: false),
            .math(#"\frac{1}{2}"#, block: true),
            .code("mermaid", "graph TD\nA --> B"), .code("swift", #"let a = "$not-a-formula$""#)
        ])
        #expect(html.components(separatedBy: "src=\"data:image/png;base64,").count == 5)
        #expect(html.contains("<code>$literal$</code>"))
        #expect(html.contains(#"class="language-swift""#))
        #expect(html.contains("vertical-align: -3px"))
        #expect(html.contains("class=\"math-block\""))
        #expect(html.contains("class=\"code-figure\""))
    }

    @Test func onlyImagesInTextUseSmallRasterDestinations() {
        let md = """
        Text ![A](a.png) with [![B](b.png)](#link) and ![[wiki.png]].

        ![A](a.png)

        [![B](b.png)](#link)

        ![badge](badge.png) ![C](c.png)

        D ![missing](missing.png)
        """
        var inline: [String] = []
        var blocks: [String] = []
        let options = MarkdownHTMLRenderer.Destinations(image: { blocks.append($0); return "big" },
            inlineImage: { inline.append($0); return $0 == "missing.png" ? nil : "small" })
        let html = MarkdownHTMLRenderer.html(from: md, destinations: options)
        #expect(inline == ["a.png", "b.png", "wiki.png", "badge.png", "c.png", "missing.png"])
        #expect(blocks == ["a.png", "b.png"])
        #expect(html.components(separatedBy: "class=\"inline-image\"").count == 6)
        #expect(html.contains("<a href=\"#link\"><img src=\"big\" alt=\"B\"></a>"))
        #expect(html.contains("<p>D missing</p>"))
        let ordinary = MarkdownHTMLRenderer.html(from: md)
        #expect(!ordinary.contains("inline-image"))
    }

    @Test func inlineSizeDoesNotDependOnCSSOrChangeBlockImages() {
        let options = MarkdownHTMLRenderer.Destinations(sizedInlineImage: { path in
            switch path {
            case "banner": .init(source: "a&b", size: .width(96))
            case "icon": .init(source: "tiny", size: .height(16))
            case "unknown": .init(source: "plain", size: .width(-1))
            default: nil
            }
        })
        let md = "Text [![A](banner)](#next) ![B](icon) ![C](unknown) ![alt](missing)\n\n![D](banner)"
        let html = MarkdownHTMLRenderer.html(from: md, destinations: options, inlineStyles: false)
        #expect(html.contains(#"<img class="inline-image" width="96" src="a&amp;b" alt="A">"#))
        #expect(html.contains(#"<img class="inline-image" height="16" src="tiny" alt="B">"#))
        #expect(html.contains(#"<img class="inline-image" src="plain" alt="C"> alt"#))
        #expect(html.hasSuffix(#"<p><img src="banner" alt="D"></p>"#))
        #expect(!html.contains("style="))
    }

    @Test func printGroupsBindOnlyShortProseToThePrecedingHeading() {
        let doc = """
        # First

        **Formatted** body.

        ## Contents

        [TOC]

        ## Icon

        ![A](pic)

        ### Wide

        \(String(repeating: "very long ", count: 600))

        ## Last

        Plain text.
        """
        let html = MarkdownHTMLRenderer.html(from: doc, headingNavigation: true, groupHeadingAndText: true)
        #expect(html.components(separatedBy: "class=\"heading-with-text\"").count == 3)
        #expect(html.contains("<div class=\"heading-with-text\">\n<h1 id=\"first\">First</h1>\n<p><strong>Formatted</strong> body."))
        #expect(html.contains("<h2 id=\"contents\">Contents</h2>\n<nav"))
        #expect(html.contains("href=\"#last\""))
        #expect(html.hasSuffix("</p>\n</div>"))
        #expect(!MarkdownHTMLRenderer.html(from: doc, headingNavigation: true).contains("heading-with-text"))
        let fragment = MarkdownHTMLRenderer.html(from: "## Text\n\nNote", groupHeadingAndText: true)
        #expect(fragment == "<div class=\"heading-with-text\">\n<h2>Text</h2>\n<p>Note</p>\n</div>")
    }

    @Test func damagedImagesDoNotHideReadableSource() {
        let md = "Text $a+b$"
        for (png, width, descent) in [(Data([1, 2, 3]), 100, 4),
            (Data([137, 80, 78, 71, 13, 10, 26, 10]), 0, 3),
            (Data([137, 80, 78, 71, 13, 10, 26, 10]), 12, -1)] {
            let options = MarkdownHTMLRenderer.Destinations(figure: { _ in
                .init(png: png, width: width, descent: descent)
            })
            #expect(MarkdownHTMLRenderer.html(from: md, destinations: options) == "<p>Text $a+b$</p>")
        }
    }

    @Test func outputIsEscapedAndAnUnavailableImageKeepsTheOriginalSpelling() {
        let raw = "Math $a < b$.\n\n```diagram\"id\nx&y\n```"
        let opt = MarkdownHTMLRenderer.Destinations(figure: { _ in
            .init(png: Data([137, 80, 78, 71, 13, 10, 26, 10]), width: 24)
        })
        let shown = MarkdownHTMLRenderer.html(from: raw, destinations: opt)
        #expect(shown.contains("a &lt; b"))
        #expect(!shown.contains("diagram\"id"))
        let fallback = MarkdownHTMLRenderer.Destinations(figure: { _ in nil })
        #expect(MarkdownHTMLRenderer.html(from: raw, destinations: fallback) == MarkdownHTMLRenderer.html(from: raw))
    }
}
