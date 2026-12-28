//
//  NativeTextViewCoordinator+Restyling.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//  Modified in this fork: pass the edit location when validating cached source.
//
//  Re-tokenization, paragraph-scoped restyling, and the inline-replacement
//  pipeline. The TextDelegate extension decides WHEN and on WHICH ranges to
//  restyle; this extension owns the tokenize cache and the actual call into
//  `TextStylingService`.
//

import AppKit

extension NativeTextViewCoordinator {
    /// Atomically rebuilds contents + base attrs + Markdown styling from storage-form `text`.
    func rebuildTextStorageAndStyle(
        _ textView: NSTextView,
        from text: String,
        invalidateLayout: Bool = false,
        startAtTop: Bool = false
    ) {
        // Suppress the re-entrant textViewDidChangeSelection that `textView.string =`
        // and the setAttributedString transfer below fire synchronously (71ms of
        // redundant styling on a 346k note); the necessary side effect is replayed once
        // at the end of this method.
        isRebuildingDocument = true
        defer { isRebuildingDocument = false }
        // Chunks queued for the previous document would style the wrong text.
        cancelStagedStyling()
        (textView as? NativeTextView)?.lastStyledAppearanceName = textView.effectiveAppearance.name
        // A rebuild means a different document (or a mode flip): drop the caret
        // ink resolved for the old one instead of carrying it into this text.
        resolvedCaretColor = nil
        // Storage is raw Markdown; only wiki links transform on display.
        // In raw source mode display IS storage — no transform, no metadata.
        let services = configuration.services
        let rawMode = configuration.rawSourceMode
        let displayText: String
        if rawMode {
            displayText = text
            wikiLinkMetadata = [:]
        } else {
            let displayState = PerfTrace.measure("wikiDisplay") {
                WikiLinkService.makeDisplayState(from: text) { services.wikiLinks.name(forID: $0) }
            }
            displayText = displayState.display
            wikiLinkMetadata = displayState.metadata
        }

        // Claimed BEFORE the assignment: `textView.string =` re-enters
        // textViewDidChangeSelection synchronously, whose updateCodeBlockSelection
        // laid out the whole (still unstyled) document — 141ms / 7714 fragments that
        // the ensureLayout below rebuilds from scratch anyway. This rebuild's own
        // ensureLayout IS that one-shot per-document layout.
        didEnsureLayoutForCurrentDocument = true
        // A different text (first open, document switch) goes in with its attributes
        // in one insertion below; only a rebuild of the same text writes attributes
        // onto the live storage.
        let textChanges = PerfTrace.measure("setString") {
            // The length check spares the O(n) bridge and compare on the first open.
            (textView.textStorage?.length ?? -1) != (displayText as NSString).length || !Self.sameSource(textView.string, displayText)
        }
        if textChanges { parseGeneration &+= 1 }
        lastSyncedText = text
        lastComputedStorage = text
        previousDisplayLength = (displayText as NSString).length
        let nsDisplay = displayText as NSString
        // Fresh document baseline: drop the incremental parse state and reseed
        // the backtick census (a stale count from the previous document would
        // force a spurious full-document restyle on the first keystroke).
        parseState.invalidate()
        pendingBacktickWindow = nil
        backtickCensusNeedsRescan = false
        previousBacktickCount = PerfTrace.measure("backtick") { MarkdownDetection.tripleBacktickCount(in: nsDisplay) }
        let fullRange = NSRange(location: 0, length: nsDisplay.length)

        let (baseFont, paragraph) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName,
            fontSize: fontSize,
            layoutBridge: layoutBridge,
            configuration: configuration
        )
        let baseAttrs: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: configuration.theme.bodyText,
            .paragraphStyle: paragraph
        ]
        // ── Root cause & fix (2026-07) ────────────────────────────────────────
        // CPU+page-fault instrumentation proved the first per-process open of a large
        // note spent 12.5s of PURE CPU (blocked=2ms), writing 69k attributes to the LIVE
        // TextKit-2 storage with per-key `addAttribute` and faulting in 315k pages / ~5GB.
        // The styled runs are therefore coalesced first (see below) and written with ONE
        // `setAttributes` per run, to a detached string that goes into the storage with
        // the text in one insertion. Replacing text the layout-connected storage already
        // held cost 160 ms for 570k characters on the Mini (Debug), attribute writes over
        // the whole live storage 210 ms; an insertion into the empty storage is nearly
        // free, so `makeNSView` no longer sets the text ahead of the first rebuild.
        guard let liveStorage = textView.textStorage else { return }
        // Only past this guard does the rebuild run to its report, so `will` always gets its `did`.
        onDocumentWillOpen?(textView)
        let storage: NSMutableAttributedString = textChanges ? NSMutableAttributedString(string: displayText) : liveStorage
        if !textChanges { liveStorage.beginEditing() }
        storage.setAttributes(baseAttrs, range: fullRange)

        // Kept for the end-of-rebuild selection replay (see below); raw mode leaves it nil.
        var parsedForReplay: ParsedDocument?
        var initialInsertion = NSRange(location: 0, length: 0)
        // A large document styles only its head here; the rest follows in background
        // chunks (see `NativeTextViewCoordinator+StagedStyling`).
        var stagedPlan: StagedStylingPlan?
        if rawMode {
            // Base attributes only — the source stays verbatim and unstyled.
            activeTokenIndices = []
            // Raw mode draws no code-block overlays; drop the styled document's
            // tokens so a later no-`parsed` refresh doesn't substring this text
            // with them.
            cachedCodeBlockTokens = []
            lastCodeSelKey = nil
        } else {
            let parsed = PerfTrace.measure("parse") { parsedDocument(for: displayText) }
            parsedForReplay = parsed
            // A rebuild replaces the text under the code-block token cache, but
            // only the typing/caret delegate paths refresh that cache — a
            // programmatic swap (document switch, external binding change) never
            // does. The deferred no-`parsed` refresh in `updateNSView` then cut
            // substrings out of THIS text with the PREVIOUS document's ranges:
            // out of range on any shorter text → NSRangeException → abort. This
            // parse is the current text's, so hand its tokens over here.
            cachedCodeBlockTokens = parsed.codeBlockTokensWithIndices
            lastCodeSelKey = nil
            let tokens = parsed.tokens
            // Style once for the caret we will install. AppKit otherwise leaves the
            // insertion point after the replacement, even when the viewport is at the top.
            let styledSelection: NSRange
            if startAtTop {
                initialInsertion.location = DocumentAST.initialInsertionLocation(in: nsDisplay, first: parsed.blocks.first)
                styledSelection = initialInsertion
            } else {
                styledSelection = textChanges ? NSRange(location: nsDisplay.length, length: 0) : textView.selectedRange()
            }
            // Hide caret from styling when read-only, else clicks reveal raw token syntax.
            let caretLocation = textView.isEditable ? styledSelection.location : -1
            activeTokenIndices = activeTokenIndices(
                parsed: parsed,
                selection: styledSelection,
                in: nsDisplay,
                suppressed: !textView.isEditable
            )
            let viewport = (textView as? NativeTextView)?.wantsViewportLayout(length: nsDisplay.length, state: parseState) == true
            stagedPlan = Self.stagedStylingPlan(blocks: parsed.blocks, length: nsDisplay.length, viewport: viewport)

            let ranges = PerfTrace.measure("style") { MarkdownStyler.styleAttributes(
                text: displayText,
                fontName: fontName,
                fontSize: fontSize,
                layoutBridge: layoutBridge,
                caretLocation: caretLocation,
                // Selection-revealed syntax (task checkboxes) needs the full
                // range, not just the caret; read-only suppresses it like the caret.
                selection: textView.isEditable ? styledSelection : nil,
                activeTokenIndices: activeTokenIndices,
                // FIX: apply .wikiLinkID attributes on load/node-switch too. Without this the uuid
                // survived only in the range-keyed wikiLinkMetadata; once a later writeback shifted a
                // link's range the metadata key missed and makeStorageState wrote [[Name]] (uuid lost).
                // wikiLinkMetadata was just refreshed by makeDisplayState above, so ranges match here.
                wikiLinkIDProvider: { [weak self] range in self?.wikiLinkID(for: range) },
                precomputedTokens: tokens,
                classified: parsed.classified,
                // Same parse the tokens came from; without it the styler ran the
                // block parser a SECOND time over the whole document per open.
                precomputedBlocks: parsed.blocks,
                // scoped=nil styles every token in the document; a staged open
                // scopes the head and leaves the rest to the background chunks.
                scopedRanges: stagedPlan.map { [$0.initial] },
                configuration: configuration
            ) }

            // ROOT CAUSE (proven by a CPU sample of the 12.5–16s first-open hang):
            // per-key `addAttribute` creates a short-lived intermediate dict on every
            // call (the run's dict grows one key at a time), each interned into
            // Foundation's global WEAK NSAttributeDictionary table. Each intermediate
            // dies at the next add, leaving a weak tombstone, so the next insert triggers
            // `-[NSConcreteHashTable rehashAround:]` to compact — O(table) per insert,
            // quadratic overall, amplified by the app's large heap (expensive objc weak
            // ops). Coalescing to non-overlapping runs and writing each with ONE
            // `setAttributes` interns exactly one LIVE dict per run — no intermediates, no
            // tombstones, no rehash thrash. First open dropped from 16s to tens of ms.
            PerfTrace.measure("runs") {
                let runs = MarkdownStyler.flattenedRuns(ranges, base: baseAttrs,
                                                        documentLength: fullRange.length)
                for (range, attrs) in runs {
                    storage.setAttributes(attrs, range: range)
                }
            }
            // The styler writes `.wikiLinkID` only for the head; the tail gets it from
            // the metadata now, because a storage rebuild that falls back to the
            // attribute (an edit next to a link, undo) would otherwise drop the ids of
            // every link the background chunks have not reached.
            if let stagedPlan {
                let head = NSMaxRange(stagedPlan.initial)
                for (key, metadata) in wikiLinkMetadata where key.location >= head {
                    guard let id = metadata.id, key.location + key.length <= fullRange.length else { continue }
                    let openLength = nsDisplay.character(at: key.location) == 0x21 ? 3 : 2   // "![[" or "[["
                    let content = NSRange(location: key.location + openLength, length: key.length - openLength - 2)
                    if content.length > 0 { storage.addAttribute(.wikiLinkID, value: id, range: content) }
                }
            }
        }

        // One edit transaction: either the new text with its attributes replaces what the
        // storage held (an insertion into the empty storage on the first open), or the
        // attribute writes above land on the live storage.
        PerfTrace.measure("transfer") {
            if textChanges {
                liveStorage.beginEditing()
                liveStorage.setAttributedString(storage)
            }
            liveStorage.endEditing()
            if startAtTop { textView.setSelectedRange(initialInsertion) }
        }

        textView.typingAttributes = TextStylingService.makeBaseTypingAttributes(
            font: baseFont,
            paragraphStyle: paragraph,
            theme: configuration.theme
        )

        if let tlm = textView.textLayoutManager {
            if invalidateLayout {
                tlm.invalidateLayout(for: tlm.documentRange)
            }
            // A staged open lays the document out chunk by chunk after the first
            // frame instead; TextKit lays the viewport out for drawing on its own.
            if stagedPlan == nil {
                PerfTrace.measure("fullLayout") { tlm.ensureLayout(for: tlm.documentRange) }
            }
        }
        if let stagedPlan {
            beginStagedStyling(stagedPlan)
        } else {
            reportDocumentOpenOnNextTurn(textView)
        }

        // The re-entrant textViewDidChangeSelection was suppressed for this rebuild
        // (isRebuildingDocument), so replay the one selection-derived side effect nothing
        // else runs afterwards: spell/grammar/quote toggles for the loaded caret. Also seed
        // the selection bookkeeping the next real selection change diffs against, so it
        // starts from the loaded document instead of the previous one's stale caret. Raw
        // mode / active Writing Tools skip both, exactly as the suppressed handler's own
        // rawSourceMode / isWritingToolsActive early-returns would have.
        if let parsed = parsedForReplay, !isWritingToolsActive {
            let finalSelection = textView.selectedRange()
            updateAutocorrectSettings(
                textView,
                caretLocation: finalSelection.location,
                codeTokens: parsed.codeTokens,
                latexTokens: parsed.latexTokens,
                allTokens: parsed.tokens
            )
            previousActiveTokenIndices = activeTokenIndices
            previousCaretLocation = finalSelection.location
            previousSelectedRange = finalSelection
        }
    }

    func restyleTextView(
        _ textView: NSTextView,
        paragraphCandidates: [NSRange],
        tokens: [MarkdownToken]? = nil,
        classified: MarkdownStyler.ClassifiedStyleTokens? = nil,
        blocks: [Block]? = nil,
        localEdit: Bool = false,
        tableInsertion: NSRange? = nil
    ) {
        // Raw mode: no restyling; typing keeps base attrs via the typing shim.
        guard !configuration.rawSourceMode else { return }
        (textView as? NativeTextView)?.lastStyledAppearanceName = textView.effectiveAppearance.name
        let (baseFont, paragraphStyle) = TextStylingService.makeBaseFontAndStyle(
            fontName: fontName,
            fontSize: fontSize,
            layoutBridge: layoutBridge,
            configuration: configuration
        )

        TextStylingService.restyle(
            textView: textView,
            layoutBridge: layoutBridge,
            paragraphCandidates: paragraphCandidates,
            baseFont: baseFont,
            paragraphStyle: paragraphStyle,
            caretLocation: textView.isEditable ? textView.selectedRange().location : -1,
            // Selection-revealed task syntax: this is the per-keystroke /
            // selection-change restyle path, so the styler needs the full
            // selected range here too (read-only suppresses it like the caret).
            selection: textView.isEditable ? textView.selectedRange() : nil,
            activeTokenIndices: activeTokenIndices,
            wikiLinkIDProvider: { [weak self] range in
                self?.wikiLinkID(for: range)
            },
            precomputedTokens: tokens,
            classified: classified,
            precomputedBlocks: blocks,
            localEdit: localEdit,
            tableInsertion: tableInsertion,
            configuration: configuration
        )
    }

    func parsedDocument(for text: String, edit: ParseEditDescriptor? = nil) -> ParsedDocument {
        let length = (text as NSString).length
        if let cachedParsedDocument, cachedParsedLength == length {
            // O(1) hit: nothing has edited the storage since the cached parse.
            if cachedParseGeneration == parseGeneration { return cachedParsedDocument }
            // Generation moved but the text may still be identical (e.g. an
            // attribute-only pass). Confirm the exact source before reuse.
            if let cachedParsedText,
               Self.sameSource(cachedParsedText, text, near: edit?.editedRange.location) {
                cachedParseGeneration = parseGeneration
                return cachedParsedDocument
            }
        }

        let tokens = parseState.tokens(for: text, edit: edit, registry: cachedExtensionRegistry)
        let tClassify = DispatchTime.now().uptimeNanoseconds
        var codeTokens: [MarkdownToken] = []
        var latexTokens: [MarkdownToken] = []
        var blockLatexTokens: [MarkdownToken] = []
        var wikiLinkTokens: [MarkdownToken] = []
        var imageEmbedTokens: [MarkdownToken] = []
        var tableTokens: [MarkdownToken] = []
        var codeBlockTokensWithIndices: [(index: Int, token: MarkdownToken)] = []
        var inlineLatexIdx: [(index: Int, token: MarkdownToken)] = []
        var blockLatexIdx: [(index: Int, token: MarkdownToken)] = []
        var imageEmbedIdx: [(index: Int, token: MarkdownToken)] = []
        var imageLinkIdx: [(index: Int, token: MarkdownToken)] = []
        var tableIdx: [(index: Int, token: MarkdownToken)] = []

        codeTokens.reserveCapacity(tokens.count / 2)
        latexTokens.reserveCapacity(tokens.count / 4)
        blockLatexTokens.reserveCapacity(tokens.count / 4)
        wikiLinkTokens.reserveCapacity(tokens.count / 4)

        for (index, token) in tokens.enumerated() {
            switch token.kind {
            case .codeBlock, .inlineCode, .frontMatter:
                codeTokens.append(token)
                if token.kind == .codeBlock {
                    codeBlockTokensWithIndices.append((index, token))
                }
            case .inlineLatex:
                latexTokens.append(token)
                inlineLatexIdx.append((index, token))
            case .blockLatex:
                blockLatexTokens.append(token)
                blockLatexIdx.append((index, token))
            case .wikiLink:
                wikiLinkTokens.append(token)
            case .imageEmbed:
                imageEmbedTokens.append(token)
                imageEmbedIdx.append((index, token))
            case .imageLink:
                imageLinkIdx.append((index, token))
            case .table:
                tableTokens.append(token)
                tableIdx.append((index, token))
            default:
                break
            }
        }

        let definitions = parseState.currentReferences
        // A definition can change a link far outside the edited paragraph.
        // Look up current positions after the text storage finishes its edit.
        if let previous = cachedParsedDocument, !previous.classified.references.hasSameTargets(as: definitions),
           !pendingReferenceRefresh {
            pendingReferenceRefresh = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingReferenceRefresh = false
                guard let view = self.textView, !view.hasMarkedText(),
                      let latest = self.cachedParsedDocument else { return }
                let text = view.string as NSString
                let scopes = latest.tokens.compactMap { token -> NSRange? in
                    guard token.kind == .link, NSMaxRange(token.range) <= text.length,
                          ReferenceLinks.isReference(token.markerRanges, in: text) else { return nil }
                    return text.paragraphRange(for: token.range)
                }
                if !scopes.isEmpty { self.restyleParagraphs(scopes, in: view) }
            }
        }
        let contents = configuration.rendersTableOfContents
            ? ContentsSnapshot(text: text as NSString, blocks: parseState.currentBlocks, tokens: tokens) : nil
        // TextKit carries the anchor across edits before it. Repaint only
        // if a heading actually changed. Resolve positions at click time.
        if let contents, let before = cachedParsedDocument?.classified.contents,
           before.labels != contents.labels, !pendingContentsRefresh {
            pendingContentsRefresh = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingContentsRefresh = false
                guard let view = self.textView, !view.hasMarkedText(),
                      let latest = self.cachedParsedDocument?.classified.contents else { return }
                let text = view.string as NSString
                let ranges = latest.markers.compactMap { marker -> NSRange? in
                    guard NSMaxRange(marker) <= text.length,
                          text.substring(with: marker).caseInsensitiveCompare("[toc]") == .orderedSame else { return nil }
                    return text.paragraphRange(for: marker)
                }
                if !ranges.isEmpty { self.restyleParagraphs(ranges, in: view) }
            }
        }
        parsedDocumentVersion &+= 1
        let parsed = ParsedDocument(
            tokens: tokens,
            blocks: parseState.currentBlocks,
            codeTokens: codeTokens,
            latexTokens: latexTokens,
            blockLatexTokens: blockLatexTokens,
            wikiLinkTokens: wikiLinkTokens,
            imageEmbedTokens: imageEmbedTokens,
            tableTokens: tableTokens,
            codeBlockTokensWithIndices: codeBlockTokensWithIndices,
            classified: MarkdownStyler.ClassifiedStyleTokens(
                inlineLatex: inlineLatexIdx, blockLatex: blockLatexIdx,
                imageEmbed: imageEmbedIdx, imageLink: imageLinkIdx,
                table: tableIdx, code: codeTokens,
                codeBlock: codeBlockTokensWithIndices.map { ($0.index, $0.token) },
                footnoteExclusions: parseState.currentFootnoteRanges, contents: contents, references: definitions),
            version: parsedDocumentVersion
        )
        cachedParsedText = text
        cachedParsedLength = length
        cachedParseGeneration = parseGeneration
        cachedParsedDocument = parsed
        PerfTrace.note {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - tClassify) / 1_000_000
            return "classify=\(String(format: "%.2f", ms))ms #tokens=\(tokens.count)"
        }
        return parsed
    }

    /// Memoized computeActiveTokenIndices — a pure function of
    /// (parsed.version, selection, suppressed) that otherwise runs up to
    /// three times per keystroke on identical inputs (pre-edit ask,
    /// selection change, textDidChange).
    func activeTokenIndices(parsed: ParsedDocument, selection: NSRange, in text: NSString, suppressed: Bool) -> Set<Int> {
        // A cell has its own Markdown editor. Activating every nested token
        // for the document caret would restyle the entire grid on each edit.
        if configuration.editsTableCells, selection.length == 0, selection.location <= text.length {
            let at = selection.location
            let nearby = MarkdownStyler.scopedSlice(parsed.classified.table, lo: max(0, at - 1), hi: at + 1)
            if nearby.contains(where: {
                NSLocationInRange(at, $0.1.range) ||
                    (at == text.length && at == NSMaxRange($0.1.range) && at > 0 && text.character(at: at - 1) != 10)
            }) { return [] }
        }
        if let memo = activeTokenMemo, memo.version == parsed.version,
           memo.selection == selection, memo.suppressed == suppressed {
            return memo.result
        }
        let result = MarkdownDetection.computeActiveTokenIndices(
            selectionRange: selection, tokens: parsed.tokens, in: text, suppressed: suppressed)
        activeTokenMemo = (parsed.version, selection, suppressed, result)
        return result
    }

    func paragraphRanges(
        in text: NSString,
        intersecting editedRange: NSRange
    ) -> [NSRange] {
        guard text.length > 0 else { return [] }
        guard editedRange.location != NSNotFound else { return [] }

        var start = editedRange.location
        let end = min(NSMaxRange(editedRange), text.length)
        if start >= text.length {
            start = max(0, text.length - 1)
        }
        if end <= start {
            return [text.paragraphRange(for: NSRange(location: start, length: 0))]
        }

        var ranges: [NSRange] = []
        var cursor = start
        while cursor < end {
            let paragraph = text.paragraphRange(for: NSRange(location: cursor, length: 0))
            ranges.append(paragraph)
            let next = NSMaxRange(paragraph)
            if next <= cursor { break }
            cursor = next
        }
        return ranges
    }

    // Entering or leaving a single, unnested emphasis span changes only
    // the markers. In very long lines a full style pass touches thousands
    // of unrelated runs. A mismatch on either side keeps the full pass.
    func refreshEmphasis(_ view: NSTextView, old: Set<Int>, text: NSString,
                         paragraph: NSRange, parsed: ParsedDocument) -> Bool {
        guard paragraph.length >= 16_384, !configuration.rawSourceMode, !stagedStylingActive,
              old == previousActiveTokenIndices, !view.hasMarkedText(),
              let coarse = Block.containing(paragraph.location, in: parsed.blocks),
              parsed.blocks[coarse].kind == .paragraph, view.isEditable,
              let storage = view.textStorage, storage.length == text.length else { return false }
        let changed = old.symmetricDifference(activeTokenIndices)
        guard changed.count == 1, let i = changed.first, parsed.tokens.indices.contains(i) else { return false }
        let token = parsed.tokens[i]
        guard token.kind == .bold || token.kind == .italic, token.markerRanges.count == 2,
              NSIntersectionRange(paragraph, token.range) == token.range,
              token.range.length < 1024, token.markerRanges[0].location == token.range.location,
              token.markerRanges[1].upperBound == token.range.upperBound else { return false }
        let width = token.kind == .bold ? 2 : 1
        guard token.markerRanges.allSatisfy({ $0.length == width }),
              token.markerRanges[0].upperBound < token.markerRanges[1].location else { return false }
        for (index, other) in parsed.tokens.enumerated()
        where index != i && NSIntersectionRange(other.range, token.range).length > 0 { return false }

        let (font, style) = TextStylingService.makeBaseFontAndStyle(fontName: fontName, fontSize: fontSize,
            layoutBridge: layoutBridge, configuration: configuration)
        let base = TextStylingService.makeBaseTypingAttributes(font: font, paragraphStyle: style, theme: configuration.theme)
        let size = configuration.markers.hiddenMarkerFontSize
        let tiny = NSFont(name: font.fontName, size: size) ?? .systemFont(ofSize: size)
        func marker(_ visible: Bool) -> [NSAttributedString.Key: Any] {
            let changes = MarkdownASTStyler.emphasisMarker(visible: visible, small: tiny, theme: configuration.theme)
            return base.merging(changes) { _, value in value }
        }
        let visible = activeTokenIndices.contains(i)
        let expected = marker(!visible) as NSDictionary
        for range in token.markerRanges {
            for location in range.location..<range.upperBound {
                if !expected.isEqual(to: storage.attributes(at: location, effectiveRange: nil)) { return false }
            }
        }
        (view as? NativeTextView)?.lastStyledAppearanceName = view.effectiveAppearance.name
        view.typingAttributes = base
        let attributes = marker(visible)
        storage.beginEditing()
        for range in token.markerRanges { storage.setAttributes(attributes, range: range) }
        storage.endEditing()
        view.setNeedsDisplay(view.visibleRect)
        (view as? NativeTextView)?.ensureVisibleLayout()
        return true
    }

    func tokenRestyleParagraphs(
        in text: NSString,
        tokens: [MarkdownToken],
        currentActiveTokenIndices: Set<Int>,
        previousActiveTokenIndices: Set<Int>
    ) -> [NSRange] {
        var paragraphs: [NSRange] = []
        let indicesToStyle = currentActiveTokenIndices.union(previousActiveTokenIndices)

        for idx in indicesToStyle where idx >= 0 && idx < tokens.count {
            let token = tokens[idx]
            paragraphs.append(text.paragraphRange(for: token.range))

            if token.kind == .codeBlock || token.kind == .blockLatex {
                for markerRange in token.markerRanges {
                    paragraphs.append(text.paragraphRange(for: markerRange))
                }
            }
        }

        return paragraphs
    }

    /// Try the line at the caret first. A group of tasks or a single
    /// replacement elsewhere may also have been restored by AppKit.
    func adoptRestoredSource(_ source: String, in view: NativeTextView) -> Bool {
        if adoptRestoredParagraph(source, in: view) { return true }
        guard !configuration.rawSourceMode, !isWritingToolsActive, !stagedStylingActive,
              view.commandCoordinator === self, view.isEditable, !view.hasMarkedText(),
              Self.sameSource(lastSyncedText, lastComputedStorage),
              let display = RestoredDisplay(before: lastSyncedText, after: source,
                                            visible: view.string, links: wikiLinkMetadata),
              let adjacent = display.additionalRestoration(in: view.textStorage) else { return false }
        let selection = view.selectedRange()
        guard selection.location != NSNotFound, NSMaxRange(selection) <= display.current.length else { return false }
        // A click on a rendered link can make AppKit defer its selection
        // styling. Rebuild if a distant edit also has to settle that move.
        switch display.change {
        case .paragraph, .formatted:
            guard selection.length == 0, selection == previousSelectedRange else { return false }
        case .tasks: break
        }
        parseGeneration &+= 1
        let parsed = parsedDocument(for: display.current as String)
        guard !parseState.frontMatterChanged, !parseState.footnoteContextChanged else { return false }
        switch display.change {
        case .paragraph(let line):
            guard let index = Block.containing(line.location, in: parsed.blocks),
                  parsed.blocks[index].kind == .paragraph, parsed.blocks[index].range == line else { return false }
            finishRestoration(source, display: display.current, in: view, selection: selection, parsed: parsed,
                              restored: [line], layout: line)
        case .formatted(let lines):
            guard let first = lines.first, let last = lines.last,
                  (first.location...last.upperBound).contains(selection.location) else { return false }
            for line in lines + adjacent {
                guard let index = Block.containing(line.location, in: parsed.blocks),
                      parsed.blocks[index].kind == .paragraph, parsed.blocks[index].range == line else { return false }
            }
            let span = NSUnionRange(first, adjacent.last ?? last)
            wikiLinkMetadata = display.links
            finishRestoration(source, display: display.current, in: view, selection: selection, parsed: parsed,
                              restored: [span], layout: span)
        case .tasks(let ticks):
            let tasks = RestoredTasks(ticks: ticks, display: display.current)
            guard let restored = tasks.affectedRanges(in: parsed.blocks),
                  let first = restored.first, let last = restored.last else { return false }
            finishRestoration(source, display: display.current, in: view, selection: selection, parsed: parsed,
                              restored: restored, layout: NSUnionRange(first, last), taskCount: ticks.count)
        }
        return true
    }

    /// A native undo may change text storage without textDidChange. The
    /// host then publishes the restored source. When both sides already
    /// agree, rebuilding the view would wipe the attributes and layout of
    /// every untouched paragraph. Limit this path to one simple line.
    func adoptRestoredParagraph(_ source: String, in view: NativeTextView) -> Bool {
        guard !configuration.rawSourceMode, !isWritingToolsActive, !stagedStylingActive, !view.hasMarkedText(),
              wikiLinkMetadata.isEmpty, Self.sameSource(lastComputedStorage, lastSyncedText),
              Self.sameSource(view.string, source) else { return false }
        let old = lastSyncedText as NSString, new = source as NSString
        let selection = view.selectedRange()
        guard selection.location != NSNotFound, NSMaxRange(selection) <= new.length else { return false }
        let line = new.paragraphRange(for: selection)
        guard line.length > 0, line.length <= 4096, line.location < old.length else { return false }
        let prior = old.paragraphRange(for: NSRange(location: line.location, length: 0))
        guard prior.location == line.location, prior.length <= 4096,
              old.length - prior.length == new.length - line.length else { return false }

        // Changing a heading into prose could join it to a neighbouring
        // paragraph. Only allow the transition between blank lines or edges.
        let start = line.location, end = NSMaxRange(line)
        let isolated = (start == 0 || (start > 1 && new.character(at: start - 2) == 10 && new.character(at: start - 1) == 10))
            && (end == new.length || new.character(at: end) == 10)
        guard Self.sameUnits(old, at: 0, new, at: 0, length: line.location),
              Self.sameUnits(old, at: NSMaxRange(prior), new, at: NSMaxRange(line),
                             length: new.length - NSMaxRange(line)),
              let kind = RestoredLine.kind(before: old.substring(with: prior),
                                           after: new.substring(with: line), isolated: isolated,
                                           caret: selection.length == 0 ? selection.location - start : nil) else { return false }
        parseGeneration &+= 1
        let parsed = parsedDocument(for: source)
        guard !parseState.frontMatterChanged, !parseState.footnoteContextChanged,
              let index = Block.containing(line.location, in: parsed.blocks) else { return false }
        let block = parsed.blocks[index]
        guard block.kind == kind, block.range == line ||
              ((kind == .list || kind == .blockquote) && NSIntersectionRange(block.range, line) == line) else { return false }
        // A quote header controls the styling of the lines below it. Rebuild
        // all of those lines together without invalidating neighbouring blocks.
        let widenQuote = kind == .blockquote && !RestoredLine.sameQuoteStructure(
            old.substring(with: prior), new.substring(with: line))
        let restored = widenQuote ? block.range : line
        finishRestoration(source, display: new, in: view, selection: selection, parsed: parsed,
                          restored: [restored], layout: line)
        return true
    }

    private func finishRestoration(_ source: String, display new: NSString, in view: NativeTextView,
                                   selection: NSRange, parsed: ParsedDocument,
                                   restored: [NSRange], layout: NSRange, taskCount: Int = 0) {
        lastSyncedText = source
        lastComputedStorage = source
        // The next proposed edit is relative to the restored text. Keeping
        // the earlier length can make that edit look like a replacement.
        previousDisplayLength = new.length
        pendingEditedRange = nil
        pendingEditCount = 0
        pendingTextMutation = nil
        pendingBacktickWindow = nil
        pendingPreEditActiveTokenIndices = nil
        activeTokenIndices = activeTokenIndices(parsed: parsed, selection: selection, in: new, suppressed: !view.isEditable)
        for group in TextStylingService.selectionStyleRegions(restored) {
            restyleTextView(view, paragraphCandidates: group, tokens: parsed.tokens,
                            classified: parsed.classified, blocks: parsed.blocks, localEdit: true)
        }
        previousActiveTokenIndices = activeTokenIndices
        previousCaretLocation = selection.location
        previousSelectedRange = selection
        updateCodeBlockSelection(textView: view, parsed: parsed)
        if let scroll = view.enclosingScrollView {
            if (taskCount >= 64 || restored.count > 1 && layout.length >= 12_000) && configuration.heightBehavior == .scrolls {
                for edge in [layout.location, layout.upperBound - 1] {
                    view.ensureLayout(forCharacterRange: new.paragraphRange(for: NSRange(location: edge, length: 0)))
                }
            } else {
                view.ensureLayout(forCharacterRange: layout)
            }
            view.recalcOverscroll(for: scroll, debugTag: "localUndo")
            (scroll as? ClampedScrollView)?.clampToInsets()
        }
    }

    func restyleParagraphs(_ paragraphs: [NSRange], in textView: NSTextView) {
        let docText = textView.string      // one O(doc) bridge, reused below
        let parsed = parsedDocument(for: docText)
        let tokens = parsed.tokens
        let nsText = docText as NSString
        activeTokenIndices = activeTokenIndices(
            parsed: parsed,
            selection: textView.selectedRange(),
            in: nsText,
            suppressed: !textView.isEditable
        )
        restyleTextView(textView, paragraphCandidates: paragraphs, tokens: tokens,
                        classified: parsed.classified, blocks: parsed.blocks)
    }

    func applyInlineReplacement(_ request: InlineReplacementRequest, to textView: NSTextView) {
        lastAppliedInlineReplacementID = request.id

        let currentText = textView.string as NSString
        let range = request.selection.displayRange
        guard range.location != NSNotFound,
              range.location + range.length <= currentText.length else {
            return
        }

        // Image embeds and node links share one path: insert DISPLAY form `![[Name]]` / `[[Name]]`
        // with the opaque suffix on the `.wikiLinkID` side-channel (displayFragmentAndID handles `!`).
        let replacementInfo = WikiLinkService.displayFragmentAndID(from: request.storageFragment)
        let replacementDisplay = replacementInfo.display
        let linkID = replacementInfo.id

        let undoActionName = request.isImageEmbedMode ? "Insert Image Embed" : "Insert Link"
        textView.breakUndoCoalescing()

        isProgrammaticEdit = true
        defer { isProgrammaticEdit = false }

        guard textView.shouldChangeText(in: range, replacementString: replacementDisplay) else {
            return
        }

        textView.textStorage?.replaceCharacters(in: range, with: replacementDisplay)

        if let linkID, !linkID.isEmpty {
            let isImage = replacementDisplay.hasPrefix("![[")
            let openLen = isImage ? 3 : 2
            let contentLength = max(0, (replacementDisplay as NSString).length - (openLen + 2))
            if contentLength > 0 {
                let contentRange = NSRange(location: range.location + openLen, length: contentLength)
                textView.textStorage?.addAttribute(.wikiLinkID, value: linkID, range: contentRange)
            }
        }

        textView.didChangeText()
        textView.undoManager?.setActionName(undoActionName)
        textView.breakUndoCoalescing()

        let caretRange = WikiLinkService.caretRangeAfterReplacing(
            displayRange: range,
            with: request.storageFragment
        )
        let documentLength = (textView.string as NSString).length
        let clampedCaret = NSRange(location: min(max(caretRange.location, 0), documentLength), length: 0)

        if let bottomTextView = textView as? NativeTextView {
            bottomTextView.suppressAutoRevealOnce = true
        }
        textView.window?.makeFirstResponder(textView)
        textView.setSelectedRange(clampedCaret)
    }
}
