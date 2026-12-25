import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("An already restored paragraph")
@MainActor
struct RestoredParagraphTests {
    private func adopt(_ source: String, _ replacement: String, selection: Int) -> Bool {
        _ = NSApplication.shared
        let stack = HeightBehaviorStack(viewport: NSSize(width: 600, height: 400))
        let view = stack.textView
        let coordinator = NativeTextViewCoordinator(
            text: .constant(source), fontName: "Helvetica", fontSize: 14,
            isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil)
        view.isEditable = true
        view.delegate = coordinator
        coordinator.textView = view
        coordinator.rebuildTextStorageAndStyle(view, from: source)
        view.string = replacement
        view.setSelectedRange(NSRange(location: selection, length: 0))
        guard coordinator.adoptRestoredParagraph(replacement, in: view) else { return false }
        #expect(coordinator.lastComputedStorage == replacement)
        #expect(coordinator.lastSyncedText == replacement)
        #expect(coordinator.parseState.currentBlocks == BlockParser.computeBlocks(replacement))
        return true
    }

    @Test func acceptsOrdinaryTextInEitherDirection() {
        let start = "A line\n\n# Section\n"
        let end = "A line again\n\n# Section\n"
        #expect(adopt(start, end, selection: 6))
        #expect(adopt(end, start, selection: 6))
    }

    @Test func fallsBackForStructuralOrDistantChanges() {
        #expect(!adopt("A\n\nB\n", "A\n\nC\n", selection: 0))
        #expect(!adopt("A\n\nB\n", "C\n\nD\n", selection: 0))
        #expect(!adopt("A\n", "**A**\n", selection: 1))
        #expect(!adopt("A\n", "A", selection: 1))
        #expect(!adopt("A\n\n[[Name|id]]", "AA\n\n[[Name]]", selection: 1))
        #expect(!adopt("~~~\nBody\n~~~\n", "~~~\nLine\n~~~\n", selection: 5))
    }
}
