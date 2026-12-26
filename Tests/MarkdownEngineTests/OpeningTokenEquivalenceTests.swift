import AppKit
import Testing
@testable import MarkdownEngine

private struct InlineTestSyntax: MarkdownExtension {
    let id: String
    let inline: InlineSyntax?
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    func html(childrenHTML: String) -> String { childrenHTML }
}

struct OpeningTokenEquivalenceTests {
    private func check(_ text: String, using registry: ExtensionRegistry) {
        let ns = text as NSString
        let blocks = BlockParser.computeBlocks(text, registry: registry)
        let units = Array(text.utf16)
        // The unbuffered route reads every individual block substring.
        let reference = MarkdownTokenizer.fullTokens(blocks: blocks, ns: ns, registry: registry)
        let optimized = MarkdownTokenizer.fullTokens(blocks: blocks, ns: ns, registry: registry, chars: units)
        let same = optimized.elementsEqual(reference) { a, b in
            a.kind == b.kind && a.range == b.range && a.contentRange == b.contentRange && a.markerRanges == b.markerRanges
        }
        #expect(same, "Mismatch for \(String(reflecting: String(text.prefix(120))))")
    }

    @Test func compareEmptyAndExtendedSyntaxAcrossBlocks() {
        var config = MarkdownEditorConfiguration.default
        config.resolvesReferenceLinks = true
        config.extensions.append(InlineTestSyntax(id: "non-ASCII", inline: InlineSyntax(open: "«", close: "»")))
        config.extensions.append(InlineTestSyntax(id: "letters", inline: InlineSyntax(open: "qq", close: "zz")))
        let patterns = [
            "plain", "é e\u{301}  🐝", "A «Abc» token", "A qqabcdzz token", "\u{60}a\u{60}", "*a*",
            "_a_", "**a**", "x ~a~ ==text==", "x ~~a~~", "[]", "![a](b)", "[text](url)", "[a][id]",
            "[[file|id]]", "![[picture.png]]", "<https://example.test/a>", "<HTTP://X.TEST/>", "$a$",
            "\\(a\\)", "\\[", "\\*", "abc\u{2028}next", "A + B", "x > y", "$$x$$", " @font(size: 12){A}"
        ]
        for ending in ["\r", "\n", "\r\n", "\u{2029}"] {
            for prefix in ["", "# ", "  ######  ", "\t#  ", "- ", "1. ", "> ", "> > ", "--- "] {
                let body = patterns.map { prefix + $0 }.joined(separator: ending + ending)
                let text = "🐝 Zero" + ending + ending + body + ending + ending + body
                check(text, using: .empty)
                check(text, using: config.extensionRegistry)
            }
        }
    }

    @Test func identicalFootnoteReferencesCanHaveDifferentProtection() {
        let text = "first [^f]\n\nfirst [^f]\n\nfirst [^f]\n\n"
        var registry = ExtensionRegistry(extensions: [
            InlineTestSyntax(id: "note", inline: InlineSyntax(open: "[^", close: "]", isFootnoteReference: true))
        ])
        registry.footnoteContextPrepared = true
        registry.footnoteExcludedRanges = [NSRange(location: 18, length: 4)]
        check(text, using: registry)
        let tokens = MarkdownTokenizer.fullTokens(blocks: BlockParser.computeBlocks(text), ns: text as NSString,
                                                 registry: registry, chars: Array(text.utf16))
        #expect(tokens.filter { $0.kind == .extensionSpan("note") }.map(\.range.location) == [6, 30])
    }

    @Test func thePreviousBlockCannotLeakAcrossUTF16SpellingsOrGrammars() {
        let long = String(repeating: "abc ", count: 1024)
        let text = "## **\u{e9}** e\u{301}\n\n## **e\u{301}** \u{e9}\n\n" +
            "x @abc@ y\n\n---\n\nx @abc@ y\n\n> [!NOTE]\n> Test\n\n" +
            "## \tTitle\n\n###    \n\n# Tab\tTrail\n\n" + long + " **text**\n\n" + long + " *text*"
        let rule = InlineTestSyntax(id: "custom", inline: InlineSyntax(open: "@", close: "@"))
        check(text, using: .empty)
        check(text, using: ExtensionRegistry(extensions: [rule]))
        check(text, using: .empty)
    }

    @Test func repeatedParagraphsAndHeadersUseDocumentOffsets() {
        let sections = (0..<2_000).map { i in
            let last = i.isMultiple(of: 37) ? "Name \(i)" : "Name"
            return "## \(last)\n\n**body** and [read](here)\n\n- x\n- y\n\n"
        }
        check(sections.joined(), using: MarkdownEditorConfiguration.default.extensionRegistry)
    }
}
