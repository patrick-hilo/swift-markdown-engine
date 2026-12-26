//
//  StagedStylingTests.swift
//  MarkdownEngineTests
//
//  A large document opens with only its head styled; the rest is styled and laid
//  out in background turns, pulled forward under the viewport, and moved along by
//  edits. Whatever the order, the attributes must end up exactly as one full
//  restyle would leave them — the oracle every test here compares against.
//

import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
private func makeEditor() -> (NativeTextViewCoordinator, NativeTextView, ClampedScrollView) {
    _ = NSApplication.shared   // selection path reads NSApp.currentEvent
    let coordinator = NativeTextViewCoordinator(
        text: .constant(""), fontName: "SF Pro Text", fontSize: 14,
        isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil
    )
    let stack = HeightBehaviorStack(viewport: NSSize(width: 600, height: 400))
    stack.textView.isEditable = true
    stack.textView.delegate = coordinator
    coordinator.textView = stack.textView
    return (coordinator, stack.textView, stack.scrollView)
}

/// Around 180 kB: the default head plus four background chunks.
private func largeDocument(sections: Int = 900) -> String {
    var text = ""
    for index in 0..<sections {
        text += "## Section \(index)\n\n"
        text += "Paragraph \(index) with **bold**, *emphasis*, [link](https://example.invalid/\(index)), and `code`.\n\n"
        text += "- [ ] task \(index)\n- item\n\n1. first\n2. second\n\n> quote \(index)\n\n"
        text += "```swift\nlet value\(index) = \(index)\n```\n\n"
        if index % 40 == 0 {
            text += "| a | b |\n| --- | --- |\n| \(index) | x |\n\n"
        }
    }
    return text
}

/// The background turns are main-queue blocks; a main-actor test is itself one, so
/// it has to suspend for them to run.
@MainActor
private func pump(_ coordinator: NativeTextViewCoordinator, timeout: TimeInterval = 60) async {
    let deadline = Date(timeIntervalSinceNow: timeout)
    while coordinator.stagedStylingActive, Date() < deadline {
        try? await Task.sleep(for: .milliseconds(2))
    }
}

private let sampleStride = 11

private func expectSameStyle(
    _ staged: [[NSAttributedString.Key: AnyHashable]],
    _ reference: [[NSAttributedString.Key: AnyHashable]],
    sourceLocation: SourceLocation = #_sourceLocation
) {
    guard staged.count == reference.count else {
        Issue.record("sample counts differ: \(staged.count) vs \(reference.count)", sourceLocation: sourceLocation)
        return
    }
    if let index = zip(staged, reference).enumerated().first(where: { $0.element.0 != $0.element.1 })?.offset {
        let keys = Set(staged[index].keys).union(reference[index].keys).filter { staged[index][$0] != reference[index][$0] }
        let detail = keys.map { "\($0.rawValue): staged=\(String(describing: staged[index][$0])) reference=\(String(describing: reference[index][$0]))" }
        Issue.record("attributes differ at character \(index * sampleStride) in \(detail.joined(separator: " | "))",
                     sourceLocation: sourceLocation)
    }
}

/// Font, colour and paragraph attributes at sampled positions; attachments and images
/// are rendered per pass and never compare equal.
private func styleSamples(_ storage: NSAttributedString, stride: Int = sampleStride) -> [[NSAttributedString.Key: AnyHashable]] {
    var samples: [[NSAttributedString.Key: AnyHashable]] = []
    var index = 0
    while index < storage.length {
        var sample: [NSAttributedString.Key: AnyHashable] = [:]
        for (key, value) in storage.attributes(at: index, effectiveRange: nil) {
            if value is NSTextAttachment || value is NSImage { continue }
            if let hashable = value as? AnyHashable { sample[key] = hashable }
        }
        samples.append(sample)
        index += stride
    }
    return samples
}

@MainActor
private func fullRestyleSamples(_ coordinator: NativeTextViewCoordinator, _ textView: NativeTextView) -> [[NSAttributedString.Key: AnyHashable]] {
    let length = (textView.string as NSString).length
    coordinator.restyleParagraphs([NSRange(location: 0, length: length)], in: textView)
    return styleSamples(textView.textStorage!)
}

private func headingLocation(in text: String, fraction: Double) -> Int {
    let ns = text as NSString
    let from = Int(Double(ns.length) * fraction)
    let found = ns.range(of: "\n## Section", options: [], range: NSRange(location: from, length: ns.length - from))
    return found.location + 1
}

/// Character offset of the layout fragment at the top of the viewport.
@MainActor
private func topVisibleLocation(of textView: NativeTextView) -> Int? {
    guard let tlm = textView.textLayoutManager else { return nil }
    let y = textView.visibleRect.minY - textView.textContainerOrigin.y
    guard let fragment = tlm.textLayoutFragment(for: CGPoint(x: 0, y: y)) else { return nil }
    return tlm.offset(from: tlm.documentRange.location, to: fragment.rangeInElement.location)
}

private func fontSize(_ storage: NSTextStorage, at location: Int) -> CGFloat {
    (storage.attribute(.font, at: location, effectiveRange: nil) as? NSFont)?.pointSize ?? 0
}

@MainActor
@Suite("Staged styling of a large document", .serialized)
struct StagedStylingTests {

    @Test func layoutSamplesKeepLongLinesButBoundNearbyParagraphs() {
        let sparse = String(repeating: "Prose and 👩‍💻 more words. ", count: 950) as NSString
        let full = NativeTextView.layoutSample(in: sparse, around: 10_000, margin: 8_000, paragraphs: 128)
        #expect(full == NSRange(location: 2_000, length: 16_000))
        let empty = NativeTextView.layoutSample(in: "", around: 0, margin: 8_000, paragraphs: 128)
        #expect(empty == NSRange(location: 0, length: 0))
        for separator in ["\n", "\r", "\r\n", "\u{2029}"] {
            let item = "## 用語 📎" + separator
            let count = item.utf16.count
            let text = String(repeating: item, count: 4_000) as NSString
            let head = NativeTextView.layoutSample(in: text, around: 0, margin: 24_000, paragraphs: 256)
            #expect(head == NSRange(location: 0, length: 256 * count))
            let mid = NativeTextView.layoutSample(in: text, around: 2_000 * count + 3, margin: 8_000, paragraphs: 128)
            #expect(text.substring(with: mid) == String(repeating: item, count: 255))
            #expect(NSLocationInRange(2_000 * count + 3, mid))
            let last = NativeTextView.layoutSample(in: text, around: text.length - 1, margin: 8_000, paragraphs: 128)
            #expect(NSMaxRange(last) == text.length)
            #expect(last.length <= count * 128)
        }
    }

    @Test func firstLineInsertionStaysOutsideMarkersAndLeavesTaskGlyphsClickable() throws {
        for (text, start) in [
            ("- [ ] text\n", 6), ("* [x] item", 6), ("1. [X] next\n", 7),
            ("12. entry", 4), ("- item", 2), ("###  title\n", 5),
            ("#not-a-heading", 0), ("⭐️\n", 0), ("\n- [ ] task", 0), ("", 0),
        ] {
            let (coordinator, view, _) = makeEditor()
            coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
            #expect(view.selectedRange() == NSRange(location: start, length: 0), "\(text)")
            if text.hasPrefix("- [ ]") {
                let storage = try #require(view.textStorage)
                #expect(storage.attribute(.taskCheckbox, at: 2, effectiveRange: nil) as? Bool == false)
            }
        }
    }

    @Test func initialInsertionPointAndStylingAgreeBeforeAndAfterTheStagedOpen() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = "**Beginning**\n\n" + String(repeating: "Ordinary text in the body.\n\n", count: 12_000) + "**End**"
        let start = NSRange(location: 0, length: 0)
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        try #require(coordinator.stagedStylingActive)
        #expect(view.selectedRange() == start)
        #expect(coordinator.previousSelectedRange == start)
        #expect(coordinator.previousCaretLocation == 0)
        #expect(coordinator.previousActiveTokenIndices == coordinator.activeTokenIndices)
        let origin = scroll.contentView.bounds.minY
        await pump(coordinator)
        #expect(view.selectedRange() == start)
        #expect(abs(scroll.contentView.bounds.minY - origin) < 1)
        #expect(view.string == text)
    }

    @Test func mixedParagraphsHaveAUsableHeightBeforeTheFirstScroll() async throws {
        let short = String(repeating: "Short.\n\n", count: 6_200)
        let sentence = String(repeating: "An ordinary paragraph with words that wrap across several lines. ", count: 4)
        let prose = String(repeating: sentence + "\n\n", count: 2_100)
        let half = String(prose.prefix(prose.count / 2))
        for text in [short + prose, prose + short, half + short + half] {
            let (coordinator, view, scroll) = makeEditor()
            view.configuration.usesViewportLayoutForLargeDocuments = true
            coordinator.configuration = view.configuration
            coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
            view.recalcOverscroll(for: scroll, debugTag: "open")
            await pump(coordinator)
            try #require(!coordinator.stagedStylingActive && view.usesViewportLayout)
            let estimate = view.baseContentHeight
            #expect(view.selectedRange() == NSRange(location: 0, length: 0))
            #expect(scroll.contentView.bounds.minY < 1)
            // Measure the full document only as a test oracle. A height
            // that is off by a factor of two loses half the scroll track.
            let exact = view.measuredBaseContentHeight(minimumHeight: 1, forceFullLayout: true)
            #expect(estimate >= exact / 2 && estimate <= exact * 2)
            #expect(view.string == text)
        }
    }

    @Test func scrollingToTheLowerStopKeepsTheWritingMarginWhenTheEstimateGrows() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = String(repeating: "Ordinary text in the body.\n\n", count: 2_500) + "End."
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        await pump(coordinator)
        try #require(view.usesViewportLayout)
        let clip = scroll.contentView
        let document = try #require(scroll.documentView)
        let selection = view.selectedRange()
        let knownEnd = try #require(view.viewportEndHeight())
        // Simulate a low estimate just before a drag to the end of the track.
        view.updateViewportHeight(knownEnd / 2, in: scroll)
        let previous = document.bounds.maxY
        clip.scroll(to: CGPoint(x: 0, y: previous - clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        try #require(abs(clip.bounds.maxY - previous) < 1)
        func settle() async {
            view.scheduleViewportHeightUpdate()
            let deadline = Date().addingTimeInterval(2)
            while view.viewportHeightUpdateScheduled, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(!view.viewportHeightUpdateScheduled)
        }
        await settle()
        #expect(document.bounds.maxY > previous + clip.bounds.height)
        #expect(abs(clip.bounds.maxY - document.bounds.maxY) < 1)
        #expect(view.selectedRange() == selection)
        // Moving away on the following drag must not reapply the lower stop.
        clip.scroll(to: CGPoint(x: 0, y: clip.bounds.minY - 2 * clip.bounds.height))
        scroll.reflectScrolledClipView(clip)
        await settle()
        #expect(document.bounds.maxY - clip.bounds.maxY > clip.bounds.height)
        #expect(view.selectedRange() == selection)
    }

    @Test func targetingTheBeginningOnceDoesNotOverrideExplicitNavigation() async throws {
        let (coordinator, view, scroll) = makeEditor()
        let text = "Document\n\n" + String(repeating: "Further paragraphs.\n\n", count: 4_000) + "Target"
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        let target = (text as NSString).range(of: "Target")
        view.setSelectedRange(target)
        await pump(coordinator)
        #expect(view.selectedRange() == target)
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        await pump(coordinator)
        #expect(view.selectedRange() == target)
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        #expect(view.selectedRange() == NSRange(location: 0, length: 0))
        await pump(coordinator)
    }

    @Test func rawDocumentsRespectTheOptInAndOtherHostsKeepAppKitBehavior() {
        let (coordinator, view, _) = makeEditor()
        coordinator.configuration.rawSourceMode = true
        let text = "👩‍💻 **Draft**"
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        #expect(view.selectedRange() == NSRange(location: 0, length: 0))
        #expect(view.string == text)
        let replacement = "New \(text)"
        coordinator.rebuildTextStorageAndStyle(view, from: replacement)
        #expect(view.selectedRange() == NSRange(location: replacement.utf16.count, length: 0))
    }

    @Test func denseChunksLimitOnlyOptedInParagraphsAndKeepWholeBlocks() throws {
        let blocks = (0..<32_000).map { Block(kind: .paragraph, range: NSRange(location: $0 * 10, length: 10)) }
        let ordinary = try #require(NativeTextViewCoordinator.stagedStylingPlan(blocks: blocks, length: 320_000))
        let limited = try #require(NativeTextViewCoordinator.stagedStylingPlan(blocks: blocks, length: 320_000, viewport: true))
        #expect(ordinary.initial == limited.initial)
        #expect(ordinary.pending.first?.length == 32_000)
        #expect(limited.pending.count > ordinary.pending.count)
        #expect(limited.pending.allSatisfy { $0.length <= 4_800 && NSMaxRange($0).isMultiple(of: 10) })
        let rebuilt = NativeTextViewCoordinator.stagedChunks(blocks: blocks, from: NSMaxRange(limited.initial),
                                                            length: 320_000, viewport: true)
        #expect(rebuilt == limited.pending)
    }

    @Test func denseOutlineKeepsSlicesSmallAndRevealsTheCorrectHeading() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let unit = "## Heading\n\nA **small** point.\n\n- [ ] first\n- item\n\n"
        let text = String(repeating: unit, count: 6_000)
        let token = (unit as NSString).length
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        let storage = try #require(view.textStorage)
        try #require(view.usesViewportLayout && coordinator.stagedStylingActive)
        let pending = coordinator.stagedStylingPending
        #expect(pending.allSatisfy { $0.length <= 16_000 })
        #expect(pending.last.map(NSMaxRange) == storage.length)
        #expect(zip(pending, pending.dropFirst()).allSatisfy { NSMaxRange($0.0) == $0.1.location })
        let selection = view.selectedRange()
        let at = token * 5_400 + 3
        let plain = fontSize(storage, at: at)
        view.scrollRangeToVisible(NSRange(location: at, length: 7))
        #expect(fontSize(storage, at: at) > plain)
        #expect(view.selectedRange() == selection)
        #expect(fontSize(storage, at: token * 3_000 + 3) == plain)
        await pump(coordinator)
        #expect(!coordinator.stagedStylingActive)
        for i in [0, 465, 782, 3_000, 5_400, 5_999] {
            #expect(fontSize(storage, at: token * i + 3) > plain)
            #expect(fontSize(storage, at: token * i + 13) == plain)
        }
        let manager = try #require(view.textLayoutManager)
        let location = try #require(manager.textContentManager?.location(manager.documentRange.location, offsetBy: at))
        let fragment = try #require(manager.textLayoutFragment(for: location))
        manager.ensureLayout(for: fragment.rangeInElement)
        #expect(fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: view.textContainerOrigin.y).intersects(view.visibleRect))
        #expect(view.selectedRange() == selection)
        #expect(storage.string == text)
    }

    @Test func earlyRevealStylesTheDestinationWithoutMovingTheSelection() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = String(repeating: "A paragraph with **bold** text and a longer explanation.\n\n", count: 9_000)
            + "## Final heading\n\nLast words.\n"
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        let storage = try #require(view.textStorage)
        let target = (text as NSString).range(of: "Final heading")
        #expect(view.usesViewportLayout && coordinator.stagedStylingActive)
        let selection = view.selectedRange()
        let plainSize = fontSize(storage, at: 0)
        #expect(fontSize(storage, at: target.location) == plainSize)
        view.scrollRangeToVisible(target)
        #expect(fontSize(storage, at: target.location) > plainSize)
        #expect(scroll.contentView.bounds.minY > 0)
        #expect(view.selectedRange() == selection)
        #expect(!coordinator.stagedStylingPending.isEmpty)
        await pump(coordinator)
        #expect(!coordinator.stagedStylingActive)
        #expect(view.selectedRange() == selection)
        let manager = try #require(view.textLayoutManager)
        let at = try #require(manager.textContentManager?.location(manager.documentRange.location, offsetBy: target.location))
        let fragment = try #require(manager.textLayoutFragment(for: at))
        manager.ensureLayout(for: fragment.rangeInElement)
        #expect(fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: view.textContainerOrigin.y).intersects(view.visibleRect))
        #expect(view.string == text)
    }

    @Test func scrollingAwayDuringAnEarlyRevealTakesPrecedence() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = String(repeating: "A paragraph with a **bold** word and a longer explanation.\n\n", count: 9_000)
            + "## Final heading\n\nLast words.\n"
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        let target = (text as NSString).range(of: "Final heading")
        view.scrollRangeToVisible(target)
        #expect(scroll.contentView.bounds.minY > 0)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        await pump(coordinator)
        #expect(!coordinator.stagedStylingActive)
        #expect(abs(scroll.contentView.bounds.minY) < 1)
        #expect(view.string == text)
    }

    @Test func codeHeavyMediumDocumentUsesPartialLayoutAndCanRevealFinalBlock() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let function = "func result(_ input: Int) -> Int { return input + 1 }\n"
        let block = "## Section\n\n```swift\n" + String(repeating: function, count: 25) + "```\n\n"
        let text = String(repeating: block, count: 300) + "# Towards the end\n\nLast body.\n"
        #expect((400_000...440_000).contains(text.utf16.count))
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        #expect(view.usesViewportLayout)
        await pump(coordinator)
        #expect(!coordinator.stagedStylingActive)
        let target = (text as NSString).range(of: "return input", options: .backwards)
        view.setSelectedRange(NSRange(location: target.location, length: 0))
        view.scrollRangeToVisible(view.selectedRange())
        let layout = try #require(view.textLayoutManager)
        let at = try #require(layout.textContentManager?.location(layout.documentRange.location, offsetBy: target.location))
        let fragment = try #require(layout.textLayoutFragment(for: at))
        layout.ensureLayout(for: fragment.rangeInElement)
        #expect(fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: view.textContainerOrigin.y).intersects(view.visibleRect))
        #expect(view.selectedRange().location == target.location)
        #expect(view.string == text)
    }

    @Test func countsPhysicalParagraphsInsideABlockOnlyOnceForCRLF() {
        let state = DocumentParseState()
        _ = state.tokens(for: "> first\r\n> second\r> third\n> fourth\u{2029}> fifth", edit: nil)
        #expect(state.containsParagraphBreaks(4))
        #expect(!state.containsParagraphBreaks(5))
        state.invalidate()
        #expect(!state.containsParagraphBreaks(1))
    }

    @Test func typingAboveEightHundredLinesUsesViewportLayoutOnlyWhenTheHostOptsIn() async {
        let (coordinator, view, scroll) = makeEditor()
        let row = "A paragraph with the same reference [^note] in it. More words so 400 paragraphs exceed 32k.\n"
        for (enabled, breaks, singleBlock, expected) in [
            (true, 799, false, false), (true, 800, false, true),
            (false, 800, false, false), (true, 800, true, false)
        ] {
            view.configuration.usesViewportLayoutForLargeDocuments = enabled
            coordinator.configuration = view.configuration
            // A single unbreakable paragraph must still finish in the first pass.
            let text = (singleBlock ? String(repeating: row, count: breaks)
                        : String(repeating: row + "\n", count: breaks / 2) + (breaks % 2 == 1 ? row : "")) + "Last line"
            #expect(text.utf16.count >= NativeTextView.denseViewportThreshold)
            coordinator.rebuildTextStorageAndStyle(view, from: text)
            view.recalcOverscroll(for: scroll, debugTag: "open")
            let context = "breaks=\(breaks) enabled=\(enabled) singleBlock=\(singleBlock)"
            #expect(view.usesViewportLayout == expected, "\(context)")
            await pump(coordinator)
            #expect(!coordinator.stagedStylingActive)
            #expect(view.usesViewportLayout == expected, "\(context)")
            #expect(view.string == text)
        }
    }

    @Test func aCompactStagedDocumentKeepsViewportLayoutDuringHeightOnlyResizes() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = "# Plan\n\n" + (1...1_000).map { "Section \($0) [[Name]] 📎" }
            .joined(separator: "\n\n") + "\n\nOld value.\n"
        #expect((24_001..<32_000).contains(text.utf16.count))
        coordinator.rebuildTextStorageAndStyle(view, from: text, startAtTop: true)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        try #require(coordinator.stagedStylingActive)
        await pump(coordinator)
        #expect(view.usesViewportLayout)
        let caret = view.selectedRange()
        for height: CGFloat in [632, 668, 632] {
            scroll.setFrameSize(NSSize(width: scroll.frame.width, height: height))
            view.recalcOverscroll(for: scroll)
            #expect(view.usesViewportLayout)
            #expect(view.selectedRange() == caret)
            #expect(view.string == text)
            #expect(view.frame.height > height)
            #expect(!view.pendingFullLayoutMeasure)
        }

        // The break count alone must not change single-pass documents.
        let small = String(repeating: "A short line.\n\n", count: 1_000)
        coordinator.rebuildTextStorageAndStyle(view, from: small)
        #expect(!coordinator.stagedStylingActive)
        #expect(!view.usesViewportLayout)
    }

    @Test func denseQuotationsUseViewportLayoutWithoutChangingShortOrSparseNotes() async {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let dense = "## Title\n\n> [!NOTE]\n" + String(repeating: "> A quoted paragraph.\n", count: 2_000) + "\nFinal\n"
        let sparse = String(repeating: "A paragraph of normal prose without a line break. ", count: 900) + "\n\nFinal\n"
        let short = String(repeating: "> A\n", count: 2_000) + "\nFinal\n"
        for (text, expected) in [(sparse, false), (dense, true), (short, false)] {
            #expect(text.utf16.count < NativeTextView.viewportThreshold)
            coordinator.rebuildTextStorageAndStyle(view, from: text)
            view.recalcOverscroll(for: scroll, debugTag: "open")
            #expect(view.usesViewportLayout == expected)
            await pump(coordinator)
            #expect(!coordinator.stagedStylingActive)
            view.recalcOverscroll(for: scroll, debugTag: "localUndo")
            #expect(view.usesViewportLayout == expected)
            #expect(view.string == text)
        }
    }

    @Test func windowedLayoutFinishesAllStylingAndResetsOnShortDocument() async throws {
        let (coordinator, view, scroll) = makeEditor()
        #expect(!view.configuration.usesViewportLayoutForLargeDocuments)
        view.configuration.usesViewportLayoutForLargeDocuments = true
        coordinator.configuration = view.configuration
        let text = String(repeating: "A paragraph with **bold** text and a longer explanation.\n\n", count: 9_000)
            + "# Final heading\n\nLast words.\n"
        let length = text.utf16.count
        #expect(length > NativeTextView.viewportThreshold)
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        #expect(view.usesViewportLayout)
        await pump(coordinator)
        #expect(!coordinator.stagedStylingActive)
        #expect(view.usesViewportLayout)
        let storage = try #require(view.textStorage)
        let last = (text as NSString).range(of: "Final heading").location
        #expect(fontSize(storage, at: last) > fontSize(storage, at: 0))
        let selection = view.selectedRange()
        view.scrollToEndOfDocument(nil)
        #expect(view.selectedRange() == selection)
        #expect(scroll.contentView.bounds.minY > 0)
        #expect(view.string == text)
        coordinator.rebuildTextStorageAndStyle(view, from: "Short")
        view.recalcOverscroll(for: scroll)
        #expect(!view.usesViewportLayout)
        #expect(!view.contentHeightIsEstimated)
        #expect(view.estimatedContentHeightFloor == 0)
        #expect(view.frame.height <= scroll.contentView.bounds.height + 1)
    }

    @Test func windowedLayoutNeverAppliesToAnEmbeddedExpandingEditor() {
        let (coordinator, view, _) = makeEditor()
        view.configuration.usesViewportLayoutForLargeDocuments = true
        view.configuration.heightBehavior = .fitsContent
        view.string = String(repeating: "x", count: NativeTextView.viewportThreshold)
        coordinator.beginStagedStyling(.init(initial: NSRange(location: 0, length: 10), pending: [], viewport: true))
        #expect(!view.usesViewportLayout)
        coordinator.cancelStagedStyling()
    }

    @Test func planCutsAtBlockEndsAndCoversTheDocument() {
        let blocks = (0..<100).map { Block(kind: .paragraph, range: NSRange(location: $0 * 1_000, length: 1_000)) }
        let plan = NativeTextViewCoordinator.stagedStylingPlan(blocks: blocks, length: 100_000)!
        #expect(plan.initial == NSRange(location: 0, length: 24_000))
        #expect(plan.pending.first?.location == 24_000)
        var cursor = 24_000
        for chunk in plan.pending {
            #expect(chunk.location == cursor)
            #expect(chunk.location % 1_000 == 0 && NSMaxRange(chunk) % 1_000 == 0, "cuts fall on block ends")
            cursor = NSMaxRange(chunk)
        }
        #expect(cursor == 100_000)
        #expect(plan.pending.count == 3)
        #expect(NativeTextViewCoordinator.stagedStylingPlan(blocks: blocks, length: 24_000) == nil)
    }

    @Test func rebuildStylesTheHeadFirstAndTheRestInTheBackground() async {
        let (coordinator, textView, _) = makeEditor()
        let text = largeDocument()
        let base = coordinator.fontSize

        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        let storage = textView.textStorage!
        let early = headingLocation(in: text, fraction: 0.0)
        let late = headingLocation(in: text, fraction: 0.9)
        #expect(coordinator.stagedStylingActive)
        #expect(coordinator.stagedStylingPending.count >= 4)
        #expect(fontSize(storage, at: early + 3) > base, "the head is styled before the first frame")
        #expect(fontSize(storage, at: late + 3) == base, "the tail still carries base attributes")
        #expect(textView.pendingFullLayoutMeasure == false)

        await pump(coordinator)
        #expect(coordinator.stagedStylingActive == false)
        #expect(coordinator.stagedStylingPending.isEmpty)
        #expect(fontSize(storage, at: late + 3) > base)
        let staged = styleSamples(storage)
        expectSameStyle(staged, fullRestyleSamples(coordinator, textView))
    }

    @Test func scrollingPullsTheChunksUnderTheViewportForward() async {
        let (coordinator, textView, scrollView) = makeEditor()
        let text = largeDocument()
        let base = coordinator.fontSize
        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        textView.recalcOverscroll(for: scrollView, debugTag: "open")
        let pendingBefore = coordinator.stagedStylingPending.count
        let firstChunk = coordinator.stagedStylingPending.first
        #expect(pendingBefore >= 4)

        // Scroll deep into the document, past the first background chunks.
        let targetY = textView.frame.height * 0.85
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        textView.ensureVisibleLayout()   // what the wrapper's scroll observer does
        let anchorBefore = topVisibleLocation(of: textView)
        coordinator.styleStagedChunksAroundViewport(of: textView)
        #expect(topVisibleLocation(of: textView) == anchorBefore, "styling the chunk above keeps the top line in place")

        #expect(coordinator.stagedStylingPending.count < pendingBefore)
        #expect(coordinator.stagedStylingPending.first == firstChunk, "chunks before the viewport stay queued")
        let visible = textView.visibleRect
        let tlm = textView.textLayoutManager!
        var visibleHeading: Int?
        tlm.enumerateTextLayoutFragments(from: tlm.documentRange.location, options: [.ensuresLayout]) { fragment in
            let frame = fragment.layoutFragmentFrame
            guard frame.maxY > visible.minY else { return true }
            let start = tlm.offset(from: tlm.documentRange.location, to: fragment.rangeInElement.location)
            if (textView.string as NSString).substring(with: NSRange(location: start, length: min(3, textView.textStorage!.length - start))) == "## " {
                visibleHeading = start
                return false
            }
            return frame.minY < visible.maxY
        }
        if let visibleHeading {
            #expect(fontSize(textView.textStorage!, at: visibleHeading + 3) > base, "the viewport is styled at once")
        } else {
            Issue.record("no heading inside the viewport")
        }

        await pump(coordinator)
        #expect(coordinator.stagedStylingActive == false)
        #expect(topVisibleLocation(of: textView) == anchorBefore, "the background turns keep the top line in place")
        let staged = styleSamples(textView.textStorage!)
        expectSameStyle(staged, fullRestyleSamples(coordinator, textView))
    }

    @Test func editsMoveThePendingChunksAlong() async {
        let (coordinator, textView, _) = makeEditor()
        let text = largeDocument()
        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        let before = coordinator.stagedStylingPending
        #expect(before.count >= 4)

        // An insertion ahead of every chunk shifts them all.
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        textView.insertText("New first line\n", replacementRange: NSRange(location: 0, length: 0))
        let inserted = ("New first line\n" as NSString).length
        #expect(coordinator.stagedStylingPending.map(\.location) == before.map { $0.location + inserted })
        #expect(coordinator.stagedStylingPending.map(\.length) == before.map(\.length))

        // A deletion inside the first chunk (no fence involved) shrinks that chunk
        // and shifts the later ones.
        let first = coordinator.stagedStylingPending[0]
        let ns = textView.string as NSString
        let bold = ns.range(of: "**bold**, ", options: [], range: first)
        #expect(bold.location != NSNotFound)
        textView.insertText("", replacementRange: bold)
        #expect(coordinator.stagedStylingPending[0] == NSRange(location: first.location, length: first.length - bold.length))
        #expect(coordinator.stagedStylingPending[1].location == NSMaxRange(first) + before[1].location - NSMaxRange(before[0]) - bold.length)

        await pump(coordinator)
        #expect(coordinator.stagedStylingActive == false)
        let staged = styleSamples(textView.textStorage!)
        expectSameStyle(staged, fullRestyleSamples(coordinator, textView))
    }

    @Test func aDeletionAcrossAChunkBoundaryKeepsWhatSurvives() {
        let (coordinator, textView, _) = makeEditor()
        coordinator.rebuildTextStorageAndStyle(textView, from: largeDocument())
        let before = coordinator.stagedStylingPending
        let boundary = before[0].location
        let length = (textView.string as NSString).length
        let parsed = coordinator.parsedDocument(for: textView.string)

        // 120 characters removed: 50 from the styled head, 70 from the first chunk.
        coordinator.shiftStagedStyling(editedRange: NSRange(location: boundary - 50, length: 0), delta: -120, trusted: true,
                                       blocks: parsed.blocks, length: length - 120, wholeDocumentRestyled: false)
        let first = coordinator.stagedStylingPending[0]
        #expect(first.location == boundary - 50, "the chunk now starts where the edit starts")
        #expect(NSMaxRange(first) == NSMaxRange(before[0]) - 120)
        #expect(coordinator.stagedStylingPending[1].location == before[1].location - 120)
        #expect(coordinator.stagedStylingPending.count == before.count)

        // A replacement that swallows a whole chunk drops it.
        let victim = coordinator.stagedStylingPending[1]
        coordinator.shiftStagedStyling(editedRange: NSRange(location: victim.location - 10, length: 5), delta: 5 - (victim.length + 20), trusted: true,
                                       blocks: parsed.blocks, length: length - 120 + 5 - (victim.length + 20), wholeDocumentRestyled: false)
        #expect(coordinator.stagedStylingPending.count == before.count - 1)
        // The deletion reaches 10 characters into the chunk after the victim, so that
        // chunk now starts where the edit starts and ends shifted by the edit's delta.
        let next = coordinator.stagedStylingPending[1]
        #expect(next.location == victim.location - 10)
        #expect(NSMaxRange(next) == NSMaxRange(before[2]) - 120 + 5 - (victim.length + 20))
        coordinator.cancelStagedStyling()
    }

    @Test func untrustedEditReplansFromTheFirstPendingChunk() async {
        let (coordinator, textView, _) = makeEditor()
        let text = largeDocument()
        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        let first = coordinator.stagedStylingPending[0].location
        let length = (textView.string as NSString).length
        let parsed = coordinator.parsedDocument(for: textView.string)

        // An edit past the first pending chunk: replan from that chunk, moved by the deletion.
        coordinator.shiftStagedStyling(editedRange: NSRange(location: first + 500, length: 0), delta: -7, trusted: false,
                                       blocks: parsed.blocks, length: length, wholeDocumentRestyled: false)
        #expect(coordinator.stagedStylingPending.first?.location == first - 7)
        #expect(coordinator.stagedStylingPending.last.map(NSMaxRange) == length)

        // An edit in the styled head: text under the chunks styled since may have moved,
        // so the replan starts at the edit.
        coordinator.shiftStagedStyling(editedRange: NSRange(location: 5, length: 0), delta: 3, trusted: false,
                                       blocks: parsed.blocks, length: length, wholeDocumentRestyled: false)
        #expect(coordinator.stagedStylingPending.first?.location == 5)

        coordinator.shiftStagedStyling(editedRange: NSRange(location: 5, length: 0), delta: Int.min, trusted: false,
                                       blocks: parsed.blocks, length: length, wholeDocumentRestyled: false)
        #expect(coordinator.stagedStylingPending.first?.location == 0)

        coordinator.shiftStagedStyling(editedRange: NSRange(location: 5, length: 0), delta: 0, trusted: true,
                                       blocks: parsed.blocks, length: length, wholeDocumentRestyled: true)
        #expect(coordinator.stagedStylingPending.isEmpty)
        #expect(coordinator.stagedStylingActive, "the layout turns still have to finish")
        await pump(coordinator)
        #expect(coordinator.stagedStylingActive == false)
    }

    @Test func openMeasuresAnEstimateAndTheFinishMeasuresExactly() async {
        let (coordinator, textView, scrollView) = makeEditor()
        coordinator.rebuildTextStorageAndStyle(textView, from: largeDocument())
        textView.pendingFullLayoutMeasure = true
        textView.recalcOverscroll(for: scrollView, debugTag: "open")
        #expect(textView.pendingFullLayoutMeasure == false, "the open path never forces a full layout")
        #expect(textView.baseContentHeight > 400)

        await pump(coordinator)
        let settled = textView.baseContentHeight
        textView.pendingFullLayoutMeasure = true
        textView.recalcOverscroll(for: scrollView, debugTag: "?")
        #expect(abs(textView.baseContentHeight - settled) < 0.5, "the staged finish left the exact height")
    }

    @Test func provisionalResizeUsesSameInsetsAndFinalMeasuredHeight() async {
        let (coordinator, view, scroll) = makeEditor()
        view.textContainerInset = NSSize(width: 31, height: 13)
        coordinator.rebuildTextStorageAndStyle(view, from: largeDocument())
        view.pendingFullLayoutMeasure = true
        view.recalcOverscroll(for: scroll)
        let provisional = view.textContainerOrigin
        #expect(view.contentHeightIsEstimated)
        #expect(view.baseContentHeight > scroll.contentView.bounds.height)
        #expect(!view.pendingFullLayoutMeasure)
        await pump(coordinator)
        #expect(view.textContainerOrigin == provisional)
        let exact = view.measuredBaseContentHeight(minimumHeight: 1, forceFullLayout: true)
        #expect(abs(view.baseContentHeight - exact) < 0.5)
    }

    @Test func firstRevealAfterInvalidatingDistantCodeParagraphs() async throws {
        let (coordinator, view, scroll) = makeEditor()
        view.configuration.readingWidth = 560
        let text = String(repeating: "A paragraph of prose.\n\n```sql\nSELECT 42\nFROM sample\nLIMIT 50;\n```\n\n", count: 950)
        coordinator.rebuildTextStorageAndStyle(view, from: text)
        view.recalcOverscroll(for: scroll, debugTag: "open")
        await pump(coordinator)
        let tail = (text as NSString).range(of: "LIMIT 50;", options: .backwards)
        let storage = try #require(view.textStorage)
        // A single styling transaction touching both ends invalidates the
        // intervening layout. The code at the tail should appear in one jump.
        storage.beginEditing()
        storage.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(location: 0, length: 1))
        storage.addAttribute(.foregroundColor, value: NSColor.systemRed, range: tail)
        storage.endEditing()
        view.scrollRangeToVisible(NSRange(location: tail.location + 2, length: 0))
        let tlm = try #require(view.textLayoutManager)
        let location = try #require(tlm.textContentManager?.location(tlm.documentRange.location, offsetBy: tail.location))
        let fragment = try #require(tlm.textLayoutFragment(for: location))
        tlm.ensureLayout(for: fragment.rangeInElement)
        let line = fragment.layoutFragmentFrame.offsetBy(dx: 0, dy: view.textContainerOrigin.y)
        #expect(line.intersects(view.visibleRect), "line \(line) outside \(view.visibleRect)")
        #expect(view.string == text)
    }

    @Test func estimatedHeightFollowsTheLayoutAndARevealReachesTheTail() async {
        let (coordinator, textView, scrollView) = makeEditor()
        textView.configuration.readingWidth = 560   // the engine's own reveal path
        let text = largeDocument()
        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        textView.recalcOverscroll(for: scrollView, debugTag: "open")
        let textKitEstimate = textView.baseContentHeight
        #expect(textView.contentHeightIsEstimated)

        // Two turns: the head is laid out, then the first chunk.
        let deadline = Date(timeIntervalSinceNow: 30)
        while coordinator.stagedLayoutEnd <= 24_000, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        let extrapolated = textView.baseContentHeight

        // A reveal of a heading near the end lands even though the tail is not laid out.
        let heading = headingLocation(in: text, fraction: 0.9)
        textView.scrollRangeToVisible(NSRange(location: heading, length: 1))
        func headingRect() -> CGRect? {
            let tlm = textView.textLayoutManager!
            guard let location = tlm.textContentManager?.location(tlm.documentRange.location, offsetBy: heading),
                  let fragment = tlm.textLayoutFragment(for: location) else { return nil }
            tlm.ensureLayout(for: fragment.rangeInElement)
            return fragment.layoutFragmentFrame.offsetBy(dx: textView.textContainerOrigin.x, dy: textView.textContainerOrigin.y)
        }
        #expect(headingRect().map { $0.intersects(textView.visibleRect) } == true, "revealed: \(String(describing: headingRect())) in \(textView.visibleRect)")

        await pump(coordinator)
        let exact = textView.baseContentHeight
        #expect(textView.contentHeightIsEstimated == false)
        // The size of TextKit's error depends on the macOS/font metrics.
        // Measure our own result against its estimate on this exact device.
        #expect(abs(extrapolated - exact) < abs(textKitEstimate - exact),
                "the first chunk improves the estimate: \(textKitEstimate) → \(extrapolated), exact \(exact)")
        #expect(abs(extrapolated - exact) < exact * 0.35, "the extrapolation is close: \(extrapolated) vs \(exact)")
        #expect(headingRect().map { $0.intersects(textView.visibleRect) } == true, "still visible after the background turns")
    }

    @Test func stagedOpenMatchesTheSinglePassRebuild() async {
        let text = largeDocument()
        let (staged, stagedView, _) = makeEditor()
        staged.rebuildTextStorageAndStyle(stagedView, from: text)
        await pump(staged)

        let (single, singleView, _) = makeEditor()
        let savedLength = NativeTextViewCoordinator.stagedStylingInitialLength
        NativeTextViewCoordinator.stagedStylingInitialLength = .max   // no await until restored
        single.rebuildTextStorageAndStyle(singleView, from: text)
        NativeTextViewCoordinator.stagedStylingInitialLength = savedLength
        #expect(single.stagedStylingActive == false)

        expectSameStyle(styleSamples(stagedView.textStorage!), styleSamples(singleView.textStorage!))
    }

    @Test func wikiLinkIDsInTheTailSurviveAStorageRebuildBeforeTheChunksArrive() {
        let (coordinator, textView, _) = makeEditor()
        let text = largeDocument() + "See [[Target Note|abc-123]] and ![[Picture|img-7]] at the end.\n"
        coordinator.rebuildTextStorageAndStyle(textView, from: text)
        #expect(coordinator.stagedStylingActive)
        let display = textView.string as NSString
        let link = display.range(of: "[[Target Note]]")
        let embed = display.range(of: "![[Picture]]")
        #expect(link.location != NSNotFound && embed.location != NSNotFound)
        let storage = textView.textStorage!
        #expect(storage.attribute(.wikiLinkID, at: link.location + 2, effectiveRange: nil) as? String == "abc-123")
        #expect(storage.attribute(.wikiLinkID, at: embed.location + 3, effectiveRange: nil) as? String == "img-7")
        // The fallback storage rebuild reads the attribute, not the range-keyed metadata.
        let rebuilt = WikiLinkService.makeStorageState(from: textView.string, existingMetadata: [:], textStorage: storage)
        #expect(rebuilt.storage.contains("[[Target Note|abc-123]]"))
        #expect(rebuilt.storage.contains("![[Picture|img-7]]"))
        coordinator.cancelStagedStyling()
    }

    @Test func rebuildOfAnotherDocumentDropsTheQueue() async {
        let (coordinator, textView, _) = makeEditor()
        coordinator.rebuildTextStorageAndStyle(textView, from: largeDocument())
        #expect(coordinator.stagedStylingActive)
        coordinator.rebuildTextStorageAndStyle(textView, from: "# Short\n\nOne paragraph.\n")
        #expect(coordinator.stagedStylingActive == false)
        #expect(coordinator.stagedStylingPending.isEmpty)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.stagedStylingActive == false)
    }
}
