import Foundation
import Testing
@testable import MarkdownEngine

struct MarkdownImageCommandTests {
    @Test func providersReceiveOnlyTheImageFilename() {
        let source = """
        ![Map](<Über Blick.png> "title")

        Text ![Badge](dot%201.png 'A badge') و [![Site](image(1).jpg "logo (square)")](site.md)
        """
        var targets = [String]()
        let destinations = MarkdownHTMLRenderer.Destinations(
            image: { targets.append("block:" + $0); return "example" },
            inlineImage: { targets.append("inline:" + $0); return "example" })
        let html = MarkdownHTMLRenderer.html(from: source, destinations: destinations)
        #expect(targets == ["block:Über Blick.png", "inline:dot%201.png", "inline:image(1).jpg"])
        #expect(html.contains("alt=\"Badge\""))
        #expect(html.contains("href=\"site.md\""))
        #expect(!html.contains("title"))
    }

    @Test func ordinarySpacesStayInTheNameAndUnclosedTitlesDoNotRequestAnImage() {
        var targets = [String]()
        let source = "Images ![A](plain one.png) ![B](plain two). ![C](a.png \"x) ![D](a<z.png)"
        _ = MarkdownHTMLRenderer.html(from: source, destinations: .init(image: { targets.append($0); return "img" }))
        #expect(targets == ["plain one.png", "plain two", "a<z.png"])
    }
}
