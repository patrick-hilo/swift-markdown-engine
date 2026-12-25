import AppKit
import MarkdownEngine
import SwiftMath

/// A memory-only renderer for editors. SwiftMath lays out glyphs once
/// and draws them directly into the destination graphics context. No
/// per-formula bitmap, on-disk cache or temporary view is required.
public final class VectorMathRenderer: LatexRenderer, @unchecked Sendable {
    private final class Entry {
        let result: LatexRenderResult?
        init(_ value: LatexRenderResult?) { result = value }
    }

    private let cache = NSCache<NSString, Entry>()

    public init() {
        cache.countLimit = 384
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    public func render(latex: String, fontSize: CGFloat, theme: MarkdownEditorTheme) -> LatexRenderResult? {
        render(latex, fontSize, theme, block: false)
    }

    public func renderBlock(latex: String, fontSize: CGFloat, theme: MarkdownEditorTheme) -> LatexRenderResult? {
        render(latex, fontSize, theme, block: true)
    }

    private func render(_ input: String, _ size: CGFloat, _ theme: MarkdownEditorTheme, block: Bool) -> LatexRenderResult? {
        guard Thread.isMainThread, size.isFinite, (1...256).contains(size), input.utf8.count <= 2048 else { return nil }
        let latex = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !latex.isEmpty else { return nil }
        let appearance = NSApp?.keyWindow?.effectiveAppearance ?? NSAppearance.currentDrawing()
        let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var resolved: NSColor?
        appearance.performAsCurrentDrawingAppearance {
            resolved = (dark ? theme.latexDarkModeText : theme.latexLightModeText).usingColorSpace(.deviceRGB)
        }
        guard let color = resolved else { return nil }
        let key = "\(block):\(size):\(color.redComponent):\(color.greenComponent):\(color.blueComponent):\(color.alphaComponent):\(latex)" as NSString
        if let match = cache.object(forKey: key) { return match.result }
        let result = Self.typeset(latex, size, color, block: block)
        // The cost estimate counts the glyph/display tree, not screen pixels.
        cache.setObject(Entry(result), forKey: key, cost: 1024 + latex.utf8.count * 384)
        return result
    }

    private static func typeset(_ latex: String, _ size: CGFloat, _ color: NSColor, block: Bool) -> LatexRenderResult? {
        // Leave expressions outside the supported TeX subset as readable
        // source. In particular SwiftMath can silently omit raw Unicode glyphs.
        var depth = 0, commands = 0
        var escaped = false
        for byte in latex.utf8 {
            guard (32...126).contains(byte) || byte == 10 || byte == 13 || byte == 9 else { return nil }
            if escaped { escaped = false; continue }
            switch byte {
            case 92: escaped = true; commands += 1
            case 123: depth += 1
            case 125: depth -= 1
            case 37, 36: return nil
            default: break
            }
            guard (0...32).contains(depth), commands <= 160 else { return nil }
        }
        guard !escaped, depth == 0 else { return nil }
        var math = MathImage(latex: latex, fontSize: size, textColor: color,
                             labelMode: block ? .display : .text, textAlignment: .left)
        // Allow for slanted glyphs extending slightly past their advance.
        math.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: ceil(size / 8))
        let (error, image, layout) = math.asImage()
        guard error == nil, let image, let layout,
              layout.ascent + layout.descent > 0, layout.descent.isFinite,
              (1...8192).contains(image.size.width), (1...4096).contains(image.size.height) else { return nil }
        return LatexRenderResult(image: image, size: image.size, baselineOffset: layout.descent)
    }
}
