//
//  NativeTextView+FrameAndOverscroll.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//  Frame-size management, content-height measurement (TextKit-2 last-fragment
//  + end-segment pattern), bottom-overscroll application, and transient-shrink
//  scroll-position restoration.
//

import AppKit

extension NativeTextView {
    /// Real content height including overscroll, excluding the click-below-text inflation.
    var scrollableContentHeight: CGFloat {
        max(ceil(baseContentHeight + activeBottomOverscroll), 0)
    }

    func recalcOverscroll(
        for scrollView: NSScrollView,
        targetWidth: CGFloat? = nil,
        debugTag: String = "?"
    ) {
        scrollView.contentInsets.bottom = 0

        let lineHeight = layoutBridgeDefaultLineHeight(for: self.baseFont, using: layoutBridge)
        // File switch/resize forces full layout until height settles; typing stays O(edit).
        if debugTag == "?" { pendingFullLayoutMeasure = true }
        // The open path measures TextKit's estimate: the text there is either about to
        // be replaced by the styled document or is being styled and laid out in stages
        // after the first frame, and the staged finish measures the exact height.
        if debugTag == "open" { pendingFullLayoutMeasure = false }
        // Even a "partial" query from documentEnd asks TextKit to create
        // every preceding fragment. During a staged open use the progressively
        // measured prefix, including while SwiftUI settles the window width.
        // An explicit restoration or the final pass still measures the end.
        if usesViewportLayout, let length = textStorage?.length {
            if length < Self.viewportThreshold / 2 || configuration.heightBehavior != .scrolls
                || !configuration.usesViewportLayoutForLargeDocuments {
                usesViewportLayout = false
                estimatedContentHeightFloor = 0
                pendingFullLayoutMeasure = true
            } else if abs(length - viewportLength) > 4000 {
                scheduleViewportHeightUpdate()
            }
            viewportLength = length
        }
        let useEstimate = tracksEstimatedHeight && configuration.heightBehavior == .scrolls && debugTag != "restore"
        if useEstimate { pendingFullLayoutMeasure = false }
        var forcedFullLayout = pendingFullLayoutMeasure
        var measured = useEstimate
            ? max(estimatedContentHeightFloor, ceil(lineHeight + textContainerInset.height * 2))
            : measuredBaseContentHeight(minimumHeight: lineHeight, forceFullLayout: pendingFullLayoutMeasure)
        // A viewport jump can make TextKit report a transiently shorter document.
        // Verify a shrink that would cut off the current viewport before resizing:
        // resizing first lets AppKit clamp the clip view to that temporary height.
        if !forcedFullLayout, !tracksEstimatedHeight,
           measured < baseContentHeight - 0.5,
           measured + activeBottomOverscroll < visibleRect.maxY {
            measured = measuredBaseContentHeight(minimumHeight: lineHeight, forceFullLayout: true)
            forcedFullLayout = true
        }
        let visibleHeight = scrollView.contentView.bounds.height
        let resolvedOverscroll = resolvedOverscroll(
            baseContentHeight: measured,
            visibleHeight: visibleHeight,
            lineHeight: lineHeight
        )

        let baseHeightChanged = abs(measured - baseContentHeight) > 0.5
        let overscrollChanged = abs(resolvedOverscroll - activeBottomOverscroll) > 0.5
        // One forced full layout makes the height exact; the flag re-arms on the next
        // switch or resize. Waiting for the height to settle instead kept the flag up
        // through every edit after a resize, and each paste into a long document then
        // paid a full document layout on the main thread.
        if forcedFullLayout || !(baseHeightChanged || overscrollChanged) { pendingFullLayoutMeasure = false }
        // A persistent fullLayout=1 with hChanged/osChanged flipping every
        // keystroke = the bistable-height loop: every keystroke then pays a
        // FULL document ensureLayout inside the overscroll span.
        PerfTrace.note {
            "overscroll[\(debugTag)]: fullLayout=\(forcedFullLayout ? 1 : 0) h=\(Int(measured))\(baseHeightChanged ? " hChanged" : "")\(overscrollChanged ? " osChanged" : "")"
        }
        guard baseHeightChanged || overscrollChanged else { return }
        baseContentHeight = measured
        activeBottomOverscroll = resolvedOverscroll
        applyManagedFrameSize(width: targetWidth ?? frame.size.width)
    }

    /// Re-run the policy with the CURRENT base content height — no TextKit
    /// re-measure. For header-band changes (runs per animation frame).
    func reapplyOverscrollPolicy(for scrollView: NSScrollView) {
        let lineHeight = layoutBridgeDefaultLineHeight(for: self.baseFont, using: layoutBridge)
        let resolved = resolvedOverscroll(
            baseContentHeight: baseContentHeight,
            visibleHeight: scrollView.contentView.bounds.height,
            lineHeight: lineHeight
        )
        guard abs(resolved - activeBottomOverscroll) > 0.5 else { return }
        activeBottomOverscroll = resolved
        applyManagedFrameSize(width: frame.size.width)
    }

    /// Shared policy evaluation, including the header band stacked above the text —
    /// without it, a short text under an expanded band gets no slack.
    private func resolvedOverscroll(
        baseContentHeight: CGFloat,
        visibleHeight: CGFloat,
        lineHeight: CGFloat
    ) -> CGFloat {
        // Overscroll is a scroll-comfort affordance; meaningless without internal scrolling.
        guard configuration.heightBehavior == .scrolls else { return 0 }
        let headerHeight = (superview as? NativeTextViewContainer)?.headerHeight ?? 0
        let policy = BottomOverscrollPolicy(
            overscrollPercent: overscrollPercent,
            minOverscrollPoints: minOverscrollPoints,
            maxOverscrollPoints: maxOverscrollPoints,
            activationStartFraction: configuration.overscroll.activationStartFraction,
            activationRangeFraction: configuration.overscroll.activationRangeFraction
        )
        return policy.activeOverscroll(
            baseContentHeight: baseContentHeight,
            headerHeight: headerHeight,
            visibleHeight: visibleHeight,
            lineHeight: lineHeight
        )
    }

    /// Lays out the paragraphs of an edit so the next height measurement is exact there.
    /// TextKit estimates the height of fragments it has not laid out yet; measuring from
    /// the document end after a paste would otherwise under-count the pasted paragraphs.
    func ensureLayout(forCharacterRange range: NSRange) {
        guard let layoutManager = textLayoutManager, let content = layoutManager.textContentManager,
              range.location != NSNotFound else { return }
        let length = (string as NSString).length
        let start = min(range.location, length)
        let end = min(NSMaxRange(range), length)
        guard let from = content.location(layoutManager.documentRange.location, offsetBy: start),
              let to = content.location(layoutManager.documentRange.location, offsetBy: end),
              let textRange = NSTextRange(location: from, end: to) else { return }
        layoutManager.ensureLayout(for: textRange)
    }

    /// Lays out `start ..< end` by walking the fragments with `.ensuresLayout`. Unlike
    /// `ensureLayout(for:)`, the walk re-lays out fragments an attribute change
    /// invalidated, so their heights are fresh afterwards; the cached frames below them
    /// move only when TextKit draws. A staged open depends on the fresh heights for its
    /// anchoring and its sequential layout.
    func layOutFragments(from start: Int, to end: Int) {
        guard end > start, let layoutManager = textLayoutManager,
              let content = layoutManager.textContentManager else { return }
        let length = (string as NSString).length
        guard let from = content.location(layoutManager.documentRange.location, offsetBy: min(start, length)),
              let to = content.location(layoutManager.documentRange.location, offsetBy: min(end, length)) else { return }
        layoutManager.enumerateTextLayoutFragments(from: from, options: [.ensuresLayout]) { fragment in
            fragment.rangeInElement.location.compare(to) == .orderedAscending
        }
    }

    func measuredBaseContentHeight(minimumHeight: CGFloat, forceFullLayout: Bool = false) -> CGFloat {
        let minimumContentHeight = ceil(max(minimumHeight, 0) + (textContainerInset.height * 2))
        guard let textLayoutManager else { return minimumContentHeight }

        // Partial TextKit-2 layout under-measures and oscillates; force full layout only on switch/resize.
        if forceFullLayout {
            textLayoutManager.ensureLayout(for: textLayoutManager.documentRange)
        }

        let documentEnd = textLayoutManager.documentRange.endLocation

        // Lay out the last fragment; gives a max-Y fallback if enumerateTextSegments misses it.
        var fragmentMaxY: CGFloat = 0
        var visited = 0
        // Geometry of the fragment containing the document end — the extra line
        // fragment normalization below needs its frame and line boxes.
        var lastFragmentFrame: NSRect = .zero
        var lastFragmentLineBoxes: [CGRect] = []
        textLayoutManager.enumerateTextLayoutFragments(
            from: documentEnd,
            options: [.reverse, .ensuresLayout, .ensuresExtraLineFragment]
        ) { fragment in
            let frame = fragment.layoutFragmentFrame
            if visited == 0 {
                lastFragmentFrame = frame
                lastFragmentLineBoxes = fragment.textLineFragments.map { $0.typographicBounds }
            }
            fragmentMaxY = max(fragmentMaxY, frame.maxY)
            // Trailing block image draws below TextKit's height; count its surface extent so it scrolls.
            let surfaceMaxY = frame.origin.y + fragment.renderingSurfaceBounds.maxY
            if surfaceMaxY > frame.maxY + 8 { fragmentMaxY = max(fragmentMaxY, surfaceMaxY) }
            visited += 1
            return visited < 3
        }

        // End-segment maxY = authoritative document height in TextKit 2.
        let segmentRange = NSTextRange(location: documentEnd)
        textLayoutManager.ensureLayout(for: segmentRange)
        var segmentMaxY: CGFloat = 0
        var segmentMinY: CGFloat = 0
        textLayoutManager.enumerateTextSegments(
            in: segmentRange,
            type: .standard,
            options: .middleFragmentsExcluded
        ) { _, rect, _, _ in
            if rect.maxY >= segmentMaxY {
                segmentMaxY = rect.maxY
                segmentMinY = rect.minY
            }
            return true
        }

        var rawHeight = max(segmentMaxY, fragmentMaxY)

        // With a trailing "\n", the last line is TextKit's extra line fragment.
        // Its metrics follow the final newline's attributes — not the body style a
        // typed line would get — so the measured height would jump on the first
        // typed character. Normalize the empty last line to body metrics.
        if segmentMaxY > 0, let storage = textStorage, storage.mutableString.hasSuffix("\n") {
            let bodyLineHeight = ceil(layoutBridgeDefaultLineHeight(for: baseFont, using: layoutBridge))
                + configuration.paragraph.lineHeightExtraSpacing

            // TextKit omits the final paragraph's paragraphSpacing above the extra
            // line fragment but inserts it once a real character follows — add the
            // missing gap so typing stays height-neutral.
            let ns = storage.mutableString
            let lastParaRange = ns.paragraphRange(for: NSRange(location: ns.length - 1, length: 0))
            let lastParaStyle = storage.attribute(
                .paragraphStyle, at: lastParaRange.location, effectiveRange: nil
            ) as? NSParagraphStyle
            let paragraphSpacing = lastParaStyle?.paragraphSpacing ?? 0
            let prevLineBottom: CGFloat
            if lastFragmentLineBoxes.count >= 2 {
                let secondToLast = lastFragmentLineBoxes[lastFragmentLineBoxes.count - 2]
                prevLineBottom = lastFragmentFrame.minY + secondToLast.maxY
            } else {
                prevLineBottom = lastFragmentFrame.minY
            }
            let appliedGap = max(segmentMinY - prevLineBottom, 0)
            let missingSpacing = max(paragraphSpacing - appliedGap, 0)
            let normalizedEnd = segmentMinY + missingSpacing + bodyLineHeight
            if abs(rawHeight - segmentMaxY) < 0.5 {
                // The extra line itself is the bottom-most content — replace it.
                rawHeight = normalizedEnd
            } else {
                // Something else (e.g. a trailing image surface) reaches lower — keep it.
                rawHeight = max(rawHeight, normalizedEnd)
            }
        }

        let measured = max(ceil(rawHeight + (textContainerInset.height * 2)), minimumContentHeight)
        guard contentHeightIsEstimated, !forceFullLayout else { return measured }
        return max(measured, estimatedContentHeightFloor)
    }

    /// Extrapolates the document height from the text laid out so far (`0 ..< end`)
    /// and adopts it as the floor of the estimated height. TextKit's own estimate for
    /// text it has not laid out is far below the styled height, and a scroll past it
    /// is cut off at the frame.
    func raiseEstimatedContentHeight(laidOutThrough end: Int, for scrollView: NSScrollView) {
        guard contentHeightIsEstimated, end > 0,
              let layoutManager = textLayoutManager,
              let content = layoutManager.textContentManager else { return }
        let length = (string as NSString).length
        guard end < length,
              let location = content.location(layoutManager.documentRange.location, offsetBy: end - 1),
              let fragment = layoutManager.textLayoutFragment(for: location) else { return }
        let laidOut = fragment.layoutFragmentFrame.maxY
        let extrapolated = ceil(laidOut * CGFloat(length) / CGFloat(end) + textContainerInset.height * 2)
        guard extrapolated > estimatedContentHeightFloor + 0.5 else { return }
        estimatedContentHeightFloor = extrapolated
        recalcOverscroll(for: scrollView, debugTag: "estimate")
    }

    var tableAvailableWidth: CGFloat {
        configuration.tablesUseAvailableWidth
            ? max(0, bounds.width - 2 * configuration.textInsets.horizontal)
            : textContainer?.size.width ?? 0
    }

    /// Fixed reading-column width = wrap width + horizontal insets on both sides.
    var readingColumnWidth: CGFloat {
        (configuration.readingWidth ?? 0) + configuration.textInsets.horizontal * 2
    }

    func applyManagedFrameSize(width: CGFloat) {
        let contentHeight = max(ceil(baseContentHeight + activeBottomOverscroll), 0)
        let height: CGFloat
        switch configuration.heightBehavior {
        case .scrolls:
            // The container stacks a header band ABOVE this text view, so the text view only
            // needs to fill the viewport MINUS that band for the whole document view to fill
            // the viewport on short docs (header + textView ≥ viewport).
            let headerH = (superview as? NativeTextViewContainer)?.headerHeight ?? 0
            let scrollViewHeight = max((enclosingScrollView?.contentView.bounds.height ?? 0) - headerH, 0)
            height = max(contentHeight, scrollViewHeight)
        case .fitsContent:
            height = contentHeight
        }
        // The wrap width stays fixed. Full-width table mode expands the view,
        // with the reading column centered by its text inset.
        let targetWidth = configuration.readingWidth != nil && !configuration.tablesUseAvailableWidth ? readingColumnWidth : max(width, 0)
        let targetSize = NSSize(
            width: targetWidth,
            height: height
        )
        guard abs(targetSize.width - frame.size.width) > 0.5 || abs(targetSize.height - frame.size.height) > 0.5 else {
            return
        }
        isApplyingManagedFrameSize = true
        super.setFrameSize(targetSize)
        isApplyingManagedFrameSize = false
        // Tell the container our height changed so it can re-stack (move us below the
        // header) and size itself. Re-entrancy is guarded inside the container.
        (superview as? NativeTextViewContainer)?.textViewDidResize()

        // Nudge SwiftUI to re-query sizeThatFits when content height changes outside
        // the text binding (e.g. image/LaTeX load, font-size change, header band).
        if configuration.heightBehavior == .fitsContent {
            enclosingScrollView?.invalidateIntrinsicContentSize()
        }
    }

    /// Re-center the column by moving its X (not resizing it) so it stays smooth during live resize.
    /// Adopt a reading width on a live text view: re-fix the wrap width, resize the
    /// column and re-center it. Without this an embedder that changes its reading
    /// column has to rebuild the editor, which costs the scroll position and a full
    /// re-layout of the document.
    func applyReadingWidth(_ width: CGFloat?) {
        guard configuration.readingWidth != width else { return }
        endTableCellEditing()
        configuration.readingWidth = width
        let clipWidth = enclosingScrollView?.contentView.bounds.width
            ?? superview?.bounds.width ?? frame.width
        if let width, let container = textContainer {
            container.widthTracksTextView = false
            container.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        } else if let container = textContainer {
            container.widthTracksTextView = true
            textContainerInset = NSSize(width: configuration.textInsets.horizontal, height: configuration.textInsets.vertical)
        }
        applyManagedFrameSize(width: clipWidth)
        if width != nil {
            centerReadingColumn(forClipWidth: clipWidth)
        } else if abs(frame.origin.x) > 0.5 {
            setFrameOrigin(NSPoint(x: 0, y: frame.origin.y))
        }
        scheduleTableWidthRestyle()
    }

    /// Re-measure the document's tables for a reading column that just changed.
    ///
    /// A table's column widths — and whether it is wide enough to scroll at all
    /// — are measured for the width it was styled at. Nothing else re-measures
    /// them under a reading column: the frame keeps the column's fixed width, so
    /// the width-change restyle in `setFrameSize` never fires. That is the width
    /// error from step 3; without this a table styled for the provisional width
    /// (925 pt for an 800-pt window on the Mini) stays that wide inside a 736-pt
    /// column and spills out of it.
    ///
    /// Coalesced and deferred to the end of a live resize, because the embedder
    /// recomputes the reading width from the window geometry: dragging the
    /// window edge or the sidebar divider calls this once per frame, and the
    /// restyle re-measures every table in the document at a width no frame
    /// shares with the next, so every measurement misses the layout cache.
    func scheduleTableWidthRestyle() {
        // Not during a staged open: `finishStagedStyling` does the same pass once
        // against the settled width, and doing it per turn would restyle every
        // table paragraph of a large document repeatedly.
        guard !contentHeightIsEstimated else { return }
        guard !pendingTableWidthRestyle else { return }
        pendingTableWidthRestyle = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingTableWidthRestyle = false
            // Still resizing: the width is not the one to measure for yet.
            // `viewDidEndLiveResize` runs the pass once the drag settles.
            guard !self.inLiveResize else {
                self.needsTableWidthRestyleAfterResize = true
                return
            }
            self.restyleTableParagraphsForWidthChange()
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        guard needsTableWidthRestyleAfterResize else { return }
        needsTableWidthRestyleAfterResize = false
        restyleTableParagraphsForWidthChange()
    }

    func centerReadingColumn(forClipWidth clipWidth: CGFloat) {
        guard configuration.readingWidth != nil,
              let container = superview as? NativeTextViewContainer else { return }
        if abs(container.frame.size.width - clipWidth) > 0.5 {
            var f = container.frame
            f.size.width = max(clipWidth, 0)
            container.frame = f
        }
        if configuration.tablesUseAvailableWidth {
            let widthChanged = abs(frame.width - clipWidth) > 0.5
            if widthChanged { endTableCellEditing() }
            let inset = max(configuration.textInsets.horizontal,
                            (clipWidth - (configuration.readingWidth ?? 0)) / 2)
            textContainerInset = NSSize(width: inset, height: configuration.textInsets.vertical)
            applyManagedFrameSize(width: clipWidth)
            setFrameOrigin(NSPoint(x: 0, y: frame.origin.y))
            if widthChanged { scheduleTableWidthRestyle() }
            return
        }
        let originX = floor(max(0, (clipWidth - readingColumnWidth) / 2))
        let delta = originX - frame.origin.x
        if abs(delta) > 0.5 {
            setFrameOrigin(NSPoint(x: originX, y: frame.origin.y))
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if isApplyingManagedFrameSize {
            super.setFrameSize(newSize)
            return
        }

        guard let scrollView = enclosingScrollView else {
            baseContentHeight = max(newSize.height, 0)
            super.setFrameSize(newSize)
            return
        }

        let widthChanged = abs(newSize.width - frame.size.width) > 0.5
        if widthChanged {
            pendingFullLayoutMeasure = true   // re-wrap → re-measure height against a full layout
            isApplyingManagedFrameSize = true
            super.setFrameSize(NSSize(width: newSize.width, height: frame.size.height))
            isApplyingManagedFrameSize = false
        }

        recalcOverscroll(for: scrollView, targetWidth: newSize.width, debugTag: "setFrameSize")

        // Width change → only rendered table paragraphs need restyling. Their image
        // width can change, and an initially narrow table can become scrollable.
        if widthChanged {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if self.configuration.readingWidth == nil {
                    self.restyleTableParagraphsForWidthChange()
                }
            }
        }
    }

    /// Restyle only table paragraphs via stamped anchor ranges; avoids re-tokenizing the doc.
    func restyleTableParagraphsForWidthChange() {
        guard let storage = textStorage,
              let coord = delegate as? NativeTextViewCoordinator else { return }
        var ranges: [NSRange] = []
        var seen: Set<String> = []
        let fullRange = NSRange(location: 0, length: storage.length)
        let width = tableAvailableWidth
        storage.enumerateAttribute(.scrollableBlockFullRange, in: fullRange, options: []) { value, anchor, _ in
            guard value != nil else { return }
            // A natural table still fitting the new width keeps its live
            // layout. No cache lookup, text mutation or line invalidation
            // is necessary. A scroller must be remeasured even when the
            // new width can now fit the table: it needs to disappear.
            if let layout = storage.attribute(.tableLayout, at: anchor.location, effectiveRange: nil) as? TableLayout,
               layout.usesNaturalWidths, layout.size.width <= width,
               storage.attribute(.scrollableBlockSourceID, at: anchor.location, effectiveRange: nil) == nil {
                return
            }
            guard let r = storage.currentBlockRange(at: anchor.location) else { return }
            let key = "\(r.location):\(r.length)"
            if seen.insert(key).inserted { ranges.append(r) }
        }
        // A source ID is a content hash, so editing a table's cells orphans its
        // scroll offset. This walk already has the document open; drop what no
        // anchor claims any more, the way the overlay reconcile used to.
        if !tableHorizontalScrollOffsets.isEmpty {
            var live: Set<Int> = []
            storage.enumerateAttribute(.scrollableBlockSourceID, in: fullRange, options: []) { value, _, _ in
                if let id = value as? Int { live.insert(id) }
            }
            tableHorizontalScrollOffsets = tableHorizontalScrollOffsets.filter { live.contains($0.key) }
        }
        guard !ranges.isEmpty else { return }
        coord.restyleParagraphs(ranges, in: self)
    }

    override func scrollRangeToVisible(_ range: NSRange) {
        // Runs from inside AppKit's post-edit processing — outside every
        // sequential span; accumulate so the frame stops hiding it.
        let wasRevealing = isRevealingViewport
        isRevealingViewport = true
        defer {
            isRevealingViewport = wasRevealing
            if usesViewportLayout { lastViewportOrigin = enclosingScrollView?.contentView.bounds.minY ?? 0 }
        }
        PerfTrace.accumulate("reveal") { revealRangeIfNeeded(range) }
    }

    private func revealRangeIfNeeded(_ range: NSRange) {
        if suppressAutoRevealOnce {
            suppressAutoRevealOnce = false
            return
        }
        if configuration.heightBehavior == .fitsContent {
            // The inner scroll view has no scrollable range, so the default
            // scrollRangeToVisible does nothing useful. Propagate the caret rect
            // to the enclosing (page-level) scroll view so it keeps the caret
            // on-screen. AppKit's scrollRectToVisible propagation can stall at
            // a nested NSScrollView boundary, so we walk up explicitly.
            super.scrollRangeToVisible(range)
            propagateCaretRevealToEnclosingScroller(range: range)
            return
        }
        // Only the reading column needs manual reveal; default keeps AppKit's native implementation.
        guard configuration.readingWidth != nil || usesViewportLayout else {
            super.scrollRangeToVisible(range)
            return
        }
        // Explicit reveal: native scrollRangeToVisible can't position the container's centered subview.
        // A caret at the document end has no fragment at its location; step back one
        // char there so the last line's fragment is found (else nothing reveals).
        let docLength = (self.string as NSString).length
        let revealOffset = min(range.location, max(0, docLength - 1))
        guard let tlm = textLayoutManager,
              let scrollView = enclosingScrollView,
              let start = tlm.textContentManager?.location(tlm.documentRange.location, offsetBy: revealOffset) else {
            super.scrollRangeToVisible(range)
            return
        }
        let earlyJump = usesViewportLayout && contentHeightIsEstimated
            && revealOffset > NativeTextViewCoordinator.stagedStylingInitialLength
        if usesViewportLayout {
            stagedRevealAnchor = nil
            if earlyJump {
                (delegate as? NativeTextViewCoordinator)?.styleStagedChunks(of: self, around: NSRange(location: revealOffset, length: 1))
            }
            prepareViewport(around: revealOffset)
        } else if contentHeightIsEstimated {
            // A staged open has not laid the document out yet. The enumeration below
            // reads the caret's position once, and a settle inside it does not refresh
            // that reading, so lay out up to the caret first; and grow the frame to the
            // extrapolated height, or the scroll is cut off at the estimate.
            let upToCaret = min(range.location + 1, docLength)
            PerfTrace.accumulate("revealSettle") { layOutFragments(from: 0, to: upToCaret) }
            raiseEstimatedContentHeight(laidOutThrough: upToCaret, for: scrollView)
        }
        let cv = scrollView.contentView
        let insetsTop = scrollView.contentInsets.top
        defer {
            if earlyJump { stagedRevealAnchor = (revealOffset, cv.bounds.minY) }
        }
        // Settle and scroll outside TextKit's fragment traversal.
        func caretFrame() -> CGRect? {
            var line: CGRect?
            // Use the line segment, since an image's whole fragment may be taller
            // than the viewport. Try the actual end first for a soft-wrapped line.
            for offset in [min(range.location, docLength), revealOffset] {
                guard let location = tlm.textContentManager?.location(tlm.documentRange.location, offsetBy: offset) else { continue }
                tlm.enumerateTextSegments(in: NSTextRange(location: location), type: .standard, options: []) { _, frame, _, _ in
                    if frame.height > 0 { line = frame }
                    return false
                }
                if line != nil { break }
            }
            if line == nil {
                tlm.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
                    line = fragment.layoutFragmentFrame
                    return false
                }
            }
            return line?.offsetBy(dx: 0, dy: self.frame.origin.y)
        }
        guard var frame = caretFrame() else { return }
        if usesViewportLayout {
            if docLength - revealOffset < 1000, let end = viewportEndHeight() {
                updateViewportHeight(max(frame.maxY, end), in: scrollView)
            } else if frame.maxY > estimatedContentHeightFloor {
                updateViewportHeight(frame.maxY + cv.bounds.height, in: scrollView)
            }
        } else if frame.minY < cv.bounds.minY + insetsTop || frame.maxY > cv.bounds.maxY {
            // Fragment heights above the caret can still be estimates, especially
            // after a style change. Never walk that prefix for a visible caret.
            if let end = tlm.textContentManager?.location(tlm.documentRange.location, offsetBy: min(range.location + 1, docLength)),
               let settleRange = NSTextRange(location: tlm.documentRange.location, end: end) {
                PerfTrace.accumulate("revealSettle") {
                    tlm.ensureLayout(for: settleRange)
                    // After a distant style change TextKit can retain the old
                    // estimated origin on the destination fragment. Resolve it
                    // again now that the preceding heights are known.
                    if let destination = tlm.textLayoutFragment(for: start) {
                        tlm.ensureLayout(for: destination.rangeInElement)
                    }
                }
                guard let settled = caretFrame() else { return }
                frame = settled
            }
        }
        let margin: CGFloat = 24
        let targetY: CGFloat
        // Leave room on both sides for font and width changes on first draw.
        if earlyJump, frame.minY < cv.bounds.minY + insetsTop || frame.maxY > cv.bounds.maxY {
            targetY = max(0, frame.midY - cv.bounds.height / 2)
        } else if frame.minY < cv.bounds.minY + insetsTop {
            targetY = frame.minY - insetsTop - margin
        } else if frame.maxY > cv.bounds.maxY {
            targetY = frame.maxY - cv.bounds.height + margin
        } else {
            return
        }
        PerfTrace.stamp("reveal", 0, "target=\(Int(targetY)) caretY=\(Int(frame.minY)) frameH=\(Int(self.frame.height)) estimated=\(contentHeightIsEstimated)")
        (scrollView as? ClampedScrollView)?.cancelPendingScrollRestore()
        // Tell TextKit the destination before moving the clip view. Otherwise
        // it can discard the intervening heights, underestimate the document
        // and force a second full layout just to keep the caret in view.
        if !tracksEstimatedHeight, abs(targetY - cv.bounds.minY) > cv.bounds.height {
            _ = tlm.textViewportLayoutController.relocateViewport(to: start)
        }
        cv.scroll(to: NSPoint(x: cv.bounds.origin.x, y: targetY))
        scrollView.reflectScrolledClipView(cv)
        (scrollView as? ClampedScrollView)?.clampToInsets()
        if usesViewportLayout, earlyJump || (!contentHeightIsEstimated && docLength - revealOffset < 1000) {
            // A jump can revise TextKit's estimate of every unvisited
            // paragraph. Resolve the visible destination in its new coordinate
            // system before returning, without changing the selection.
            for _ in 0..<(earlyJump ? 5 : 3) {
                tlm.textViewportLayoutController.layoutViewport()
                guard let actual = caretFrame() else { break }
                let end = earlyJump
                    ? max(estimatedContentHeightFloor, actual.maxY + cv.bounds.height)
                    : (viewportEndHeight() ?? actual.maxY)
                updateViewportHeight(max(actual.maxY, end), in: scrollView)
                if actual.minY >= cv.bounds.minY && actual.maxY <= cv.bounds.maxY { break }
                let adjustedY = earlyJump ? max(0, actual.midY - cv.bounds.height / 2) : actual.maxY - cv.bounds.height + margin
                cv.scroll(to: CGPoint(x: cv.bounds.minX, y: adjustedY))
                scrollView.reflectScrolledClipView(cv)
            }
        }
    }

    /// Walk the view hierarchy above the inner scroll view to find the
    /// enclosing (page-level) scroller and ask it to reveal the caret rect.
    /// Used in `.fitsContent` where the inner scroll view cannot scroll.
    private func propagateCaretRevealToEnclosingScroller(range: NSRange) {
        guard let innerScrollView = enclosingScrollView,
              let tlm = textLayoutManager,
              let start = tlm.textContentManager?.location(
                  tlm.documentRange.location, offsetBy: range.location
              ) else { return }
        // Compute the caret rect in window coordinates so we can convert it
        // into whichever enclosing scroller we find.
        var caretRect: CGRect?
        tlm.enumerateTextLayoutFragments(from: start, options: [.ensuresLayout]) { fragment in
            caretRect = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: self.frame.origin.y)
            return false
        }
        guard let rect = caretRect else { return }
        // Convert from document-view space (container) to the inner scroll
        // view's coordinate space, then to window, so we can convert into
        // any ancestor we find.
        let container = innerScrollView.documentView ?? self
        let rectInWindow = container.convert(rect, to: nil)
        // Walk up past the inner scroll view looking for a parent NSScrollView.
        var view: NSView? = innerScrollView.superview
        while let v = view {
            if let outerScrollView = v as? NSScrollView, outerScrollView !== innerScrollView {
                guard let outerDocView = outerScrollView.documentView else { return }
                let rectInOuter = outerDocView.convert(rectInWindow, from: nil)
                outerDocView.scrollToVisible(rectInOuter)
                return
            }
            view = v.superview
        }
    }

    /// Force TextKit 2 to lay out all fragments within the current visible rect.
    /// Walks from the document head, not the viewport: a fragment's Y is the
    /// sum of the heights above it, so leaving anything above merely estimated
    /// shifts the visible content when it later settles. A viewport-scoped walk
    /// (tried as a perf win) caused content shifts, spurious caret reveals, and
    /// a bistable frame height; steady-state cost here is an enumeration over
    /// already-laid-out fragments.
    func ensureVisibleLayout() {
        guard !usesViewportLayout, let tlm = textLayoutManager else { return }
        let visBot = visibleRect.maxY
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            fragment.layoutFragmentFrame.minY <= visBot
        }
    }
}
