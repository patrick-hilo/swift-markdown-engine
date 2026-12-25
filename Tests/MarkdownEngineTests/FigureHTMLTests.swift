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
