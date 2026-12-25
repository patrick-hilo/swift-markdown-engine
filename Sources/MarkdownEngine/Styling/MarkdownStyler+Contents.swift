import AppKit

/// Marker and heading offsets always refer to the current editor string.
/// A link resolves its ordinal against the current parse, so an insertion
/// before a heading never makes an old character offset the destination.
struct ContentsSnapshot {
    struct Label: Equatable {
        let title: String
        let level: Int
    }
    let markers: [NSRange]
    let labels: [Label]
    let destinations: [Int]

    init?(text: NSString, blocks: [Block], tokens: [MarkdownToken]) {
        var ranges: [NSRange] = []
        for block in blocks where block.range.length >= 5 && block.range.length <= 12 && block.kind == .paragraph {
            guard NSMaxRange(block.range) <= text.length else { continue }
            let candidate = text.substring(with: block.range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard candidate.caseInsensitiveCompare("[toc]") == .orderedSame else { continue }
            ranges.append(text.range(of: candidate, options: .literal, range: block.range))
        }
        guard !ranges.isEmpty else { return nil }
        var entries: [Label] = []
        var targets: [Int] = []
        for token in tokens where token.kind == .heading {
            guard let level = token.markerRanges.first?.length,
                  token.contentRange.length > 0, NSMaxRange(token.contentRange) <= text.length else { continue }
            let value = Self.titleWithoutClosingHashes(text.substring(with: token.contentRange))
            guard !value.isEmpty else { continue }
            entries.append(Label(title: value, level: level))
            targets.append(token.range.location)
        }
        markers = ranges
        labels = entries
        destinations = targets
    }

    static func plainText(_ nodes: [InlineNode], in text: NSString) -> String {
        var title = ""
        for node in nodes {
            switch node {
            case .text(let range), .code(_, let range), .escape(_, let range, _), .image(_, let range, _, _),
                 .imageEmbed(_, let range, _), .wikiLink(_, let range, _, _), .inlineLatex(_, let range, _):
                title += text.substring(with: range)
            case .emphasis(_, _, _, let children), .link(_, _, _, _, let children):
                title += plainText(children, in: text)
            case .ext(let span):
                title += span.children.isEmpty ? text.substring(with: span.contentRange) : plainText(span.children, in: text)
            }
        }
        return title
    }

    static func titleWithoutClosingHashes(_ input: String) -> String {
        var value = input.trimmingCharacters(in: .whitespaces)
        if value.hasSuffix("#"), let closing = value.range(of: #"[ \t]+#+$"#, options: .regularExpression) {
            value.removeSubrange(closing)
        }
        return value
    }

    func revealedMarkers(for selection: NSRange?) -> [NSRange] {
        guard let selection, selection.location != NSNotFound else { return [] }
        return markers.filter { Self.reveals($0, selection) }
    }

    static func reveals(_ marker: NSRange, _ selection: NSRange) -> Bool {
        if selection.length > 0 { return NSIntersectionRange(marker, selection).length > 0 }
        return selection.location > marker.location && selection.location <= NSMaxRange(marker)
    }
}

extension NSAttributedString.Key {
    static let contentsLayout = NSAttributedString.Key("MarkdownContentsLayout")
}

final class ContentsLayout: NSObject {
    let labels: [ContentsSnapshot.Label]
    let size: CGSize
    let rowHeight: CGFloat
    // TextKit may draw noncontiguous fragments. Resolve rich heading
    // labels only for the rows that are drawn or hit-tested.
    private let titles = NSCache<NSNumber, NSString>()
    private let font: NSFont
    private let color: NSColor

    init(labels: [ContentsSnapshot.Label], font: NSFont, width: CGFloat, color: NSColor) {
        self.labels = labels
        titles.countLimit = 256
        self.font = font
        self.color = color
        rowHeight = ceil(max(font.ascender - font.descender + font.leading, font.pointSize) * 1.4)
        size = CGSize(width: max(1, floor(width - 1)), height: rowHeight * CGFloat(labels.count))
    }

    private func startX(_ entry: ContentsSnapshot.Label) -> CGFloat {
        min(CGFloat(max(0, entry.level - 1)) * font.pointSize * 1.3, size.width * 0.6)
    }

    private func title(at row: Int) -> NSString {
        let key = NSNumber(value: row)
        if let hit = titles.object(forKey: key) { return hit }
        let source = labels[row].title
        let result: NSString
        if source.utf8.contains(where: { "*_`[\\$".utf8.contains($0) }) {
            result = ContentsSnapshot.plainText(InlineParser.parse(source), in: source as NSString) as NSString
        } else {
            result = source as NSString
        }
        titles.setObject(result, forKey: key)
        return result
    }

    func item(at point: CGPoint) -> Int? {
        guard CGRect(origin: .zero, size: size).contains(point) else { return nil }
        let row = Int(point.y / rowHeight)
        guard labels.indices.contains(row), point.x >= startX(labels[row]) else { return nil }
        let labelWidth = title(at: row).size(withAttributes: [.font: font]).width
        return point.x < startX(labels[row]) + labelWidth + 6 ? row : nil
    }

    func visibleRows(in clip: CGRect, origin: CGPoint) -> Range<Int> {
        let region = clip.intersection(CGRect(origin: origin, size: size))
        guard !region.isNull && !region.isEmpty else { return 0..<0 }
        let lo = max(0, Int(floor((region.minY - origin.y) / rowHeight)))
        let hi = min(labels.count, Int(ceil((region.maxY - origin.y) / rowHeight)))
        return lo..<hi
    }

    func draw(at origin: CGPoint, in context: CGContext) {
        let rows = visibleRows(in: context.boundingBoxOfClipPath, origin: origin)
        guard !rows.isEmpty else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: style]
        for row in rows {
            let x = startX(labels[row])
            let y = CGFloat(row) * rowHeight + floor((rowHeight - font.ascender + font.descender) / 2)
            let rect = CGRect(x: origin.x + x, y: origin.y + y, width: size.width - x, height: rowHeight)
            title(at: row).draw(in: rect, withAttributes: attributes)
        }
    }
}

extension MarkdownStyler {
    static func styleContents(_ ctx: StylingContext, selection: NSRange) -> [StyledRange] {
        guard let snapshot = ctx.classified?.contents, !snapshot.labels.isEmpty else { return [] }
        var attrs: [StyledRange] = []
        var layout: ContentsLayout?
        for marker in snapshot.markers {
            if let scope = ctx.scopeBounds, marker.location >= scope.hi || NSMaxRange(marker) <= scope.lo { continue }
            guard NSMaxRange(marker) <= ctx.nsText.length, !ContentsSnapshot.reveals(marker, selection) else { continue }
            let value = layout ?? ContentsLayout(labels: snapshot.labels, font: ctx.baseFont,
                                                 width: effectiveContainerWidth(for: ctx), color: .linkColor)
            layout = value
            let token = MarkdownToken(kind: .extensionSpan("toc"), range: marker, contentRange: marker, markerRanges: [])
            if appendRenderedStandaloneBlock(for: token, rawContent: ctx.nsText.substring(with: marker),
                    image: nil, imageBounds: CGRect(origin: .zero, size: value.size),
                    paragraphSpacingBefore: 0, paragraphSpacing: ctx.baseDefaultLineHeight * 0.5,
                    alignment: .left, mode: .collapsedSource(markerTexts: []),
                    restyleOnWidthChange: true, ctx: ctx, attrs: &attrs) {
                attrs.append((NSRange(location: marker.location, length: 1), [.contentsLayout: value]))
            }
        }
        return attrs
    }
}

extension NativeTextView {
    func contentsItem(at point: CGPoint) -> (index: Int, location: Int)? {
        guard configuration.rendersTableOfContents, !configuration.rawSourceMode, !hasMarkedText(),
              let coordinator = delegate as? NativeTextViewCoordinator,
              let snapshot = coordinator.cachedParsedDocument?.classified.contents,
              !snapshot.labels.isEmpty, let manager = textLayoutManager else { return nil }
        let local = CGPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard let fragment = manager.textLayoutFragment(for: local) as? MarkdownTextLayoutFragment else { return nil }
        let origin = fragment.layoutFragmentFrame.origin
        guard let hit = fragment.contentsHit(at: point, origin: CGPoint(x: origin.x + textContainerOrigin.x, y: origin.y + textContainerOrigin.y)),
              snapshot.destinations.indices.contains(hit.index),
              snapshot.labels[hit.index] == hit.label else { return nil }
        return (hit.index, snapshot.destinations[hit.index])
    }

    func followContentsItem(_ event: NSEvent) -> Bool {
        guard event.clickCount == 1, event.modifierFlags.intersection([.option, .shift, .control]).isEmpty,
              let hit = contentsItem(at: convert(event.locationInWindow, from: nil)), hit.location < (textStorage?.length ?? 0)
        else { return false }
        let selection = NSRange(location: hit.location, length: 0)
        window?.makeFirstResponder(self)
        setSelectedRange(selection)
        scrollRangeToVisible(selection)
        return true
    }
}
