//
//  EditorPublicationEventsTests.swift
//  MarkdownEngineTests
//
//  The display text reaches the `text` binding a main-queue turn after
//  `textDidChange`. `onTextWillPublish` / `onTextDidPublish` bracket that
//  turn so an embedder can count outstanding publications instead of
//  assuming how many turns the engine takes.
//

import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Editor publication events")
struct EditorPublicationEventsTests {

    private final class Sink {
        var text: String
        var events: [String] = []
        init(_ text: String) { self.text = text }
    }

    private func makeEditor(_ text: String, rawSourceMode: Bool = false) -> (NativeTextViewCoordinator, NativeTextView, Sink) {
        _ = NSApplication.shared
        let sink = Sink(text)
        let binding = Binding<String>(get: { sink.text }, set: { sink.text = $0; sink.events.append("binding") })
        let coordinator = NativeTextViewCoordinator(
            text: binding, fontName: "SF Pro", fontSize: 16,
            isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil
        )
        var configuration = MarkdownEditorConfiguration.default
        configuration.rawSourceMode = rawSourceMode
        coordinator.configuration = configuration
        let tv = NativeTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        tv.isEditable = true
        tv.configuration = configuration
        tv.delegate = coordinator
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scrollView.documentView = tv
        coordinator.textView = tv
        coordinator.rebuildTextStorageAndStyle(tv, from: text)
        coordinator.lastSyncedText = text
        coordinator.lastComputedStorage = text
        coordinator.previousDisplayLength = (text as NSString).length
        coordinator.onTextWillPublish = { sink.events.append("will") }
        coordinator.onTextDidPublish = { sink.events.append("did") }
        return (coordinator, tv, sink)
    }

    @Test func aTaskCommandPublishesOnceAndRevealsEverySelectedMarkerUntilTheCaretLeaves() async throws {
        let start = (0..<80).map { "- [ ] Task \($0) with **text**" }.joined(separator: "\n") + "\n\nAfter"
        let (coordinator, view, sink) = makeEditor(start)
        let selection = NSRange(location: 0, length: (start as NSString).range(of: "\n\nAfter").location)
        view.setSelectedRange(selection)
        let store = try #require(view.textStorage)
        let offsets = [0, 40, 79].map { (start as NSString).range(of: "- [ ] Task \($0) ").location + 3 }
        #expect(view.setSelectedTasks(checked: true))
        #expect(view.selectedRange() == selection)
        #expect(view.pendingTaskUpdate == nil)
        #expect(coordinator.previousSelectedRange == selection)
        #expect(!view.setSelectedTasks(checked: true))
        #expect(sink.events == ["will"])
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        let done = start.replacingOccurrences(of: "[ ]", with: "[x]")
        #expect(sink.text == done)
        #expect(sink.events == ["will", "binding", "did"])
        for index in offsets {
            #expect(store.attribute(.taskCheckbox, at: index, effectiveRange: nil) == nil)
        }
        view.setSelectedRange(NSRange(location: store.length, length: 0))
        for index in offsets {
            #expect(store.attribute(.taskCheckbox, at: index, effectiveRange: nil) as? Bool == true)
            #expect(store.attribute(.strikethroughStyle, at: index + 3, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)
        }
        // A later same-length, multiline replacement must use the normal path.
        let range = NSRange(location: 0, length: store.length)
        let literal = String(repeating: "a", count: range.length)
        view.insertText(literal, replacementRange: range)
        #expect(view.string == literal)
        #expect(view.pendingTaskUpdate == nil)
        #expect(coordinator.previousSelectedRange?.length == 0)
    }

    @Test func aTaskCommandIsInertForReadOnlyAndTransientEditors() {
        let start = "- [ ] Task"
        for raw in [false, true] {
            let (coordinator, view, sink) = makeEditor(start, rawSourceMode: raw)
            view.setSelectedRange(NSRange(location: 8, length: 0))
            view.isEditable = raw
            #expect(!view.setSelectedTasks(checked: true))
            view.isEditable = true
            coordinator.isWritingToolsActive = true
            #expect(!view.setSelectedTasks(checked: true))
            coordinator.isWritingToolsActive = false
            view.editorWasDismantled = true
            #expect(!view.setSelectedTasks(checked: true))
            #expect(view.string == start)
            #expect(sink.events.isEmpty)
            #expect(view.pendingTaskUpdate == nil)
        }
    }

    @Test func equivalentUnicodePublishesLiteralSource() async {
        for raw in [false, true] {
            for (old, new) in [("é", "e\u{301}"), ("a\u{301}\u{323}", "a\u{323}\u{301}")] {
                #expect(old == new)
                #expect(!NativeTextViewCoordinator.sameSource(old, new))
                let (coordinator, view, sink) = makeEditor(old, rawSourceMode: raw)
                let all = NSRange(location: 0, length: old.utf16.count)
                view.setSelectedRange(all)
                view.insertText(new, replacementRange: all)
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async { continuation.resume() }
                }
                #expect(sink.text.utf8.elementsEqual(new.utf8))
                #expect(sink.events == ["will", "binding", "did"])
                #expect(coordinator.lastSyncedText.utf8.elementsEqual(new.utf8))
            }
        }
    }

    @Test("will fires inside textDidChange, did fires after the binding is written")
    func pairBracketsTheBindingWrite() async {
        let (_, tv, sink) = makeEditor("alpha")
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.insertText(" beta", replacementRange: NSRange(location: 5, length: 0))
        #expect(sink.events == ["will"])
        #expect(sink.text == "alpha")
        try? await Task.sleep(for: .milliseconds(50))
        #expect(sink.events == ["will", "binding", "did"])
        #expect(sink.text == "alpha beta")
    }

    @Test("raw source mode publishes through the same pair")
    func rawModeUsesTheSamePair() async {
        let (_, tv, sink) = makeEditor("alpha", rawSourceMode: true)
        tv.setSelectedRange(NSRange(location: 5, length: 0))
        tv.insertText("!", replacementRange: NSRange(location: 5, length: 0))
        #expect(sink.events == ["will"])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(sink.events == ["will", "binding", "did"])
        #expect(sink.text == "alpha!")
    }

    @Test("a delegate notification without a storage change publishes nothing")
    func noPublicationWithoutChange() async {
        let (coordinator, tv, sink) = makeEditor("alpha")
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: tv))
        try? await Task.sleep(for: .milliseconds(50))
        #expect(sink.events.isEmpty)
    }
}
