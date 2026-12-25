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
    private static let layoutMargin = 8_000

    var visibleViewportSelection: NSRange? {
        guard usesViewportLayout, let manager = textLayoutManager,
              let range = manager.textViewportLayoutController.viewportRange else { return nil }
        let selection = selectedRange()
        let first = manager.offset(from: manager.documentRange.location, to: range.location)
        let last = manager.offset(from: manager.documentRange.location, to: range.endLocation)
        guard selection.location >= first, NSMaxRange(selection) <= last else { return nil }
        return selection
    }

    func prepareViewport(around offset: Int) {
        guard let layout = textLayoutManager, let storage = textStorage else { return }
        if let range = layout.textViewportLayoutController.viewportRange {
            let from = layout.offset(from: layout.documentRange.location, to: range.location)
            let to = layout.offset(from: layout.documentRange.location, to: range.endLocation)
            if (from...to).contains(offset) { return }
        }
        let first = max(0, offset - Self.layoutMargin)
        let end = min(offset + Self.layoutMargin, storage.length)
        ensureLayout(forCharacterRange: NSRange(location: first, length: end - first))
        layOutFragments(from: first, to: end)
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
                        guard attempt < 2, let measured = self.viewportEndHeight(),
                              abs(measured - self.estimatedContentHeightFloor) > extent / 4 else { break }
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
