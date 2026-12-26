import AppKit
import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Auto-links")
struct AutoLinkTests {
    private func linkRanges(in text: String) -> [NSRange] {
        MarkdownASTStyler.styleAttributes(
            text: text,
            fontName: NSFont.systemFont(ofSize: 14).fontName,
            fontSize: 14
        ).filter { $0.attributes[.link] != nil }.map(\.range)
    }

    // GFM auto-links are scheme URLs, `www.` hosts, and e-mail addresses. A bare
    // domain in running text stays text — which also lets the styler skip the
    // data detector for paragraphs without `://`, `www.`, or `@`.
    @MainActor
    @Test func schemeWwwAndEmailAreLinkedButBareDomainIsNot() {
        _ = NSApplication.shared
        let text = "see https://example.com and www.example.org or me@example.net but not example.com alone\n"
        let ns = text as NSString
        let ranges = linkRanges(in: text)

        for expected in ["https://example.com", "www.example.org", "me@example.net"] {
            let r = ns.range(of: expected)
            #expect(ranges.contains { NSIntersectionRange($0, r).length == r.length }, "\(expected) must be auto-linked")
        }
        let bare = ns.range(of: "example.com alone")
        #expect(!ranges.contains { NSIntersectionRange($0, bare).length > 0 }, "a bare domain must stay text")
    }

    @MainActor
    @Test func paragraphWithoutLinkMarkersEmitsNoLinks() {
        _ = NSApplication.shared
        #expect(linkRanges(in: "Ein Absatz mit Punkt. Und noch einem, z.B. so.\n").isEmpty)
    }

    @MainActor
    @Test func explicitLinksAndInlineCodeDoNotHideLaterRealAddresses() {
        _ = NSApplication.shared
        let text = "📎 [Guide](https://inside.example.org) `a@example.com` " +
            "and WWW.exAmple.net, https://example.com/start and dev@example.org\n"
        let ns = text as NSString
        let linked = linkRanges(in: text)
        for address in ["WWW.exAmple.net", "https://example.com/start", "dev@example.org"] {
            #expect(linked.filter { $0 == ns.range(of: address) }.count == 1)
        }
        for hidden in ["https://inside.example.org", "a@example.com"] {
            #expect(!linked.contains { $0 == ns.range(of: hidden) })
        }
    }

    @MainActor
    @Test func noMarkerOutsideCodeOrAnExplicitLink() {
        _ = NSApplication.shared
        let text = "`https://example.com` and `www.example.com`\n\n" +
            "[Read](https://example.org/article) and `a@example.com`\n\n" +
            "```txt\nhttps://example.net\nmail@example.net\n```\n"
        let links = linkRanges(in: text)
        #expect(!links.isEmpty)
        let explicit = (text as NSString).range(of: "[Read](https://example.org/article)")
        #expect(links.allSatisfy { NSIntersectionRange(explicit, $0) == $0 })
    }

    @MainActor
    @Test func aScopedRestyleStaysInsideItsParagraphs() {
        _ = NSApplication.shared
        for separator in ["\n", "\r\n", "\u{2029}"] {
            let line = "`a@example.org` 📎 see https://example.com/here or www.example.net"
            let text = "https://example.net/start" + separator + line + separator + "other@example.net"
            let ns = text as NSString
            let scope = ns.range(of: line)
            let links = MarkdownASTStyler.styleAttributes(
                text: text, fontName: NSFont.systemFont(ofSize: 14).fontName, fontSize: 14,
                scopedRanges: [scope]
            ).filter { $0.attributes[.link] != nil }.map(\.range)
            #expect(links == [ns.range(of: "https://example.com/here"), ns.range(of: "www.example.net")])
        }
    }

    @MainActor
    @Test func disjointScopesInOneParagraphOnlyLinkTheirOwnAddresses() {
        _ = NSApplication.shared
        let first = "https://example.net/left"
        let last = "test@example.com"
        let text = "© www.example.org 📎 " + first + " https://example.com/other " + last + " www.example.net"
        let ns = text as NSString
        let scopes = [ns.range(of: first), ns.range(of: last)]
        let links = MarkdownASTStyler.styleAttributes(
            text: text, fontName: NSFont.systemFont(ofSize: 14).fontName, fontSize: 14,
            scopedRanges: scopes
        ).filter { $0.attributes[.link] != nil }.map(\.range)
        #expect(links == scopes)
    }

    @MainActor
    @Test func fencedExamplesCannotSwallowFollowingProse() {
        _ = NSApplication.shared
        let sample = "~~~swift\r\nlet link = \"https://example.org/code\"\r\n~~~\r\n\r\n"
        let text = String(repeating: sample, count: 160) +
            "🇩🇪 e\u{301} `www.example.com` now https://example.com/doc\r\n\r\n" +
            sample + "🌿 and contact@example.org"
        let ns = text as NSString
        let expected = ["https://example.com/doc", "contact@example.org"].map { ns.range(of: $0) }
        #expect(linkRanges(in: text) == expected)
    }
}
