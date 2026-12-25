import AppKit
import Testing
import MarkdownEngine
import MarkdownEngineLatex

@Suite("Formula previews", .serialized)
@MainActor
struct VectorMathRendererTests {
    @Test func blockAndInlineKeepTheirMetricsAndReuseTheVectorDrawing() throws {
        _ = NSApplication.shared
        let renderer = VectorMathRenderer()
        let input = #"\frac{a}{b}"#
        let inline = try #require(renderer.render(latex: input, fontSize: 17, theme: .default))
        let block = try #require(renderer.renderBlock(latex: input, fontSize: 17, theme: .default))
        #expect(inline.image !== block.image)
        #expect(block.size.height >= inline.size.height)
        #expect(block.size.width > 0 && block.baselineOffset.isFinite)
        #expect(renderer.renderBlock(latex: input, fontSize: 17, theme: .default)?.image === block.image)
        #expect(renderer.renderBlock(latex: input, fontSize: 20, theme: .default)?.image !== block.image)
        // Draw the actual representation. A correctly sized blank image is a regression.
        let data = try #require(block.image.tiffRepresentation)
        let rep = try #require(NSBitmapImageRep(data: data))
        var ink = 0
        for y in 0..<rep.pixelsHigh {
            for x in 0..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 { ink += 1 }
        }
        #expect(ink > 8)
    }

    @Test func unsupportedIncompleteAndExcessiveExpressionsRemainSource() {
        let renderer = VectorMathRenderer()
        for input in ["", "🧭", #"{\frac{a}{b}"#, #"\notExistingMacro{X}"#, #"\input{other}"#,
                      "3% extra", String(repeating: "{x}", count: 1000), String(repeating: "{", count: 40)] {
            #expect(renderer.render(latex: input, fontSize: 16, theme: .default) == nil)
        }
        #expect(renderer.render(latex: "x", fontSize: .infinity, theme: .default) == nil)
        #expect(renderer.render(latex: "x", fontSize: 16, theme: .default) != nil)
    }
}
