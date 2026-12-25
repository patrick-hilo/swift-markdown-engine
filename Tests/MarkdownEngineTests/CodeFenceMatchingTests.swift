import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Code fence matching")
struct CodeFenceMatchingTests {
    @Test func tildesAndLongerFencesProtectAllInnerMarkdown() throws {
        for (start, end) in [("~~~", "~~~~"), ("   ~~~~", " ~~~~"), ("````", "````")] {
            let code = "**literal**\n```\n~~~text\n"
            let text = start + "swift\n" + code + end + "  \n\n# Next"
            let tokens = MarkdownTokenizer.parseTokensViaAST(in: text, registry: .empty)
            let token = try #require(tokens.first { $0.kind == .codeBlock })
            #expect((text as NSString).substring(with: token.contentRange) == code)
            #expect((text as NSString).substring(with: token.markerRanges[1]) == end)
            #expect(tokens.filter { $0.kind == .codeBlock }.count == 1)
            let html = MarkdownHTMLRenderer.html(from: text)
            #expect(html.contains("<pre><code class=\"language-swift\">**literal**\n```\n~~~text</code></pre>"))
            #expect(html.contains("Next"))
        }
    }

    @Test func invalidPairsDoNotSwallowTheFollowingHeading() {
        for text in ["~~~\nx\n```", "~~~~\nx\n~~~", "    ~~~\nx\n~~~", "```x`\nx\n```", "~~~\nx\n~~~lang"] {
            #expect(!BlockParser.parse(text + "\n# Visible").contains { $0.kind == .fencedCode })
        }
    }
}
