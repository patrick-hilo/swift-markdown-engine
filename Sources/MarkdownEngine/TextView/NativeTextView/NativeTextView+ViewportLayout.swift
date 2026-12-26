import AppKit

/// A host jumping to a search hit should let a windowed editor resolve its
/// range rather than asking TextKit to lay out the entire preceding text.
@MainActor public protocol MarkdownViewportLayout: AnyObject {
    var usesViewportLayout: Bool { get }
}

extension NativeTextView: MarkdownViewportLayout {
    // At 300k UTF-16 units even a medium-sized document can have
    // thousands of code lines. A complete layout would keep those
    // fragments in the edit path after a single jump.
    static let viewportThreshold = 300_000
    // A compact editor can also have thousands of fragments. Reusing an
    // entire layout on every keystroke slowed ordinary prose above tables
    // and references, even with fewer than 1,500 paragraphs.
    // Include dense notes in the first staged band. A height-only
    // change in the review pane otherwise re-lays out all 2,000 lines.
    // Single-pass documents still never enter viewport layout.
    static let denseViewportThreshold = 24_000
    private static let layoutMargin = 8_000

    func wantsViewportLayout(length: Int, state: DocumentParseState) -> Bool {
        guard configuration.usesViewportLayoutForLargeDocuments,
              configuration.heightBehavior == .scrolls else { return false }
        return length >= Self.viewportThreshold ||
            (length >= Self.denseViewportThreshold && state.containsParagraphBreaks(800))
    }

    /// Keep a full sample for wrapped prose but avoid seeding TextKit with
    /// thousands of offscreen paragraphs in outlines. Read only the bounded
    /// UTF-16 window, never a prefix ending at a distant destination.
    static func layoutSample(in text: NSString, around offset: Int, margin: Int, paragraphs: Int) -> NSRange {
        let start = max(0, offset - margin)
        let end = min(text.length, offset + margin)
        guard start < end else { return NSRange(location: offset, length: 0) }
        var units = [unichar](repeating: 0, count: end - start)
        text.getCharacters(&units, range: NSRange(location: start, length: units.count))
        func boundary(_ i: Int) -> Bool {
            switch units[i] {
            case 10, 0x2029: return true
            case 13: return i + 1 == units.count || units[i + 1] != 10
            default: return false
            }
        }
        let pivot = offset - start
        var left = pivot
        var right = pivot
        var budget = paragraphs
        while left > 0, budget > 0 {
            left -= 1
            if boundary(left) { budget -= 1 }
        }
        if budget == 0 { left += 1 }
        budget = paragraphs
        while right < units.count, budget > 0 {
            if boundary(right) { budget -= 1 }
            right += 1
        }
        return NSRange(location: start + left, length: right - left)
    }

    var visibleViewportSelection: NSRange? {
        guard usesViewportLayout, let manager = textLayoutManager,
              let range = manager.textViewportLayoutController.viewportRange else { return nil }
        let selection = selectedRange()
        let first = manager.offset(from: manager.documentRange.location, to: range.location)
        let last = manager.offset(from: manager.documentRange.location, to: range.endLocation)
        guard selection.location >= first, NSMaxRange(selection) <= last else { return nil }
        return selection
    }

    /// Use the same layout budget as one jump. In a long document a
    /// short list followed by prose can otherwise make TextKit extrapolate
    /// the list's line height per character over most of the scroll track.
    func prepareHeightSamples(length: Int, blocks: [Block]) {
        guard length >= Self.viewportThreshold, blocks.count >= 32, let storage = textStorage else {
            prepareViewport(around: length / 2)
            return
        }
        // Sample at most 256 block intervals. Look for large changes in
        // text length across the same number of blocks on either side.
        let step = (blocks.count + 255) / 256
        var changes: [(ratio: Int, index: Int)] = []
        for i in stride(from: step, to: blocks.count - step, by: step) {
            let at = blocks[i].range.location
            let before = at - blocks[i - step].range.location
            let after = blocks[i + step].range.location - at
            guard min(before, after) > 0 else { continue }
            let ratio = max(before, after) / min(before, after)
            if ratio >= 4 { changes.append((ratio, i)) }
        }
        guard !changes.isEmpty else {
            prepareViewport(around: length / 2)
            return
        }
        var offsets = Set([length / 2])
        for change in changes.sorted(by: { $0.ratio > $1.ratio }).prefix(4) {
            offsets.insert(blocks[change.index - step].range.location)
            offsets.insert(blocks[change.index + step].range.location)
        }
        let text = storage.string as NSString
        let margin = Self.layoutMargin / offsets.count
        let paragraphs = 128 / offsets.count
        for offset in offsets.sorted() where offset >= 0 && offset < text.length {
            let sample = Self.layoutSample(in: text, around: offset, margin: margin, paragraphs: paragraphs)
            ensureLayout(forCharacterRange: sample)
            layOutFragments(from: sample.location, to: NSMaxRange(sample))
        }
    }

    func prepareViewport(around offset: Int) {
        guard let layout = textLayoutManager, let storage = textStorage else { return }
        if let range = layout.textViewportLayoutController.viewportRange {
            let from = layout.offset(from: layout.documentRange.location, to: range.location)
            let to = layout.offset(from: layout.documentRange.location, to: range.endLocation)
            if (from...to).contains(offset) { return }
        }
        let sample = Self.layoutSample(in: storage.string as NSString, around: offset,
                                       margin: Self.layoutMargin, paragraphs: 128)
        ensureLayout(forCharacterRange: sample)
        layOutFragments(from: sample.location, to: NSMaxRange(sample))
        if let at = layout.textContentManager?.location(layout.documentRange.location, offsetBy: offset),
           let fragment = layout.textLayoutFragment(for: at) {
            layout.ensureLayout(for: fragment.rangeInElement)
        }
    }

    /// The terminal fragment uses the same coordinate system as TextKit's
    /// scrolling viewport. A prefix extrapolation alone can be orders of
    /// magnitude off when a list of short lines precedes long paragraphs.
    func viewportEndHeight() -> CGFloat? {
        guard let layout = textLayoutManager, let length = textStorage?.length, length > 0,
              let last = layout.textContentManager?.location(layout.documentRange.location, offsetBy: length - 1),
              let final = layout.textLayoutFragment(for: last) else { return nil }
        layout.ensureLayout(for: final.rangeInElement)
        let frame = final.layoutFragmentFrame
        guard frame.maxY.isFinite, frame.height > 0 else { return nil }
        let surface = frame.minY + final.renderingSurfaceBounds.maxY
        return ceil(max(frame.maxY, surface) + textContainerInset.height * 2)
    }

    func updateViewportHeight(_ height: CGFloat, in scroll: NSScrollView) {
        guard usesViewportLayout, height.isFinite, height > 0,
              abs(height - estimatedContentHeightFloor) > 0.5 else { return }
        estimatedContentHeightFloor = height
        recalcOverscroll(for: scroll, debugTag: "viewport")
    }

    /// Reconcile after AppKit has applied the scroll. Never change selection
    /// when dragging a scroller, and do not recursively chase frame updates.
    func scheduleViewportHeightUpdate() {
        guard usesViewportLayout, !isRevealingViewport else { return }
        if pendingViewportSelection != nil || stagedRevealAnchor != nil, let event = NSApp.currentEvent,
           event.type == .scrollWheel || event.type == .leftMouseDragged {
            pendingViewportSelection = nil
            stagedRevealAnchor = nil
        }
        // While styling is active the coordinator owns the estimate. A
        // simultaneous fraction-based correction would move an anchored jump.
        guard !contentHeightIsEstimated, !viewportHeightUpdateScheduled else { return }
        viewportHeightUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { self.viewportHeightUpdateScheduled = false }
            guard self.usesViewportLayout, !self.contentHeightIsEstimated, let scroll = self.enclosingScrollView,
                  let manager = self.textLayoutManager, let length = self.textStorage?.length,
                  length > 0 else { return }
            let clip = scroll.contentView
            let extent = max(1, (scroll.documentView?.bounds.height ?? self.frame.height) - clip.bounds.height)
            let fraction = clip.bounds.minY / extent
            if extent - clip.bounds.minY < 1 {
                self.scrollRangeToVisible(NSRange(location: length, length: 0))
                // A gesture at the lower stop asks for the bottom, including
                // the writing margin. Revealing the last line can grow the
                // estimated height and leave the knob above that stop.
                let bottom = (scroll.documentView?.bounds.maxY ?? self.frame.maxY) - clip.bounds.height
                if bottom > clip.bounds.minY + 0.5 {
                    clip.scroll(to: CGPoint(x: clip.bounds.minX, y: bottom))
                    scroll.reflectScrolledClipView(clip)
                }
            } else {
                let y = clip.bounds.minY
                let bigJump = abs(y - self.lastViewportOrigin) > 4 * clip.bounds.height
                if bigJump { manager.textViewportLayoutController.layoutViewport() }
                guard let end = self.viewportEndHeight() else { return }
                let viewport = manager.textViewportLayoutController.viewportRange
                self.updateViewportHeight(end, in: scroll)
                let revised = max(1, (scroll.documentView?.bounds.height ?? self.frame.height) - clip.bounds.height)
                if bigJump, fraction > 0, abs(revised - extent) > extent / 4 {
                    // Reflow after the first jump can change the total height
                    // by an order of magnitude. Keep this gesture at its
                    // original fraction as the destination settles.
                    var extent = revised
                    for attempt in 0..<3 {
                        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: fraction * extent))
                        scroll.reflectScrolledClipView(clip)
                        manager.textViewportLayoutController.layoutViewport()
                        // Once a large reflow is in progress, settle to a
                        // tighter tolerance. A residual 25% overestimate can
                        // send the next drag beyond the end of long prose.
                        guard attempt < 2, let measured = self.viewportEndHeight(),
                              abs(measured - self.estimatedContentHeightFloor) > extent / 8 else { break }
                        self.updateViewportHeight(measured, in: scroll)
                        extent = max(1, (scroll.documentView?.bounds.height ?? self.frame.height) - clip.bounds.height)
                    }
                } else if viewport == nil, y > 0 {
                    self.scrollRangeToVisible(NSRange(location: Int(CGFloat(length) * min(1, fraction)), length: 0))
                }
            }
            self.lastViewportOrigin = clip.bounds.minY
        }
    }

    override func scrollToEndOfDocument(_ sender: Any?) {
        guard usesViewportLayout, let storage = textStorage else {
            super.scrollToEndOfDocument(sender)
            return
        }
        scrollRangeToVisible(NSRange(location: storage.length, length: 0))
    }
}
