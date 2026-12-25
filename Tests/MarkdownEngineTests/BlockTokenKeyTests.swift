import Foundation
import Testing
@testable import MarkdownEngine

@Suite("Exact block token offsets")
struct BlockTokenKeyTests {
    private func check(_ text: String, registry: ExtensionRegistry = .empty) throws {
        let tokens = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: text, registry: registry)
        let first = try #require(tokens.first)
        #expect(first.contentRange == (text as NSString).range(of: "bold"))
    }

    @Test func registryAndSourceAreSeparateFields() throws {
        let grammar = ExtensionRegistry(extensions: [StrikethroughExtension()])
        let source = "plain\u{1f} ~~old~~"
        let first = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: source)
        #expect(first.isEmpty)
        let next = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: source, registry: grammar)
        #expect(next.map(\.contentRange) == [(source as NSString).range(of: "old")])
        #expect(MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: source).isEmpty)
    }

    @Test func exactRangesSurviveCacheTurnover() throws {
        for _ in 0..<2 {
            try check("café **bold**")
            try check("cafe\u{301} **bold**")
            for index in 0..<4_200 {
                let text = ("📌 \(index) **bold**" as NSString).mutableCopy() as! NSMutableString
                let tokens = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: text as String)
                guard tokens.first?.contentRange == text.range(of: "bold") else {
                    Issue.record("Wrong range after \(index) insertions")
                    return
                }
            }
        }
        try check("café **bold**")
        try check("cafe\u{301} **bold**")
    }
}
