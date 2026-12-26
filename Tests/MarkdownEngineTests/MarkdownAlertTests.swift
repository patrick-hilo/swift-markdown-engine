import AppKit
import Testing
@testable import MarkdownEngine

struct MarkdownAlertTests {
    @Test func aHeadingAndItsBodyAreSeparateEvenWhenTheFirstWordIsBold() {
        let text = "> [!WARNING]\n> **Stop** here & check.\n\nFollow-up."
        let html = MarkdownHTMLRenderer.html(from: text, alerts: true)
        #expect(html.contains("<blockquote class=\"markdown-alert markdown-alert-warning\""))
        #expect(html.contains("<strong>Warning</strong>"))
        #expect(html.contains("<strong>Stop</strong> here &amp; check."))
        #expect(html.contains("</blockquote>\n<p>Follow-up.</p>"))
        #expect(!html.contains("[!WARNING]"))
        let old = MarkdownHTMLRenderer.html(from: text)
        #expect(old.contains("[!WARNING]"))
        #expect(!old.contains("markdown-alert"))
    }

    @Test func fiveCasesSupportIndentationAndDoNotShipStylesWhenDisabled() throws {
        for kind in MarkdownAlert.allCases {
            let text = "😀\n\n  > [!\(kind.rawValue.lowercased())]  \n> **Body**\n> next\n"
            let blocks = BlockParser.parse(text)
            let range = try #require(blocks.first(where: { $0.kind == .blockquote })?.range)
            let header = try #require(MarkdownAlert.header(in: text as NSString, quote: range))
            #expect(header.kind == kind)
            #expect((text as NSString).substring(with: header.name) == kind.rawValue.lowercased())
            let html = MarkdownHTMLRenderer.html(from: text, inlineStyles: false, alerts: true)
            #expect(html.contains("<blockquote class=\"markdown-alert markdown-alert-\(kind.rawValue.lowercased())\">"))
            #expect(html.contains("<strong>\(kind.title)</strong>"))
            #expect(html.contains("<strong>Body</strong>"))
            #expect(!html.contains("style="))
            #expect(MarkdownHTMLRenderer.html(from: text, alerts: true).contains(kind.css))
        }
    }

    @Test func doNotPromoteUnknownMarkersLiteralsOrNestedQuotes() {
        for text in [">> [!NOTE]\n>> nested", "> > [!NOTE]", "> Text\n> [!TIP]\n> Body",
                     "> [!TIP] more\n> next", "> [!NOTE ]\n> body", "> [!INFO]", "> [!NOTE",
                     "> [!WARNING](link)", "> \\[!TIP]", "[!NOTE]\ntext", "~~~\n> [!NOTE]\n~~~",
                     "---\ntext: |\n  > [!CAUTION]\n---", "> [!IMPORTANTX]"] {
            let html = MarkdownHTMLRenderer.html(from: text, alerts: true)
            #expect(!html.contains("markdown-alert"), "\(text)")
            #expect(html == MarkdownHTMLRenderer.html(from: text))
        }
    }

    @Test func referencesAndEscapingSurviveTheHeading() {
        let text = "> [!CAUTION]\n> [Read][id] before <unsafe>.\n\n[id]: https://example.test/"
        let html = MarkdownHTMLRenderer.html(from: text, referenceLinks: true, alerts: true)
        #expect(html.contains("href=\"https://example.test/\""))
        #expect(html.contains("&lt;unsafe&gt;"))
        #expect(!html.contains("[!CAUTION]"))
    }

    @MainActor @Test func accentAndSyntaxFollowTheHeaderAndTheCaret() throws {
        let text = "Before\n\n> [!TIP]\n> **Hello**\n> Second\n\n> Normal\n"
        let ns = text as NSString
        let title = ns.range(of: "TIP").location
        let bracket = title - 2
        let second = ns.range(of: "Second").location
        let normal = ns.range(of: "Normal").location
        func styled(_ caret: Int, enabled: Bool = true, scope: [NSRange]? = nil) -> NSMutableAttributedString {
            var config = MarkdownEditorConfiguration.default
            config.rendersAlerts = enabled
            let attrs = MarkdownASTStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16,
                                                         caretLocation: caret, scopedRanges: scope, configuration: config)
            let result = NSMutableAttributedString(string: text)
            for (r, a) in attrs { result.addAttributes(a, range: r) }
            return result
        }
        let visible = styled(0)
        #expect(visible.attribute(.foregroundColor, at: bracket, effectiveRange: nil) as? NSColor == .clear)
        let font = try #require(visible.attribute(.font, at: title, effectiveRange: nil) as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(visible.attribute(.alertBarColor, at: second, effectiveRange: nil) as? NSColor == MarkdownAlert.tip.ink)
        #expect(visible.attribute(.alertBarColor, at: normal, effectiveRange: nil) == nil)
        #expect(styled(title).attribute(.foregroundColor, at: bracket, effectiveRange: nil) as? NSColor != .clear)
        #expect(styled(0, enabled: false).attribute(.alertBarColor, at: title, effectiveRange: nil) == nil)
        let partial = styled(second, scope: [ns.lineRange(for: NSRange(location: second, length: 0))])
        #expect(partial.attribute(.alertBarColor, at: second, effectiveRange: nil) as? NSColor == MarkdownAlert.tip.ink)
    }

    @Test func commandScopeIncludesTrailingNewlineButNotTheFollowingBlock() {
        let text = "---\ntitle: X\n---\n\nOne\n\n> [!NOTE]\n> Body\n\n$$\nx^2\n$$\n\n~~~\nquote\n~~~\n"
        let ns = text as NSString
        let blocks = BlockParser.parse(text)
        func scope(_ range: NSRange) -> MarkdownBlockSelection? {
            MarkdownBlockSelection.resolve(range, in: ns, blocks: blocks)
        }
        #expect(scope(ns.range(of: "title")) == .protected)
        #expect(scope(ns.range(of: "quote")) == .protected)
        #expect(scope(ns.range(of: "One\n\n")) == .prose)
        let quote = ns.range(of: "> [!NOTE]\n> Body\n")
        #expect(scope(ns.range(of: "Body\n")) == .quote(range: quote, alertName: ns.range(of: "NOTE")))
        #expect(scope(NSRange(location: 0, length: ns.length)) == .protected)
        #expect(scope(ns.range(of: "One\n\n>")) == .protected)
        #expect(scope(ns.range(of: "x^2")) == .math(range: ns.range(of: "$$\nx^2\n$$\n")))
        #expect(scope(NSRange(location: ns.length, length: 0)) == .prose)
        #expect(scope(NSRange(location: NSNotFound, length: 0)) == nil)
        #expect(scope(NSRange(location: 1, length: Int.max)) == nil)
    }

    @Test func closingDelimiterBelongsToTheFormulaAtEOF() {
        let formula = "$$α$$"
        let n = formula.utf16.count
        let last = MarkdownBlockSelection.resolve(NSRange(location: n, length: 0), in: formula as NSString,
                                                  blocks: BlockParser.parse(formula))
        #expect(last == .math(range: NSRange(location: 0, length: n)))
    }

    @MainActor @Test func replacingAnEntireObjectMustNotMoveTheReplacementToAnAdjacentLine() {
        for token in ["$$\na+b\n$$", "![[photo.png]]"] {
            let view = NSTextView()
            let source = "Before\n\n" + token + "\n\nAfter"
            view.string = source
            let range = (source as NSString).range(of: token)
            func handled(_ range: NSRange, _ input: String) -> Bool {
                if token.hasPrefix("!") {
                    return MarkdownInputHandler.handleImageEmbedAutoWrap(textView: view, affectedCharRange: range, replacementString: input)
                }
                return MarkdownInputHandler.handleBlockLatexAutoWrap(textView: view, affectedCharRange: range, replacementString: input)
            }
            #expect(!handled(range, "Changed"))
            #expect(!handled(NSRange(location: range.location, length: 0), "Title\n\n"))
            #expect(!handled(NSRange(location: range.upperBound, length: 0), "\n\nAfter"))
            #expect(view.string == source)
            #expect(handled(NSRange(location: range.location, length: 0), "typed"))
            #expect(view.string == "Before\ntyped\n" + token + "\n\nAfter")
        }
    }

    @MainActor @Test func aLocalStyleMatchesTheFullQuoteForTheHeaderAndDistantRichText() {
        let line = "> **bold** *em* [read](https://example.test/) `code` 😀 $a$ ~~end~~\n"
        for title in ["> [!CAUTION]\n", "> ordinary\n"] {
            let text = title + String(repeating: line, count: 203) + "\nEnd"
            let ns = text as NSString
            let last = title.utf16.count + 202 * line.utf16.count
            let middle = title.utf16.count + 101 * line.utf16.count
            var config = MarkdownEditorConfiguration.default
            config.rendersAlerts = true
            for caret in [3, middle + 4, last + 12] {
                func styled(_ scope: [NSRange]?) -> NSAttributedString {
                    let attrs = MarkdownASTStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16,
                                                                 caretLocation: caret, scopedRanges: scope, configuration: config)
                    let result = NSMutableAttributedString(string: text)
                    for (range, value) in attrs { result.addAttributes(value, range: range) }
                    return result
                }
                let selected = [0, middle, last].map { ns.lineRange(for: NSRange(location: $0, length: 0)) }
                let full = styled(nil), local = styled(selected)
                for range in selected {
                    #expect(full.attributedSubstring(from: range).isEqual(to: local.attributedSubstring(from: range)))
                }
                for key in [NSAttributedString.Key.alertBarColor, .blockquoteLevel, .link] {
                    #expect(local.attribute(key, at: middle + 3 * line.utf16.count, effectiveRange: nil) == nil)
                }
            }
        }
    }

    @Test func formulasWithTrailingTextAreNotAToggleTarget() {
        for text in ["$$x$$ trailing", "$$\nx\n$$ is plain\n", "$$x$$ plus $$y$$"] {
            let selection = (text as NSString).range(of: "x")
            #expect(MarkdownBlockSelection.resolve(selection, in: text as NSString, blocks: BlockParser.parse(text)) == .protected)
        }
    }
}
