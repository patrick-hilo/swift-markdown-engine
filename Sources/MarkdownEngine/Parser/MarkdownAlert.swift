import AppKit

/// The five supported GitHub alert headers. The raw value is the Markdown name.
public enum MarkdownAlert: String, CaseIterable, Sendable {
    case note = "NOTE"
    case tip = "TIP"
    case important = "IMPORTANT"
    case warning = "WARNING"
    case caution = "CAUTION"

    /// The English label used by the HTML renderer.
    public var title: String { rawValue.capitalized }

    // Darker than the default system tints on white. Keep the written
    // label as well as color, including when the editor uses a dark canvas.
    private static let palette: [Self: NSColor] = {
        var colors: [Self: NSColor] = [:]
        for kind in allCases {
            let light = kind.lightRGB
            let dark = kind.darkRGB
            colors[kind] = NSColor(name: nil) { appearance in
                let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
                return NSColor(srgbRed: CGFloat(rgb >> 16) / 255,
                               green: CGFloat((rgb >> 8) & 255) / 255,
                               blue: CGFloat(rgb & 255) / 255, alpha: 1)
            }
        }
        return colors
    }()

    var ink: NSColor { Self.palette[self] ?? .labelColor }

    var css: String { String(format: "#%06x", lightRGB) }

    private var lightRGB: Int {
        switch self {
        case .note: 0x0969da
        case .tip: 0x1a7f37
        case .important: 0x8038cf
        case .warning: 0x915c00
        case .caution: 0xc4222e
        }
    }

    private var darkRGB: Int {
        switch self {
        case .note: 0x79b8ff
        case .tip: 0x65d986
        case .important: 0xcda6ff
        case .warning: 0xf0b859
        case .caution: 0xff9189
        }
    }

    /// Only widen a local restyle when the untouched suffix will actually
    /// change color. The bar is stored on the entire source line, including >.
    static func changedQuote(at edge: Int, in text: NSString, blocks: [Block], storage: NSTextStorage) -> NSRange? {
        guard edge >= 0, edge < text.length else { return nil }
        switch text.character(at: edge) {
        case 62, 32, 9: break
        default: return nil
        }
        guard let i = Block.containing(edge, in: blocks), blocks[i].kind == .blockquote else { return nil }
        let range = blocks[i].range
        let color = header(in: text, quote: range)?.kind.ink
        let old = storage.attribute(.alertBarColor, at: edge, effectiveRange: nil) as? NSColor
        return old == color ? nil : range
    }

    /// The parser has already classified the entire group of consecutive quote
    /// lines. Only the first, single-level line can supply a header. Never
    /// search the rest of the text for markers or accept a prefix of a title.
    static func header(in text: NSString, quote: NSRange) -> (kind: MarkdownAlert, name: NSRange)? {
        let end = NSMaxRange(quote)
        var i = quote.location
        func skipSpaces() {
            while i < end && (text.character(at: i) == 32 || text.character(at: i) == 9) { i += 1 }
        }
        skipSpaces()
        guard i - quote.location <= 3, i < end, text.character(at: i) == 62 else { return nil }
        i += 1
        skipSpaces()
        guard end - i >= 6, text.character(at: i) == 91, text.character(at: i + 1) == 33 else { return nil }
        i += 2
        let start = i
        while i < end && i - start <= 9 {
            let code = text.character(at: i)
            guard (65...90).contains(code) || (97...122).contains(code) else { break }
            i += 1
        }
        let name = NSRange(location: start, length: i - start)
        guard i < end, text.character(at: i) == 93, let kind = MarkdownAlert(rawValue: text.substring(with: name).uppercased()) else { return nil }
        i += 1
        skipSpaces()
        guard i == end || text.character(at: i) == 10 || text.character(at: i) == 13 else { return nil }
        return (kind, name)
    }
}
