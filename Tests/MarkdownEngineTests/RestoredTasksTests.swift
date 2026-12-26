import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Native task history")
@MainActor
struct RestoredTasksTests {
    private func adopt(_ source: String, _ replacement: String, in requestedRange: NSRange? = nil,
                       simulate: String? = nil, raw: Bool = false) throws -> Bool {
        _ = NSApplication.shared
        let stack = HeightBehaviorStack(viewport: NSSize(width: 520, height: 360))
        let view = stack.textView
        let host = NativeTextViewCoordinator(
            text: .constant(source), fontName: "Helvetica", fontSize: 14,
            isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil)
        view.isEditable = true
        view.delegate = host
        host.textView = view
        host.configuration.rawSourceMode = raw
        host.configuration.resolvesReferenceLinks = true
        host.rebuildTextStorageAndStyle(view, from: source)
        let storage = try #require(view.textStorage)
        let previous = view.string as NSString
        let after = WikiLinkService.makeDisplayState(from: simulate ?? replacement).display
        let next = after as NSString
        // Model the attributed-character restoration performed by AppKit.
        // Leave the other attributes intact, including every opaque ID.
        guard previous.length == next.length else { return false }
        let differences = (0..<next.length).filter { previous.character(at: $0) != next.character(at: $0) }
        storage.beginEditing()
        for index in differences {
            let at = NSRange(location: index, length: 1)
            storage.mutableString.replaceCharacters(in: at, with: next.substring(with: at))
        }
        storage.endEditing()
        let selection = requestedRange ?? NSRange(location: next.length, length: 0)
        view.setSelectedRange(selection)
        let sentinel = NSAttributedString.Key("TestUnaffectedParagraph")
        let middle = next.range(of: "Untouched paragraph")
        if middle.location != NSNotFound {
            storage.addAttribute(sentinel, value: true, range: middle)
        }
        let accepted = host.adoptRestoredSource(replacement, in: view)
        if !accepted {
            #expect(host.lastSyncedText.utf8.elementsEqual(source.utf8))
            return false
        }
        if middle.location != NSNotFound {
            #expect(storage.attribute(sentinel, at: middle.location, effectiveRange: nil) as? Bool == true)
        }
        #expect(view.selectedRange() == selection)
        #expect(host.previousSelectedRange == selection)
        #expect(host.previousDisplayLength == next.length)
        #expect(host.lastSyncedText.utf8.elementsEqual(replacement.utf8))
        #expect(host.lastComputedStorage.utf8.elementsEqual(replacement.utf8))
        #expect(host.parseState.currentBlocks == BlockParser.computeBlocks(after))
        let local = NSAttributedString(attributedString: storage)
        host.rebuildTextStorageAndStyle(view, from: replacement)
        #expect(view.selectedRange() == selection)
        #expect(storage.string.utf8.elementsEqual(local.string.utf8))
        guard storage.length == local.length else { return false }
        for key: NSAttributedString.Key in [.font, .foregroundColor, .backgroundColor, .kern, .taskCheckbox,
                                            .strikethroughStyle, .underlineStyle, .baselineOffset,
                                            .paragraphStyle, .link, .wikiLinkID] {
            for index in 0..<storage.length {
                let actual = local.attribute(key, at: index, effectiveRange: nil) as? NSObject
                let expected = storage.attribute(key, at: index, effectiveRange: nil) as? NSObject
                if actual != expected {
                    Issue.record("Attribute \(key) differs at \(index) after a local task restoration")
                    break
                }
            }
        }
        return true
    }

    @Test func aSelectionCanSpanAParagraphAndUntouchedTasks() throws {
        let start = "Head\n\n- [X] One 🥇\n- [x] Two\n\nUnchanged.\n\n1. [ ] Three **bold**\n\nEnd"
        let target = start.replacingOccurrences(of: "[X]", with: "[ ]").replacingOccurrences(of: "[ ] Three", with: "[x] Three")
        #expect(try adopt(start, target))
        #expect(try adopt(target, start, in: (start as NSString).range(of: "One 🥇\n- [x] Two")))
    }

    @Test func taskChangesKeepOpaqueIdentifiersAndFormatting() throws {
        let old = "Start\n\n- [ ] [[Same|one]]\n- [x] *é* [[Same|two]]\n- [ ] **Word**\n\nOther"
        let new = old.replacingOccurrences(of: "[ ]", with: "[x]")
        #expect(try adopt(old, new))
        #expect(try adopt(new, old, in: NSRange(location: 10, length: 0)))
        let long = (0..<80).map { "- [ ] \($0) [[Same|opaque-\($0)]]" }.joined(separator: "\n")
        #expect(try adopt(long, long.replacingOccurrences(of: "[ ]", with: "[x]")))
    }

    @Test func separatedTasksDoNotEraseAnUnrelatedParagraph() throws {
        let start = "- [ ] One\n\nUntouched paragraph\n\n- [ ] Two\n\nEnd"
        #expect(try adopt(start, start.replacingOccurrences(of: "[ ]", with: "[x]")))
    }

    @Test func changeAtBufferBoundariesWithNonBMPAndCombiningText() throws {
        for offset in [4095, 4096] {
            let prefix = "A📎e\u{301}" + String(repeating: "a", count: offset - 10) + "\n\n"
            let old = prefix + "- [ ] One\n- [X] Two\n\nEnd"
            let target = prefix + "- [x] One\n- [ ] Two\n\nEnd"
            #expect((old as NSString).range(of: "[ ]").location + 1 == offset)
            #expect(try adopt(old, target))
            #expect(try !adopt(old, target.replacingOccurrences(of: "📎", with: "😀")))
        }
    }

    @Test func rejectNonTaskDeltasAndMismatches() throws {
        let old = "Start\n\n- [ ] [[Same|one]]\n- [ ] Test\n\nOther"
        let new = old.replacingOccurrences(of: "[ ]", with: "[x]")
        for invalid in [new.replacingOccurrences(of: "one", with: "two"),
                        new.replacingOccurrences(of: "Test", with: "Text"),
                        new.replacingOccurrences(of: "[x]", with: "[z]")] {
            #expect(try !adopt(old, invalid))
        }
        #expect(try !adopt(old, new, simulate: old))
        for source in ["~~~\n- [ ] Test\n~~~", "Text - [ ] Here", "---\nnames:\n- [ ] name\n---", "- [ ] Test\n\n> [ ] X"] {
            #expect(try !adopt(source, source.replacingOccurrences(of: "[ ]", with: "[x]")), "Unexpected adoption of '\(source)'")
        }
        // Two separators without a YAML key enclose a real task list.
        #expect(try adopt("---\n- [ ] name\n---", "---\n- [x] name\n---"))
        #expect(try !adopt("- [ ] Test", "- [x] Test", raw: true))
    }
}
