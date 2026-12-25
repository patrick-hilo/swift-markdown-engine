import AppKit
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Inline image layout")
struct InlineImageTests {
    private struct TestImages: EmbeddedImageProvider {
        func image(for reference: EmbeddedImageRequest) -> NSImage? {
            guard reference.name == "dot.png" else { return nil }
            return NSImage(size: NSSize(width: 40, height: 20))
        }
        func fingerprint() -> AnyHashable { "images" }
    }

    private func attributes(_ text: String, caret: Int = 0) -> NSAttributedString {
        var config = MarkdownEditorConfiguration.default
        config.services.images = TestImages()
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: text, registry: config.extensionRegistry)
        let active = MarkdownDetection.computeActiveTokenIndices(
            selectionRange: NSRange(location: caret, length: 0), tokens: tokens, in: text as NSString)
        let styled = MarkdownStyler.styleAttributes(text: text, fontName: "Helvetica", fontSize: 16,
            caretLocation: caret, activeTokenIndices: active, precomputedTokens: tokens, configuration: config)
        let storage = NSMutableAttributedString(string: text)
        for (range, attrs) in styled { storage.addAttributes(attrs, range: range) }
        return storage
    }

    @Test func localAndLinkedImagesOccupyOneLineAndRevealSourceAtCaret() throws {
        let text = "Before ![Dot](dot.png) and [![Target](dot.png)](#topic) after."
        let first = (text as NSString).range(of: "![Dot]").location
        let second = (text as NSString).range(of: "![Target]").location
        let result = attributes(text)
        for index in [first, second] {
            #expect(result.attribute(.latexImage, at: index, effectiveRange: nil) is NSImage)
            let bounds = try #require(result.attribute(.latexBounds, at: index, effectiveRange: nil) as? NSValue)
            #expect(bounds.rectValue.width == 2 * bounds.rectValue.height)
            #expect(bounds.rectValue.height <= 20)
            #expect(result.attribute(.latexIsBlock, at: index, effectiveRange: nil) as? Bool != true)
            #expect(result.attribute(.foregroundColor, at: index + 3, effectiveRange: nil) as? NSColor == NSColor.clear)
            let active = attributes(text, caret: index + 3)
            #expect(active.attribute(.latexImage, at: index, effectiveRange: nil) == nil)
        }
        #expect(result.string == text)
    }

    @Test func noPreviewForMissingFilesOrCode() {
        let text = "See ![Missing](other.png) and `![Code](dot.png)`."
        let result = attributes(text)
        for i in 0..<result.length {
            #expect(result.attribute(.latexImage, at: i, effectiveRange: nil) == nil)
        }
        #expect(result.string == text)
    }
}
