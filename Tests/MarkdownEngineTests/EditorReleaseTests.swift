import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Editor release")
@MainActor
struct EditorReleaseTests {
    @Test("Dismantle removes viewport observers even when scroll persistence returns early",
          arguments: [false, true])
    func dismantleRemovesObservers(pendingRestore: Bool) {
        let coordinator = makeCoordinator()
        if pendingRestore {
            coordinator.documentId = "note"
            coordinator.armScrollRestore(for: "note")
        }
        let scrollView = NSScrollView()
        var calls = 0
        coordinator.viewportObservers = [NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: nil
        ) { _ in calls += 1 }]
        coordinator.stagedStylingActive = true
        coordinator.stagedStylingPending = [NSRange(location: 0, length: 100)]
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        #expect(calls == 1)

        NativeTextViewWrapper.dismantleNSView(scrollView, coordinator: coordinator)
        NativeTextViewWrapper.dismantleNSView(scrollView, coordinator: coordinator)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        #expect(calls == 1)
        #expect(!coordinator.stagedStylingActive)
        #expect(coordinator.stagedStylingPending.isEmpty)
    }

    @Test("Coordinator deinit removes remaining viewport observers")
    func deinitRemovesObservers() {
        let sender = NSView()
        var calls = 0
        weak var released: NativeTextViewCoordinator?
        autoreleasepool {
            let coordinator = makeCoordinator()
            released = coordinator
            coordinator.viewportObservers = [NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: sender, queue: nil
            ) { _ in calls += 1 }]
        }
        #expect(released == nil)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: sender)
        #expect(calls == 0)
    }

    @Test("Late spell checks leave a dismantled editor alone without disabling live spell checks",
          arguments: [false, true])
    func discardLateSpellingResults(pendingRestore: Bool) {
        let coordinator = makeCoordinator()
        let view = NativeTextView(frame: .zero)
        view.string = "One \u{60}code\u{60} word"
        view.delegate = coordinator
        coordinator.textView = view
        let scroll = NSScrollView()
        scroll.documentView = view
        let code = NSRange(location: 5, length: 4)
        let spelling = view.isContinuousSpellCheckingEnabled
        let grammar = view.isGrammarCheckingEnabled
        // A live view does not have to be on screen to process a spell result.
        coordinator.cachedParsedDocument = nil
        view.setSpellingState(1, range: code)
        #expect(coordinator.cachedParsedDocument?.codeTokens.count == 1)
        if pendingRestore {
            coordinator.documentId = "note"
            coordinator.armScrollRestore(for: "note")
        }
        NativeTextViewWrapper.dismantleNSView(scroll, coordinator: coordinator)
        coordinator.cachedParsedDocument = nil
        view.setSpellingState(1, range: code)
        #expect(coordinator.cachedParsedDocument == nil)
        view.delegate = nil
        view.setSpellingState(1, range: code)
        #expect(view.isContinuousSpellCheckingEnabled == spelling)
        #expect(view.isGrammarCheckingEnabled == grammar)
        #expect(view.string == "One \u{60}code\u{60} word")
    }

    @Test("Spelling uses the parsed ranges for code, formulas, links and tables")
    func spellingRanges() {
        for body in ["`ztarget`", "```\nztarget\n```", "~~~\nztarget\n~~~",
                     "$ztarget^2$", "\\(ztarget^2\\)", "$$\nztarget\n$$", "[ztarget](./reference.md)",
                     "[[ztarget]]", "![[ztarget]]", "| One | Two |\n| --- | --- |\n| ztarget | b |"] {
            let coordinator = makeCoordinator()
            coordinator.cachedExtensionRegistry = ExtensionRegistry(
                extensions: [ParenthesizedMathExtension()], referenceLinks: true)
            let source = "Plain 🙂 before.\n\n" + body + "\n\nOutside."
            let plain = (source as NSString).range(of: "Outside")
            let inside = (source as NSString).range(of: "ztarget")
            let parsed = coordinator.parsedDocument(for: source)
            #expect(inside.location != NSNotFound)
            #expect(coordinator.isInsideSpellcheckSuppressedToken(range: inside, in: source), "\(body)")
            #expect(!coordinator.isInsideSpellcheckSuppressedToken(range: plain, in: source), "\(body)")
            #expect(coordinator.cachedParsedDocument?.version == parsed.version)
        }
    }

    @Test("Plain words inside literal dollar signs or escaping remain eligible")
    func spellingInProse() {
        for text in ["\\(ztarget^2\\)", "$ztarget$", "**ztarget**", "\\`ztarget\\`", "$5 is ztarget", "ztarget after 🙂"] {
            let coordinator = makeCoordinator()
            let range = (text as NSString).range(of: "ztarget")
            #expect(!coordinator.isInsideSpellcheckSuppressedToken(range: range, in: text))
        }
    }

    @Test("Spelling checks follow a same-length edit and never reparse an unchanged editor")
    func spellingAfterReplacingMarkup() {
        let coordinator = makeCoordinator()
        let marked = "Word `ztarget` text"
        let unmarked = "Word  ztarget  text"
        let range = (marked as NSString).range(of: "ztarget")
        #expect(coordinator.isInsideSpellcheckSuppressedToken(range: range, in: marked))
        let version = coordinator.parsedDocumentVersion
        for _ in 0..<32 {
            #expect(coordinator.isInsideSpellcheckSuppressedToken(range: range, in: marked))
        }
        #expect(coordinator.parsedDocumentVersion == version)
        coordinator.parseGeneration &+= 1
        #expect(!coordinator.isInsideSpellcheckSuppressedToken(range: range, in: unmarked))
        #expect(coordinator.parsedDocumentVersion != version)
        coordinator.parseGeneration &+= 1
        #expect(coordinator.isInsideSpellcheckSuppressedToken(range: range, in: marked))
    }

    private func makeCoordinator() -> NativeTextViewCoordinator {
        NativeTextViewCoordinator(text: .constant(""), fontName: "SF Pro", fontSize: 16,
                                  isWikiLinkActive: .constant(false), onLinkClick: nil,
                                  onInlineSelectionChange: nil)
    }
}
