//
//  MarkdownTextLayoutFragment.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 12.04.26.
//
//  TextKit 2 replacement for CodeBlockLayoutManager.
//  Draws code-block backgrounds, LaTeX images, and task checkboxes
//  via NSTextLayoutFragment instead of NSLayoutManager glyph overrides.

import AppKit
import CoreText

// MARK: - Custom attribute keys for rendering overlays

extension NSAttributedString.Key {
    static let inlineImageSource = NSAttributedString.Key("MarkdownInlineImageSource")
    static let latexImage = NSAttributedString.Key("LatexRenderedImage")
    /// `TableLayout` — a measured table the fragment draws as text. Sits on the
    /// same anchor character `.latexImage` would, and is mutually exclusive
    /// with it: the two are the raster and the text form of one visual.
    static let tableLayout = NSAttributedString.Key("TableMeasuredLayout")
    static let latexBounds = NSAttributedString.Key("LatexImageBounds")
    static let latexIsBlock = NSAttributedString.Key("LatexIsBlock")
    static let latexBlockOffsetY = NSAttributedString.Key("LatexBlockOffsetY")
    static let thematicBreak = NSAttributedString.Key("ThematicBreak")
    /// String — the mark to draw CENTERED in place of the full-width rule on a
    /// line that already carries `.thematicBreak`. Absent means the rule. The
    /// styler resolves it from `configuration.thematicBreak`, so the fragment
    /// draws what it is told and never re-reads the marker character.
    static let thematicBreakMark = NSAttributedString.Key("ThematicBreakMark")
    /// CGFloat — the mark's size as a multiple of the body font. Absent = 1.
    static let thematicBreakMarkScale = NSAttributedString.Key("ThematicBreakMarkScale")
    /// Int nesting level (1-based) of a blockquote line; the fragment
    /// paints that many vertical bars in the left gutter.
    static let blockquoteLevel = NSAttributedString.Key("BlockquoteLevel")
    /// Color shared by all wrapped lines of one Markdown alert.
    static let alertBarColor = NSAttributedString.Key("MarkdownAlertBarColor")
    /// Marks a bullet-list marker char (`-`/`*`/`+`) whose glyph is hidden so
    /// the fragment can paint a `•` in its place. Set to `true`.
    static let bulletMarker = NSAttributedString.Key("BulletListMarker")
    static let orderedMarker = NSAttributedString.Key("OrderedListMarker")
    /// CGFloat — the block's natural width; presence flags it as horizontally
    /// scrollable, i.e. wider than the column it is drawn in.
    static let scrollableBlockNaturalWidth = NSAttributedString.Key("ScrollableBlockNaturalWidth")
    /// CGFloat — the width of the box a scrollable block is drawn in, which is
    /// the column width its anchor reserved. The natural width minus this is
    /// how far the block can scroll.
    static let scrollableBlockDisplayWidth = NSAttributedString.Key("ScrollableBlockDisplayWidth")
    /// Int — hash of source text; the key a scrolled block's horizontal offset
    /// is kept under in `NativeTextView.tableHorizontalScrollOffsets`.
    static let scrollableBlockSourceID = NSAttributedString.Key("ScrollableBlockSourceID")
    /// NSValue(range:) — full multi-line range of a rendered table, used to scope width-change restyles.
    static let scrollableBlockFullRange = NSAttributedString.Key("ScrollableBlockFullRange")
    /// The anchor can be indented or follow a code fence.
    static let scrollableBlockInset = NSAttributedString.Key("ScrollableBlockInset")
    static let collapsedGridLine = NSAttributedString.Key("CollapsedGridLine")
}

extension NSTextStorage {
    /// TextKit moves attributes when text changes above a block, but it does
    /// not adjust offsets stored *inside* their values. Rebase the original
    /// length on the live anchor so unrelated edits need no table restyle.
    func currentBlockRange(at anchor: Int) -> NSRange? {
        guard anchor >= 0, anchor < length,
              let original = attribute(.scrollableBlockFullRange, at: anchor, effectiveRange: nil) as? NSValue else { return nil }
        let offset = attribute(.scrollableBlockInset, at: anchor, effectiveRange: nil) as? Int ?? 0
        guard offset >= 0, offset <= anchor else { return nil }
        let start = anchor - offset
        let count = original.rangeValue.length
        guard count > offset, count <= length - start else { return nil }
        return NSRange(location: start, length: count)
    }
}

public extension NSAttributedString.Key {
    /// NSColor — a background painted across the whole LINE BOX (the line
    /// fragment's typographic bounds) instead of the glyph box AppKit's
    /// `.backgroundColor` covers. Use it for marker-style fills: a span that
    /// wraps over several lines then reads as one solid block, at any font
    /// size and with any `paragraph.lineHeightExtraSpacing`, where
    /// `.backgroundColor` leaves a gap between every pair of lines.
    ///
    /// Painted by `MarkdownTextLayoutFragment`, so it renders in the editor
    /// only — table cells draw their own text and fall back to
    /// `.backgroundColor` (see `MarkdownStyler+Tables`).
    static let markdownBlockBackground = NSAttributedString.Key("MarkdownBlockBackground")
}

final class MarkdownTextLayoutFragment: NSTextLayoutFragment {

    /// Horizontal space (points) each blockquote nesting level occupies —
    /// shared so the styler's text indent and the painted bars line up.
    static let blockquoteIndentPerLevel: CGFloat = 18
    static let blockquoteBarWidth: CGFloat = 3

    /// Strip below an overlay block for the legacy-small scroller (~11pt) + buffer.
    static let scrollableBlockScrollerStrip: CGFloat = 14

    // MARK: - FB15131180

    /// Maps to TextKit-2's private `extraLineFragmentAttributes` selector so we can pin the trailing extra-line metrics to body font; otherwise a trailing heading paragraph inflates `usageBoundsForTextContainer` by ~30pt when the caret enters it. Pattern from STTextView.
    @objc(extraLineFragmentAttributes)
    dynamic var stExtraLineFragmentAttributes: NSDictionary?

    // MARK: - Rendering surface

    /// Extend rendering bounds for code-block backgrounds (full container width)
    /// and block images drawn below text via paragraphSpacing.
    override var renderingSurfaceBounds: CGRect {
        var bounds = super.renderingSurfaceBounds
        // Task checkboxes too: the box draws left of the first glyph (marker
        // slot), outside the default text surface — TextKit would clip it.
        if hasCodeBlockBackground || hasThematicBreak || hasBlockquote || hasTaskCheckbox {
            let containerWidth = textLayoutManager?.textContainer?.size.width ?? bounds.width
            // Extend left to container edge
            bounds.origin.x = -layoutFragmentFrame.origin.x
            bounds.size.width = containerWidth
        }
        // Extend bounds to cover block images that render below the text line
        // (visibleSource mode uses paragraphSpacing to create space for the image).
        for rect in blockImageRects(at: .zero) {
            bounds = bounds.union(rect)
        }
        // Line-box fills are taller than the glyphs they sit behind.
        for fill in blockBackgroundFills(at: .zero) {
            bounds = bounds.union(fill.rect)
        }
        // Find bubbles reach a little past their glyphs.
        for fill in findHighlightFills(at: .zero) {
            bounds = bounds.union(Self.findBubble(fill.rect).bounds)
        }
        return bounds
    }

    // MARK: - Drawing

    override func draw(at point: CGPoint, in context: CGContext) {
        // 1. Code-block backgrounds (behind text)
        drawCodeBlockBackground(at: point, in: context)

        // 1b. Line-box fills (`==highlight==` and friends), behind text
        drawBlockBackgrounds(at: point, in: context)

        // 1c. Find matches, behind text: every match softly, the current one stronger
        drawFindHighlights(at: point, in: context)

        // 2. LaTeX images (behind text — hidden markers are invisible anyway)
        drawLatexImages(at: point, in: context)

        // 3. Normal text
        super.draw(at: point, in: context)

        // 4. Task checkboxes (on top of hidden [ ]/[x] markers)
        drawTaskCheckboxes(at: point, in: context)

        // 4b. Bullet glyphs (on top of hidden -/*/+ markers)
        drawBulletMarkers(at: point, in: context)
        drawOrderedMarkers(at: point, in: context)

        // 5. Thematic breaks (full-width line, painted last so it doesn't
        //    fight with anything that already drew at the line's center)
        drawThematicBreaks(at: point, in: context)

        // 6. Blockquote bars (left gutter, behind nothing — text is indented)
        drawBlockquoteBars(at: point, in: context)
    }

    // MARK: - Helpers

    /// NSRange in the document for this fragment's content.
    private var fragmentNSRange: NSRange? {
        guard let tcs = textLayoutManager?.textContentManager as? NSTextContentStorage else { return nil }
        let start = tcs.offset(from: tcs.documentRange.location, to: rangeInElement.location)
        let end = tcs.offset(from: tcs.documentRange.location, to: rangeInElement.endLocation)
        guard start != NSNotFound, end != NSNotFound, end > start else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private var textStorage: NSTextStorage? {
        (textLayoutManager?.textContentManager as? NSTextContentStorage)?.textStorage
    }

    /// Returns the drawing position for a character at `docIndex` (document-level NSRange location).
    /// `point` is the draw origin passed to `draw(at:in:)`.
    private func drawPosition(forDocumentCharAt docIndex: Int, point: CGPoint) -> (x: CGFloat, baselineY: CGFloat, lineHeight: CGFloat)? {
        guard let fragRange = fragmentNSRange else { return nil }
        let localIndex = docIndex - fragRange.location
        guard localIndex >= 0 else { return nil }

        // NSTextLineFragment.typographicBounds.origin.y is already relative to the
        // parent layout fragment, so we use it directly — accumulating per-line
        // heights would double-count the inter-line offset on wrapped lines.
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            if localIndex >= lr.location && localIndex < lr.location + lr.length {
                let charPos = lineFragment.locationForCharacter(at: localIndex)
                let tb = lineFragment.typographicBounds
                return (
                    x: point.x + tb.origin.x + charPos.x,
                    baselineY: point.y + tb.origin.y + charPos.y,
                    lineHeight: tb.height
                )
            }
        }
        return nil
    }

    /// Typographic bounds of the line fragment containing `localIndex`
    /// (index relative to the fragment, not the document).
    private func lineBounds(forLocalIndex localIndex: Int, point: CGPoint) -> CGRect? {
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            if localIndex >= lr.location && localIndex < lr.location + lr.length {
                let tb = lineFragment.typographicBounds
                return CGRect(x: point.x + lineFragment.glyphOrigin.x + tb.origin.x,
                              y: point.y + tb.origin.y,
                              width: tb.width,
                              height: tb.height)
            }
        }
        return nil
    }

    // MARK: - Code Block Background

    private var hasCodeBlockBackground: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        let bgColor = ts.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor
        guard let bgColor else { return false }
        return isCodeBlockBackgroundColor(bgColor)
    }

    private var hasThematicBreak: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        var found = false
        ts.enumerateAttribute(.thematicBreak, in: range, options: []) { value, _, stop in
            if value as? Bool == true {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private var hasBlockquote: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        var found = false
        ts.enumerateAttribute(.blockquoteLevel, in: range, options: []) { value, _, stop in
            if value is Int {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private var hasTaskCheckbox: Bool {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return false }
        var found = false
        ts.enumerateAttribute(.taskCheckbox, in: range, options: []) { value, _, stop in
            if value is Bool {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    private func drawCodeBlockBackground(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        // Only fenced code-block fragments get the full-width fill (first char must carry the code background).
        guard let color = ts.attribute(.backgroundColor, at: range.location, effectiveRange: nil) as? NSColor,
              isCodeBlockBackgroundColor(color) else { return }

        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width

        var effectiveHeight = layoutFragmentFrame.height
        if textLineFragments.count > 1,
           let lastLF = textLineFragments.last,
           lastLF.characterRange.length == 0 {
            effectiveHeight -= lastLF.typographicBounds.height
        }

        let scale = textLayoutManager?.textContainer?.textView?.window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let rawY = point.y
        let rawMaxY = point.y + effectiveHeight
        let snappedY = floor(rawY * scale) / scale
        let snappedMaxY = ceil(rawMaxY * scale) / scale

        // Fill the block across the column, then the selection on top of it. The
        // fragment draws above the text view's own selection, so a selection the
        // fill merely left uncovered stayed hidden wherever AppKit painted the glyph
        // background, and the cut-outs left dark seams between selected lines.
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        let bgRect = CGRect(
            x: point.x - layoutFragmentFrame.origin.x,
            y: snappedY,
            width: containerWidth,
            height: snappedMaxY - snappedY
        )
        // The attribute carries the block colour without alpha; see `styleCodeBlock`.
        color.withAlphaComponent(1).setFill()
        NSBezierPath(rect: bgRect).fill()

        var selectionRects = selectionRectsInDrawCoordinates(drawPoint: point)
            .map { $0.intersection(bgRect) }
            .filter { !$0.isEmpty }
            .sorted { $0.minY < $1.minY }
        guard !selectionRects.isEmpty else { return }
        // A segment covers the glyph line only; reach the fragment's edges on its first and
        // last line so selected lines join up like the block fill instead of leaving bands.
        let lineHeight = textLineFragments.first?.typographicBounds.height ?? 0
        if let first = selectionRects.first, first.minY - snappedY < lineHeight {
            selectionRects[0] = CGRect(x: first.minX, y: snappedY, width: first.width, height: first.maxY - snappedY)
        }
        if let last = selectionRects.last, snappedMaxY - last.maxY < lineHeight {
            selectionRects[selectionRects.count - 1] = CGRect(x: last.minX, y: last.minY,
                                                              width: last.width, height: snappedMaxY - last.minY)
        }
        selectionColor.setFill()
        for rect in selectionRects { NSBezierPath(rect: rect).fill() }
    }

    /// The text view's selection colour: emphasized while it has the focus in the key window.
    private var selectionColor: NSColor {
        guard let textView = textLayoutManager?.textContainer?.textView,
              let window = textView.window,
              window.isKeyWindow, window.firstResponder === textView else {
            return .unemphasizedSelectedTextBackgroundColor
        }
        return (textView.selectedTextAttributes[.backgroundColor] as? NSColor) ?? .selectedTextBackgroundColor
    }

    /// Active text-selection rectangles intersecting this fragment, one per line
    /// segment, in the draw-relative coordinates of `drawCodeBlockBackground`.
    private func selectionRectsInDrawCoordinates(drawPoint: CGPoint) -> [CGRect] {
        guard let tlm = textLayoutManager else { return [] }
        var rects: [CGRect] = []

        let dx = drawPoint.x - layoutFragmentFrame.origin.x
        let dy = drawPoint.y - layoutFragmentFrame.origin.y
        let myRange = self.rangeInElement

        for selection in tlm.textSelections {
            for textRange in selection.textRanges {
                let interStart = textRange.location.compare(myRange.location) == .orderedAscending
                    ? myRange.location : textRange.location
                let interEnd = textRange.endLocation.compare(myRange.endLocation) == .orderedDescending
                    ? myRange.endLocation : textRange.endLocation
                guard interStart.compare(interEnd) == .orderedAscending,
                      let intersection = NSTextRange(location: interStart, end: interEnd) else { continue }

                tlm.enumerateTextSegments(in: intersection, type: .selection, options: []) { _, segFrame, _, _ in
                    rects.append(segFrame.offsetBy(dx: dx, dy: dy))
                    return true
                }
            }
        }
        return rects
    }

    private func isCodeBlockBackgroundColor(_ color: NSColor) -> Bool {
        let highlighter = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.services.syntaxHighlighter
            ?? PlainTextSyntaxHighlighter()
        let currentBg = highlighter.backgroundColor()
        guard let colorRGB = color.usingColorSpace(.deviceRGB),
              let currentBgRGB = currentBg.usingColorSpace(.deviceRGB) else { return false }
        let tolerance: CGFloat = 0.03
        return abs(colorRGB.redComponent - currentBgRGB.redComponent) < tolerance &&
               abs(colorRGB.greenComponent - currentBgRGB.greenComponent) < tolerance &&
               abs(colorRGB.blueComponent - currentBgRGB.blueComponent) < tolerance
    }

    // MARK: - Line-Box Backgrounds

    /// Fill rects for every `.markdownBlockBackground` run in this fragment,
    /// one per line the run touches, relative to `point`.
    ///
    /// Each rect spans the line fragment's full typographic bounds — the same
    /// box the blockquote bars use, which is why a run of them reads as one
    /// continuous shape. AppKit's own `.backgroundColor` fill is the glyph box
    /// instead (ascent + descent), so it falls short of the line height by the
    /// leading plus `paragraph.lineHeightExtraSpacing` and a wrapped highlight
    /// comes out as stacked bands.
    func blockBackgroundFills(at point: CGPoint) -> [(rect: CGRect, color: NSColor)] {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var fills: [(rect: CGRect, color: NSColor)] = []
        ts.enumerateAttribute(.markdownBlockBackground, in: range, options: []) { value, attrRange, _ in
            guard let color = value as? NSColor else { return }
            for rect in lineRects(forDocumentRange: attrRange, at: point) {
                fills.append((rect: rect, color: color))
            }
        }
        return fills
    }

    /// One rect per line fragment `docRange` touches, spanning the line's full
    /// typographic height, relative to `point`.
    private func lineRects(forDocumentRange docRange: NSRange, at point: CGPoint) -> [CGRect] {
        guard let range = fragmentNSRange else { return [] }
        let local = NSRange(location: docRange.location - range.location, length: docRange.length)
        var rects: [CGRect] = []
        for lineFragment in textLineFragments {
            let lineRange = lineFragment.characterRange
            let hit = NSIntersectionRange(lineRange, local)
            guard hit.length > 0 else { continue }
            let tb = lineFragment.typographicBounds
            let startX = lineFragment.locationForCharacter(at: hit.location).x
            // A run reaching the line's end fills to the line's own width:
            // the index one past the line belongs to the next fragment, and
            // asking this one for it is undefined.
            let reachesEnd = hit.location + hit.length >= lineRange.location + lineRange.length
            let endX = reachesEnd
                ? tb.width
                : lineFragment.locationForCharacter(at: hit.location + hit.length).x
            guard endX > startX else { continue }
            rects.append(CGRect(x: point.x + tb.origin.x + startX,
                                y: point.y + tb.origin.y,
                                width: endX - startX,
                                height: tb.height))
        }
        return rects
    }

    // MARK: - Find Highlights

    /// Fill rects for the text view's find matches in this fragment, one per
    /// line a match touches, relative to `point`. A rendered table is one
    /// fragment whose source is collapsed behind the drawn cells, so its matches
    /// are painted through the cell text (`highlightedTableCell`) and skipped here.
    func findHighlightFills(at point: CGPoint) -> [(rect: CGRect, isCurrent: Bool)] {
        guard let view = textLayoutManager?.textContainer?.textView as? NativeTextView,
              !view.findRanges.isEmpty,
              let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var hasTable = false
        ts.enumerateAttribute(.tableLayout, in: range, options: []) { value, _, stop in
            if value is TableLayout { hasTable = true; stop.pointee = true }
        }
        guard !hasTable else { return [] }
        var fills: [(rect: CGRect, isCurrent: Bool)] = []
        for match in view.findRanges {
            let hit = NSIntersectionRange(match, range)
            guard hit.length > 0 else { continue }
            let isCurrent = view.findCurrent == match
            for rect in lineRects(forDocumentRange: hit, at: point) {
                fills.append((rect: rect, isCurrent: isCurrent))
            }
        }
        return fills
    }

    /// The bubble drawn for one find fill: a hair wider than the glyphs, rounded.
    static func findBubble(_ rect: CGRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: 0), xRadius: 2, yRadius: 2)
    }

    private func drawFindHighlights(at point: CGPoint, in context: CGContext) {
        let fills = findHighlightFills(at: point)
        guard !fills.isEmpty,
              let theme = (textLayoutManager?.textContainer?.textView as? NativeTextView)?.configuration.theme else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        // Other matches share the table cells' alpha; the current one is drawn
        // as the theme gives it and gets a solid outline so it stands out from
        // the others even where the theme's fill is translucent.
        for fill in fills where !fill.isCurrent {
            theme.findMatchHighlight.withAlphaComponent(0.35).setFill()
            Self.findBubble(fill.rect).fill()
        }
        for fill in fills where fill.isCurrent {
            let bubble = Self.findBubble(fill.rect)
            theme.findCurrentMatchHighlight.setFill()
            bubble.fill()
            theme.findCurrentMatchHighlight.withAlphaComponent(1).setStroke()
            bubble.lineWidth = 1
            bubble.stroke()
        }
    }

    private func drawBlockBackgrounds(at point: CGPoint, in context: CGContext) {
        let fills = blockBackgroundFills(at: point)
        guard !fills.isEmpty else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        for fill in fills {
            fill.color.setFill()
            NSBezierPath(rect: fill.rect).fill()
        }
    }

    // MARK: - LaTeX / Block Image Helpers

    func contentsHit(at location: CGPoint, origin: CGPoint) -> (index: Int, label: ContentsSnapshot.Label)? {
        guard let storage = textStorage, let range = fragmentNSRange else { return nil }
        var result: (Int, ContentsSnapshot.Label)?
        storage.enumerateAttribute(.contentsLayout, in: range) { value, anchor, stop in
            guard let layout = value as? ContentsLayout,
                  let rect = blockImageDrawRect(attrRange: anchor, imageBounds: CGRect(origin: .zero, size: layout.size),
                                                blockOffsetY: nil, point: origin) else { return }
            let point = CGPoint(x: location.x - rect.minX, y: location.y - rect.minY)
            if let index = layout.item(at: point) {
                result = (index, layout.labels[index])
                stop.pointee = true
            }
        }
        return result
    }

    /// Compute the draw rect for a block image at `attrRange` using `point` as
    /// the draw origin.  Shared by `drawLatexImages` and `blockImageRects` so
    /// bounds and rendering stay in sync.
    private func blockImageDrawRect(
        attrRange: NSRange,
        imageBounds: CGRect,
        blockOffsetY: CGFloat?,
        point: CGPoint
    ) -> CGRect? {
        guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return nil }
        let fragLocation = fragmentNSRange?.location ?? 0
        let localStart = attrRange.location - fragLocation
        let localLast = max(localStart, localStart + attrRange.length - 1)
        let firstLb = lineBounds(forLocalIndex: localStart, point: point)
        // For a wrapped source span (e.g. a long `![alt](url)` that wraps in
        // a narrow window), anchor to the LAST line's maxY so the image
        // doesn't paint over subsequent wrapped lines of its own source.
        let lastLb = lineBounds(forLocalIndex: localLast, point: point) ?? firstLb
        let lineHeight = firstLb?.height ?? pos.lineHeight
        let firstLineMinY = firstLb?.origin.y ?? (pos.baselineY - lineHeight)
        let lastLineMaxY = (lastLb?.origin.y ?? firstLineMinY) + (lastLb?.height ?? lineHeight)

        let yPosition: CGFloat
        if let blockOffsetY {
            // Backward-compatible interpretation: `blockOffsetY` is the gap
            // from the FIRST line's top to the image's top (= baseLineHeight
            // + imageGap on a single-line source). Re-anchor to the last
            // line by subtracting one line height, leaving the same single-
            // line geometry intact while pushing the image down by one
            // extra line per wrap.
            yPosition = lastLineMaxY + blockOffsetY - lineHeight
        } else {
            yPosition = firstLineMinY + (lineHeight - imageBounds.height) / 2
        }
        var x = pos.x
        if let view = textLayoutManager?.textContainer?.textView as? NativeTextView,
           view.configuration.tablesUseAvailableWidth,
           textStorage?.attribute(.scrollableBlockFullRange, at: attrRange.location, effectiveRange: nil) != nil,
           let width = view.textContainer?.size.width {
            x -= max(0, (imageBounds.width - width) / 2)
        }
        return CGRect(x: x, y: yPosition,
                       width: imageBounds.width, height: imageBounds.height)
    }

    /// Returns the rects of all block images in this fragment, relative to
    /// `point`.  Used by `renderingSurfaceBounds` (with `.zero`) to extend
    /// the surface so images drawn in paragraphSpacing aren't clipped.
    private func blockImageRects(at point: CGPoint) -> [CGRect] {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var rects: [CGRect] = []
        // An anchor carries a bitmap or a measured layout, never both, so the
        // two walks cannot report the same block twice.
        for key in [NSAttributedString.Key.latexImage, .tableLayout] {
            ts.enumerateAttribute(key, in: range, options: []) { value, attrRange, _ in
                let isVisual = key == .latexImage ? value is NSImage : value is TableLayout
                guard isVisual else { return }
                let isBlock = ts.attribute(.latexIsBlock, at: attrRange.location, effectiveRange: nil) as? Bool ?? false
                guard isBlock else { return }
                let boundsVal = ts.attribute(.latexBounds, at: attrRange.location, effectiveRange: nil) as? NSValue
                var imageBounds = boundsVal?.rectValue ?? .zero
                let natural = ts.attribute(.scrollableBlockNaturalWidth, at: attrRange.location, effectiveRange: nil) as? CGFloat
                if natural != nil {
                    // A scrollable block is wider than its column but is drawn
                    // clipped to it, so the surface must stay at the box's size —
                    // reporting the natural width here would make the rendering
                    // surface reach past the container.
                    guard let display = ts.attribute(.scrollableBlockDisplayWidth, at: attrRange.location, effectiveRange: nil) as? CGFloat
                    else { return }
                    imageBounds.size.width = display
                    imageBounds.size.height += Self.scrollableBlockScrollerStrip
                }
                let blockOffsetY = ts.attribute(.latexBlockOffsetY, at: attrRange.location, effectiveRange: nil) as? CGFloat
                if let rect = blockImageDrawRect(attrRange: attrRange, imageBounds: imageBounds, blockOffsetY: blockOffsetY, point: point) {
                    rects.append(rect)
                }
            }
        }
        return rects
    }

    // MARK: - LaTeX Images

    // Hit testing and painting must agree even when the editor reserves
    // extra paragraph space above a scaled image. This also covers inline
    // graphics, whose origin is relative to the baseline.
    private func imageRect(_ image: NSImage, in ts: NSTextStorage, range: NSRange, origin: CGPoint) -> CGRect? {
        let start = range.location
        let box = ts.attribute(.latexBounds, at: start, effectiveRange: nil) as? NSValue
        let bounds = box?.rectValue ?? CGRect(origin: .zero, size: image.size)
        if ts.attribute(.latexIsBlock, at: start, effectiveRange: nil) as? Bool == true {
            let offset = ts.attribute(.latexBlockOffsetY, at: start, effectiveRange: nil) as? CGFloat
            return blockImageDrawRect(attrRange: range, imageBounds: bounds, blockOffsetY: offset, point: origin)
        }
        guard let pos = drawPosition(forDocumentCharAt: start, point: origin) else { return nil }
        return CGRect(x: pos.x, y: pos.baselineY + bounds.origin.y - bounds.height,
                      width: bounds.width, height: bounds.height)
    }

    /// The caller checks whether the anchor belongs to a Markdown image.
    /// Formulae also use this renderer.
    func imageAnchor(at point: CGPoint, origin: CGPoint) -> Int? {
        guard let storage = textStorage, let range = fragmentNSRange else { return nil }
        var anchor: Int?
        storage.enumerateAttribute(.latexImage, in: range) { value, span, stop in
            guard let image = value as? NSImage,
                  let rect = imageRect(image, in: storage, range: span, origin: origin),
                  rect.contains(point) else { return }
            anchor = span.location
            stop.pointee = true
        }
        return anchor
    }

    private func drawLatexImages(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        ts.enumerateAttribute(.latexImage, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, let image = value as? NSImage else { return }

            guard let drawRect = imageRect(image, in: ts, range: attrRange, origin: point) else { return }
            image.draw(in: drawRect)
        }

        ts.enumerateAttribute(.contentsLayout, in: range) { [weak self] value, anchor, _ in
            guard let self, let layout = value as? ContentsLayout,
                  let rect = self.blockImageDrawRect(attrRange: anchor, imageBounds: CGRect(origin: .zero, size: layout.size),
                                                     blockOffsetY: nil, point: point) else { return }
            layout.draw(at: rect.origin, in: context)
        }
        drawTableLayouts(in: ts, range: range, at: point)
    }

    /// One horizontally scrollable block in this fragment — today always a
    /// table that is wider than the column it sits in.
    ///
    /// `box` is the area the block is drawn in: the column's width, and the
    /// block's height plus the scroller strip, in the same coordinate space as
    /// the `point` the query was made with. The content inside it is wider;
    /// `maxOffset` is how far it can be pushed left.
    struct ScrollableBlockBox {
        let sourceID: Int
        let box: CGRect
        let naturalWidth: CGFloat

        var displayWidth: CGFloat { box.width }
        /// Largest horizontal offset that still leaves the block's right edge
        /// flush with the box.
        var maxOffset: CGFloat { max(0, naturalWidth - box.width) }
        /// The strip along the bottom of the box that carries the scroller.
        var scrollerStrip: CGRect {
            CGRect(x: box.minX,
                   y: box.maxY - MarkdownTextLayoutFragment.scrollableBlockScrollerStrip,
                   width: box.width,
                   height: MarkdownTextLayoutFragment.scrollableBlockScrollerStrip)
        }
    }

    /// Every scrollable block in this fragment, with the box it is drawn in.
    ///
    /// `point` is the fragment origin the caller works in, exactly as in
    /// `draw(at:in:)`: pass the fragment frame's origin in view coordinates to
    /// get boxes in view coordinates, or `.zero` for fragment-local ones. The
    /// drawing, the rendering surface and the text view's scroll-wheel hit test
    /// all read their geometry from here, so they cannot drift apart.
    func scrollableBlockBoxes(at point: CGPoint) -> [ScrollableBlockBox] {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var boxes: [ScrollableBlockBox] = []
        // Only a measured table can be wider than its column; LaTeX blocks and
        // images never carry the scrollable attributes.
        ts.enumerateAttribute(.tableLayout, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, let layout = value as? TableLayout,
                  let box = self.scrollableBlockBox(
                      in: ts, attrRange: attrRange, point: point, naturalHeight: layout.size.height
                  ) else { return }
            boxes.append(box)
        }
        return boxes
    }

    /// The box for one anchor, or nil when the block is narrow enough to sit in
    /// the column and needs no scrolling.
    private func scrollableBlockBox(
        in ts: NSTextStorage,
        attrRange: NSRange,
        point: CGPoint,
        naturalHeight: CGFloat
    ) -> ScrollableBlockBox? {
        guard let natural = ts.attribute(.scrollableBlockNaturalWidth, at: attrRange.location, effectiveRange: nil) as? CGFloat,
              let display = ts.attribute(.scrollableBlockDisplayWidth, at: attrRange.location, effectiveRange: nil) as? CGFloat,
              let sourceID = ts.attribute(.scrollableBlockSourceID, at: attrRange.location, effectiveRange: nil) as? Int
        else { return nil }
        // The line reserves the block plus the scroller strip; asking for that
        // height puts the box's top at the line's top, with the strip below the
        // block instead of split above and below it.
        let boxBounds = CGRect(x: 0, y: 0,
                               width: display,
                               height: naturalHeight + Self.scrollableBlockScrollerStrip)
        let blockOffsetY = ts.attribute(.latexBlockOffsetY, at: attrRange.location, effectiveRange: nil) as? CGFloat
        guard let box = blockImageDrawRect(
            attrRange: attrRange, imageBounds: boxBounds, blockOffsetY: blockOffsetY, point: point
        ) else { return nil }
        return ScrollableBlockBox(sourceID: sourceID, box: box, naturalWidth: natural)
    }

    /// The offset the text view keeps for `sourceID`, clamped to the box.
    private func horizontalOffset(for scrollable: ScrollableBlockBox) -> CGFloat {
        let stored = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .tableHorizontalScrollOffsets[scrollable.sourceID] ?? 0
        return min(scrollable.maxOffset, max(0, stored))
    }

    /// Draws every measured table in this fragment as text.
    ///
    /// The geometry is exactly `drawLatexImages`': the anchor character carries
    /// `.latexBounds`, so a table occupies the same rect a block image would.
    /// Nothing is cached per pixel — the
    /// cells are laid out from their attributed strings on every draw, which is
    /// what keeps a document's table memory proportional to its text.
    ///
    /// A table wider than its column is drawn the same way, shifted by the
    /// offset the text view keeps for it and clipped to its box, with a drawn
    /// scroller along the bottom. That replaces the `NSScrollView` those tables
    /// used to be hosted in, and with it the bitmap each of them needed.
    private func drawTableLayouts(in ts: NSTextStorage, range: NSRange, at point: CGPoint) {
        ts.enumerateAttribute(.tableLayout, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, let layout = value as? TableLayout else { return }

            let full = ts.currentBlockRange(at: attrRange.location) ?? attrRange
            let view = self.textLayoutManager?.textContainer?.textView as? NativeTextView
            let decorate = view?.tableCellDecorator(in: full)
            if let scrollable = self.scrollableBlockBox(
                in: ts, attrRange: attrRange, point: point, naturalHeight: layout.size.height
            ) {
                let offset = self.horizontalOffset(for: scrollable)
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: scrollable.box).setClip()
                layout.draw(at: scrollable.box.origin, horizontalOffset: offset, clip: scrollable.box, decorate: decorate)
                NSGraphicsContext.restoreGraphicsState()
                Self.drawScroller(for: scrollable, offset: offset)
                return
            }

            let boundsVal = ts.attribute(.latexBounds, at: attrRange.location, effectiveRange: nil) as? NSValue
            let imageBounds = boundsVal?.rectValue ?? CGRect(origin: .zero, size: layout.size)
            let blockOffsetY = ts.attribute(.latexBlockOffsetY, at: attrRange.location, effectiveRange: nil) as? CGFloat
            guard let drawRect = blockImageDrawRect(
                attrRange: attrRange,
                imageBounds: imageBounds,
                blockOffsetY: blockOffsetY,
                point: point
            ) else { return }
            layout.draw(at: drawRect.origin, decorate: decorate)
        }
    }

    /// The scroller under a wide block: a pill as long a share of the strip as
    /// the box is of the content, at the position the offset puts it.
    ///
    /// Same look as the `NSScroller` subclass the overlay supplied — 5 pt
    /// thick, `secondaryLabelColor` at 30 %, no track — so a table that moved
    /// from the overlay to the text path keeps its appearance.
    static func drawScroller(for scrollable: ScrollableBlockBox, offset: CGFloat) {
        guard scrollable.maxOffset > 0.5 else { return }
        let track = scrollerTrack(for: scrollable)
        guard track.width > 1, track.height > 1 else { return }
        let knobWidth = scrollerKnobWidth(for: scrollable)
        let travel = max(0, track.width - knobWidth)
        let progress = min(1, max(0, offset / scrollable.maxOffset))
        let knob = CGRect(x: track.minX + travel * progress, y: track.minY,
                          width: knobWidth, height: track.height)
        NSColor.secondaryLabelColor.withAlphaComponent(0.3).setFill()
        NSBezierPath(roundedRect: knob, xRadius: knob.height / 2, yRadius: knob.height / 2).fill()
    }

    /// Thickness of the scroller pill.
    static let scrollerThickness: CGFloat = 5

    /// The band the knob travels in. Shared with the text view so a drag lands
    /// the knob exactly where the drawing puts it.
    static func scrollerTrack(for scrollable: ScrollableBlockBox) -> CGRect {
        let strip = scrollable.scrollerStrip
        return strip.insetBy(dx: 2, dy: max(0, (strip.height - scrollerThickness) / 2))
    }

    /// The knob is as long a share of the track as the box is of the content.
    static func scrollerKnobWidth(for scrollable: ScrollableBlockBox) -> CGFloat {
        let visibleShare = min(1, scrollable.displayWidth / scrollable.naturalWidth)
        return max(scrollerThickness * 2, scrollerTrack(for: scrollable).width * visibleShare)
    }

    // MARK: - Thematic Breaks (---, ***, ___)

    /// One thematic-break line's decoration. `mark == nil` is the default
    /// rule and `rect` is the band to fill; otherwise `rect` is the box the
    /// mark string draws into, already centered in the text container.
    /// `rect` is what the reader sees: the rule's band, or the mark's INK box
    /// (not its layout box — see `ThematicBreakStyle.Mark`). `drawOrigin` is
    /// where the string is actually drawn to land that ink there.
    struct ThematicBreakDecoration {
        let rect: CGRect
        let mark: String?
        let font: NSFont
        let drawOrigin: CGPoint
    }

    /// Geometry for every thematic break in this fragment, in the same
    /// fragment-local space `draw(at:)` works in. Split out from the drawing so
    /// centering is assertable headlessly, the way `blockBackgroundFills(at:)`
    /// is — nothing here touches a graphics context.
    ///
    /// The rule spans the full container width regardless of how many source
    /// characters produced it, so a 3-char `---` matches an 80-char one. A mark
    /// is measured in the view's BASE font, not the run's: the run carries the
    /// hidden-marker styling that makes the source characters invisible.
    func thematicBreakDecorations(at point: CGPoint) -> [ThematicBreakDecoration] {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return [] }
        var hasThematic = false
        ts.enumerateAttribute(.thematicBreak, in: range, options: []) { value, _, stop in
            if value as? Bool == true {
                hasThematic = true
                stop.pointee = true
            }
        }
        guard hasThematic else { return [] }

        let containerWidth = textLayoutManager?.textContainer?.size.width ?? layoutFragmentFrame.width
        let textView = textLayoutManager?.textContainer?.textView
        let font = (textView as? NativeTextView)?.baseFont
            ?? textView?.font
            ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let containerX = point.x - layoutFragmentFrame.origin.x

        // Walk each line fragment in this layout fragment and decorate those
        // whose first character carries the marker. (HR tokens are always
        // single-line, but the loop is robust if a future caller ever stacks
        // several rules in one paragraph.)
        var out: [ThematicBreakDecoration] = []
        let fragLocation = range.location
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            let docStart = fragLocation + lr.location
            // TextKit 2 appends a synthetic trailing empty line fragment whose
            // characterRange lands at exactly `tsLen` — `attribute(at:)` needs
            // a strictly in-bounds index, so skip the sentinel.
            guard docStart < ts.length else { continue }
            guard ts.attribute(.thematicBreak, at: docStart, effectiveRange: nil) as? Bool == true else { continue }
            let tb = lineFragment.typographicBounds

            if let mark = ts.attribute(.thematicBreakMark, at: docStart, effectiveRange: nil) as? String,
               !mark.isEmpty {
                let scale = (ts.attribute(.thematicBreakMarkScale, at: docStart, effectiveRange: nil) as? CGFloat) ?? 1
                let markFont = scale == 1
                    ? font
                    : NSFont(descriptor: font.fontDescriptor, size: font.pointSize * scale) ?? font
                let attrs: [NSAttributedString.Key: Any] = [.font: markFont]
                let layoutSize = (mark as NSString).size(withAttributes: attrs)
                let lineCenterY = point.y + tb.origin.y + tb.height / 2

                // Ink bounds relative to the baseline, y up. Centering on this
                // rather than on the layout box is what keeps a high-drawn
                // glyph like `*` optically centered as the scale grows.
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: mark, attributes: attrs)
                )
                let ink = CTLineGetImageBounds(line, nil)
                let inkIsUsable = !ink.isNull && ink.height > 0

                // Flipped context: y grows downward, so ink that sits ABOVE the
                // baseline lands at `baseline - ink.maxY`.
                let baselineY = inkIsUsable
                    ? lineCenterY + ink.midY
                    : lineCenterY - layoutSize.height / 2 + markFont.ascender
                // Centered on ink horizontally too: a mark's advance width
                // includes side bearings that need not be symmetric, so
                // centering the layout box can leave the ink visibly off-axis.
                let layoutX = inkIsUsable
                    ? containerX + containerWidth / 2 - ink.midX
                    : containerX + (containerWidth - layoutSize.width) / 2
                let inkRect = CGRect(
                    x: inkIsUsable ? layoutX + ink.minX : layoutX,
                    y: inkIsUsable ? baselineY - ink.maxY : lineCenterY - layoutSize.height / 2,
                    width: inkIsUsable ? ink.width : layoutSize.width,
                    height: inkIsUsable ? ink.height : layoutSize.height
                )
                out.append(ThematicBreakDecoration(
                    rect: inkRect,
                    mark: mark,
                    font: markFont,
                    drawOrigin: CGPoint(x: layoutX, y: baselineY - markFont.ascender)
                ))
            } else {
                // tb.origin.y is already relative to this layout fragment.
                let centerY = point.y + tb.origin.y + tb.height / 2
                out.append(ThematicBreakDecoration(
                    rect: CGRect(x: containerX, y: centerY - 0.5, width: containerWidth, height: 1),
                    mark: nil,
                    font: font,
                    drawOrigin: CGPoint(x: containerX, y: centerY - 0.5)
                ))
            }
        }
        return out
    }

    /// Paint what `thematicBreakDecorations(at:)` worked out: a full-width rule,
    /// or the configured mark centered in the container.
    private func drawThematicBreaks(at point: CGPoint, in context: CGContext) {
        let decorations = thematicBreakDecorations(at: point)
        guard !decorations.isEmpty else { return }

        let theme = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.theme ?? .default

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        let ruleColor = theme.strikethroughColor.withAlphaComponent(0.4)
        for decoration in decorations {
            guard let mark = decoration.mark else {
                ruleColor.setFill()
                NSBezierPath(rect: decoration.rect).fill()
                continue
            }
            // Ink, not a hairline: the rule colour is deliberately faint and
            // reads as a smudge on glyphs, so a mark takes the muted text
            // colour the blockquote bars and hidden markers already use.
            (mark as NSString).draw(
                at: decoration.drawOrigin,
                withAttributes: [.font: decoration.font, .foregroundColor: theme.mutedText]
            )
        }
    }

    // MARK: - Blockquote Bars

    /// Paint `level` vertical bars in the left gutter of every line that
    /// carries `.blockquoteLevel`. Each line paints its own segment, so a
    /// run of quote lines reads as one continuous bar.
    private func drawBlockquoteBars(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }
        var anyLevel = false
        ts.enumerateAttribute(.blockquoteLevel, in: range, options: []) { value, _, stop in
            if value is Int { anyLevel = true; stop.pointee = true }
        }
        guard anyLevel else { return }

        let theme = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.theme ?? .default
        let indentPerLevel = Self.blockquoteIndentPerLevel
        let barWidth = Self.blockquoteBarWidth

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext
        let ordinary = theme.mutedText.withAlphaComponent(0.5)

        let fragLocation = fragmentNSRange?.location ?? 0
        let leftEdge = point.x - layoutFragmentFrame.origin.x
        for lineFragment in textLineFragments {
            let lr = lineFragment.characterRange
            let docStart = fragLocation + lr.location
            // TextKit 2 appends a synthetic trailing empty line fragment whose
            // characterRange lands at exactly `tsLen` — `attribute(at:)` needs
            // a strictly in-bounds index, so skip the sentinel.
            guard docStart < ts.length else { continue }
            let tb = lineFragment.typographicBounds
            if let level = ts.attribute(.blockquoteLevel, at: docStart, effectiveRange: nil) as? Int {
                let alert = ts.attribute(.alertBarColor, at: docStart, effectiveRange: nil) as? NSColor
                // tb.origin.y is already relative to this layout fragment.
                let barY = point.y + tb.origin.y
                for i in 0..<level {
                    (i == 0 ? alert ?? ordinary : ordinary).setFill()
                    let barX = leftEdge + CGFloat(i) * indentPerLevel + indentPerLevel * 0.25
                    NSBezierPath(rect: CGRect(
                        x: barX, y: barY, width: barWidth, height: tb.height
                    )).fill()
                }
            }
        }
    }

    // MARK: - Bullet Markers

    /// Paint a `•` over every hidden bullet marker (`.bulletMarker`). The
    /// glyph is drawn in the same font as the source so its baseline matches
    /// the surrounding text, and centered within the original marker char's
    /// advance so a `•` of a different width still sits where `-`/`*`/`+` was.
    private func drawBulletMarkers(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }
        let selectionRanges: [NSRange] = {
            guard let tv = textLayoutManager?.textContainer?.textView else { return [] }
            return tv.selectedRanges.map { $0.rangeValue }.filter { $0.length > 0 }
        }()

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        let theme = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.theme ?? .default
        let storageString = ts.string as NSString

        ts.enumerateAttribute(.bulletMarker, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, (value as? Bool) == true else { return }
            guard let pos = self.drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }

            let font = (ts.attribute(.font, at: attrRange.location, effectiveRange: nil) as? NSFont)
                ?? (self.textLayoutManager?.textContainer?.textView?.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize))
            // A `.bulletMarker` range means the styler painted the raw char
            // `.clear`, so something must ALWAYS be drawn over the slot. Outside
            // a selection that's the rendered `•`; while the marker sits inside
            // a selection the raw source char (`-`/`*`/`+`) is painted instead,
            // so selecting a list line reveals its raw syntax. (The styler's own
            // reveal is caret-based and doesn't fire for selections — an earlier
            // selection-skip here drew nothing over the cleared char, which left
            // an empty slot wherever the selection anchor wasn't in the marker.)
            let isSelected = selectionRanges.contains(where: { NSIntersectionRange($0, attrRange).length > 0 })
            let raw = storageString.substring(with: attrRange)
            let glyph = (isSelected ? raw : "•") as NSString
            let glyphAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.bodyText]

            let markerWidth = (raw as NSString).size(withAttributes: [.font: font]).width
            let glyphWidth = glyph.size(withAttributes: glyphAttrs).width
            let xOffset = max(0, (markerWidth - glyphWidth) / 2)
            // Flipped context: text origin is its top edge, baseline sits one
            // ascent below — so top = baseline − ascent aligns the glyph.
            let topY = pos.baselineY - font.ascender
            glyph.draw(at: CGPoint(x: pos.x + xOffset, y: topY), withAttributes: glyphAttrs)
        }
    }

    // MARK: - Ordered List Markers

    /// Paint the whole display marker "N." (`.orderedMarker` value) over the
    /// hidden source marker (digits + dot, cleared by the styler as one unit and
    /// kerned to the display width so any digit count aligns and content/wrapped
    /// lines hang at that width). A selection does not switch this back to the
    /// source digits: the number is positional, and swapping it under ⌘A made
    /// every item below an insertion read one lower than it renders.
    private func drawOrderedMarkers(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)

        let theme = (textLayoutManager?.textContainer?.textView as? NativeTextView)?
            .configuration.theme ?? .default

        ts.enumerateAttribute(.orderedMarker, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, let number = value as? String else { return }
            guard let pos = self.drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }
            // The view's base font, NOT the run's: the source marker carries the
            // near-zero hidden-marker font that keeps it invisible under a
            // selection, and drawing the number at 0.1pt would hide it too.
            let textView = self.textLayoutManager?.textContainer?.textView
            let font = (textView as? NativeTextView)?.baseFont
                ?? textView?.font
                ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let glyph = number as NSString
            let glyphAttrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: theme.bodyText]
            let topY = pos.baselineY - font.ascender
            glyph.draw(at: CGPoint(x: pos.x, y: topY), withAttributes: glyphAttrs)
        }
    }

    // MARK: - Task List Checkboxes

    private func drawTaskCheckboxes(at point: CGPoint, in context: CGContext) {
        guard let ts = textStorage, let range = fragmentNSRange, range.length > 0 else { return }

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let nsContext = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.current = nsContext

        ts.enumerateAttribute(.taskCheckbox, in: range, options: []) { [weak self] value, attrRange, _ in
            guard let self, value != nil else { return }
            // A `.taskCheckbox` range means the styler cleared the raw `- [ ]`
            // (and collapsed the box's advance), so the box must ALWAYS be
            // drawn — including while the range sits inside a selection. An
            // earlier selection-skip here left an empty marker-width gap (the
            // bullet-marker blank-slot bug's twin). Unlike bullets, the raw
            // source can't be painted here instead: the hidden `[ ]` advance
            // is collapsed, so raw glyphs would overlap the content — raw
            // reveal stays caret-based (taskRevealed in the styler).
            let isChecked = (value as? Bool) ?? false
            guard let pos = drawPosition(forDocumentCharAt: attrRange.location, point: point) else { return }

            // Box collapsed to 0.1pt, so pos.x sits at the content edge; the
            // square is right-aligned to it (shared with the click hit-test).
            // Use baseFont, NOT NSTextView.font — its getter returns the first
            // char's font (0.1pt in a heading-first doc → 1px boxes).
            let font = (textLayoutManager?.textContainer?.textView as? NativeTextView)?.baseFont
                ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let ascent = max(0, font.ascender)
            let descent = max(0, -font.descender)
            let size = TaskCheckboxGeometry.size(for: font)
            let boxX = TaskCheckboxGeometry.boxX(contentX: pos.x, size: size)
            let centerY = pos.baselineY + (descent - ascent) / 2
            let boxY = centerY - size / 2

            let scale = textLayoutManager?.textContainer?.textView?.window?.backingScaleFactor
                ?? NSScreen.main?.backingScaleFactor ?? 2.0
            func alignToPixel(_ value: CGFloat) -> CGFloat {
                (value * scale).rounded(.toNearestOrAwayFromZero) / scale
            }
            let boxRect = CGRect(x: alignToPixel(boxX), y: alignToPixel(boxY), width: size, height: size)
            guard !boxRect.isEmpty, !boxRect.isNull else { return }

            let iconInset = max(0.0, size * 0.01)
            let iconRect = boxRect.insetBy(dx: iconInset, dy: iconInset)
            let configuration = (textLayoutManager?.textContainer?.textView as? NativeTextView)?.configuration
                ?? .default
            let style = configuration.taskCheckbox
            let symbolName = isChecked ? style.checkedSymbolName : style.uncheckedSymbolName
            let fallbackName = isChecked
                ? TaskCheckboxStyle.default.checkedSymbolName
                : TaskCheckboxStyle.default.uncheckedSymbolName
            if let baseSymbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: fallbackName, accessibilityDescription: nil) {
                let sizeConfig = NSImage.SymbolConfiguration(pointSize: iconRect.height, weight: .regular)
                let tint = isChecked ? configuration.theme.bodyText : configuration.theme.mutedText
                let colorConfig = NSImage.SymbolConfiguration(hierarchicalColor: tint)
                let symbolConfig = sizeConfig.applying(colorConfig)
                let symbol = baseSymbol.withSymbolConfiguration(symbolConfig) ?? baseSymbol
                symbol.draw(in: iconRect)
            }
        }
    }
}

// MARK: - Layout Manager Delegate

final class MarkdownLayoutManagerDelegate: NSObject, NSTextLayoutManagerDelegate, NSTextContentStorageDelegate {
    var tableNavigationRange: NSRange?

    /// Install only for an interactive grid, and only on a storage we own.
    /// Hosts can wrap the layout manager delegate (e.g. for folding).
    static func canCollapseTableRows(in bridge: LayoutBridge?) -> Bool {
        guard let view = bridge?.firstTextContainer?.textView,
              let delegate = (view.delegate as? NativeTextViewCoordinator)?.layoutDelegate,
              let storage = view.textLayoutManager?.textContentManager as? NSTextContentStorage else { return false }
        if storage.delegate == nil { storage.delegate = delegate }
        return storage.delegate === delegate
    }

    /// The anchor already renders all rows. Keep their source in text storage
    /// without laying out a second, invisible paragraph for each row.
    func textContentManager(
        _ textContentManager: NSTextContentManager, shouldEnumerate textElement: NSTextElement,
        options: NSTextContentManager.EnumerationOptions = []
    ) -> Bool {
        guard textElement is NSTextParagraph, let range = textElement.elementRange,
              let source = (textContentManager as? NSTextContentStorage)?.textStorage else { return true }
        let i = textContentManager.offset(from: textContentManager.documentRange.location, to: range.location)
        if let tableNavigationRange, NSLocationInRange(i, tableNavigationRange) { return true }
        return i < 0 || i >= source.length || source.attribute(.collapsedGridLine, at: i, effectiveRange: nil) == nil
    }

    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        textLayoutFragmentFor location: any NSTextLocation,
        in textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        PerfTrace.accumulate("fragProv") {
            makeFragment(textLayoutManager: textLayoutManager, textElement: textElement)
        }
    }

    private func makeFragment(
        textLayoutManager: NSTextLayoutManager,
        textElement: NSTextElement
    ) -> NSTextLayoutFragment {
        let fragment = MarkdownTextLayoutFragment(textElement: textElement, range: textElement.elementRange)
        // Seed body font + paragraphStyle so the trailing fragment doesn't inherit heading metrics (FB15131180).
        if let textView = textLayoutManager.textContainer?.textView as? NativeTextView {
            let baseFont = textView.baseFont
            let para = NSMutableParagraphStyle()
            let lineHeight = layoutBridgeDefaultLineHeight(for: baseFont, using: textView.layoutBridge)
            para.minimumLineHeight = ceil(lineHeight) + textView.configuration.paragraph.lineHeightExtraSpacing
            para.paragraphSpacing = ceil(lineHeight * textView.configuration.paragraph.spacingFactor)
            para.paragraphSpacingBefore = 0
            fragment.stExtraLineFragmentAttributes = NSDictionary(dictionary: [
                NSAttributedString.Key.font: baseFont,
                NSAttributedString.Key.foregroundColor: textView.configuration.theme.bodyText,
                NSAttributedString.Key.paragraphStyle: para
            ])
        }
        return fragment
    }
}

struct RenderedTableCell {
    let tableRange: NSRange
    let row: Int
    let column: Int
    let rect: CGRect
    let viewport: CGRect
    let sourceID: Int?
}

struct RenderedTable {
    let range: NSRange
    let layout: TableLayout
    let viewport: CGRect
    let offset: CGFloat
    let sourceID: Int?

    func cell(row: Int, column: Int) -> RenderedTableCell? {
        guard row >= 0, row < layout.rowCount, column >= 0, column < layout.columnCount else { return nil }
        let rect = CGRect(x: viewport.minX + layout.columnLeft[column] - offset,
                          y: viewport.minY + layout.rowTop[row],
                          width: layout.columnLeft[column + 1] - layout.columnLeft[column] - TableLayout.borderWidth,
                          height: layout.rowTop[row + 1] - layout.rowTop[row] - TableLayout.borderWidth).intersection(viewport)
        guard !rect.isNull, rect.width > 1, rect.height > 1 else { return nil }
        return RenderedTableCell(tableRange: range, row: row, column: column, rect: rect,
                                 viewport: viewport, sourceID: sourceID)
    }

    func cell(at point: CGPoint) -> RenderedTableCell? {
        guard viewport.contains(point) else { return nil }
        let local = CGPoint(x: point.x - viewport.minX + offset, y: point.y - viewport.minY)
        guard let column = (0..<layout.columnCount).first(where: { local.x >= layout.columnLeft[$0] && local.x < layout.columnLeft[$0 + 1] }),
              let row = (0..<layout.rowCount).first(where: { local.y >= layout.rowTop[$0] && local.y < layout.rowTop[$0 + 1] }) else { return nil }
        return cell(row: row, column: column)
    }
}

extension MarkdownTextLayoutFragment {
    /// The same rectangles used to paint the table, including clipping and horizontal scroll.
    func renderedTables(at point: CGPoint) -> [RenderedTable] {
        guard let storage = textStorage, let range = fragmentNSRange else { return [] }
        var tables: [RenderedTable] = []
        storage.enumerateAttribute(.tableLayout, in: range) { value, anchor, _ in
            guard let layout = value as? TableLayout,
                  let source = storage.currentBlockRange(at: anchor.location) else { return }
            if let box = scrollableBlockBox(in: storage, attrRange: anchor, point: point, naturalHeight: layout.size.height) {
                let viewport = CGRect(origin: box.box.origin, size: CGSize(width: box.box.width, height: layout.size.height))
                tables.append(RenderedTable(range: source, layout: layout, viewport: viewport,
                                            offset: horizontalOffset(for: box), sourceID: box.sourceID))
            } else {
                let offset = storage.attribute(.latexBlockOffsetY, at: anchor.location, effectiveRange: nil) as? CGFloat
                guard let rect = blockImageDrawRect(attrRange: anchor, imageBounds: CGRect(origin: .zero, size: layout.size),
                                                    blockOffsetY: offset, point: point) else { return }
                tables.append(RenderedTable(range: source, layout: layout, viewport: rect, offset: 0, sourceID: nil))
            }
        }
        return tables
    }
}
