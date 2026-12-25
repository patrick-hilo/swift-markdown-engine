import Foundation
import Testing
@testable import MarkdownEngine

struct ParenthesizedMathTests {
    private let registry = ExtensionRegistry(extensions: [ParenthesizedMathExtension()])

    @Test func sameRangesAfterEmojiAndInsideLinks() {
        let source = #"🟢 see \(x^2 + \frac{1}{2}\) and [\(a+b\)](url)"#
        let formulas = MarkdownTokenizer.parseTokensViaAST(in: source, registry: registry).filter { $0.kind == .inlineLatex }
        let text = source as NSString
        #expect(formulas.map { text.substring(with: $0.contentRange) } == [#"x^2 + \frac{1}{2}"#, "a+b"])
        for token in formulas {
            #expect(token.markerRanges.map { text.substring(with: $0) } == [#"\("#, #"\)"#])
        }
        #expect(!MarkdownTokenizer.parseTokensViaAST(in: source).contains { $0.kind == .inlineLatex })
    }

    @Test func preservesEscapesAndCode() {
        let items = [#"\\(x^2\\)"#, #"\(longer prose\)"#, #"`\(x^2\)`"#, "\\(x\n+y\\)", #"\(a"#, #"x\)"#]
        for item in items {
            #expect(!MarkdownTokenizer.parseTokensViaAST(in: item, registry: registry).contains { $0.kind == .inlineLatex })
        }
    }
}
