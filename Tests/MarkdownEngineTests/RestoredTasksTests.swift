import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Native task history")
@MainActor
struct RestoredTasksTests {
    private func adopt(_ source: String, _ replacement: String, in requestedRange: NSRange? = nil,
                       simulate: String? = nil, raw: Bool = false, corruptTarget: Bool = false,
                       oldCaret: Int? = nil) throws -> Bool {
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
        if let oldCaret { view.setSelectedRange(NSRange(location: oldCaret, length: 0)) }
        let previous = view.string as NSString
        let after = WikiLinkService.makeDisplayState(from: simulate ?? replacement).display
        let next = after as NSString
        // Model the attributed-character restoration performed by AppKit.
        // Leave the other attributes intact, including every opaque ID.
        if previous.length == next.length {
            let differences = (0..<next.length).filter { previous.character(at: $0) != next.character(at: $0) }
            storage.beginEditing()
            for index in differences {
                let at = NSRange(location: index, length: 1)
                storage.mutableString.replaceCharacters(in: at, with: next.substring(with: at))
            }
            storage.endEditing()
        } else {
            // Replace the visible line, leaving the neighbouring link attributes intact.
            let prefix = (0..<min(previous.length, next.length)).first { previous.character(at: $0) != next.character(at: $0) }
                ?? min(previous.length, next.length)
            let at = NSRange(location: prefix, length: 0)
            let previousLine = previous.paragraphRange(for: at), newLine = next.paragraphRange(for: at)
            storage.replaceCharacters(in: previousLine, with: next.substring(with: newLine))
        }
        if corruptTarget {
            let name = next.range(of: "Name")
            storage.addAttribute(.wikiLinkID, value: "stale", range: NSRange(location: name.upperBound - 1, length: 1))
        }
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

    @Test func aDistantReplacementLeavesTheSelectionAndUnrelatedStylesAlone() throws {
        for prefix in ["Title\n\n", "Title\n\n[[Name|id-a]] and [[Name|id-b]]\n\n"] {
            let old = prefix + "Untouched paragraph\n\nOld value.\n\nLast paragraph.\n"
            let new = old.replacingOccurrences(of: "Old value.", with: "New value.")
            let at = NSRange(location: 2, length: 0)
            #expect(try adopt(old, new, in: at))
            #expect(try adopt(new, old, in: at))
            #expect(try adopt(old, new, in: NSRange(location: (WikiLinkService.makeDisplayState(from: old).display as NSString).range(of: "Last").location, length: 0)))
        }
    }

    @Test func oneDistantLineCannotChangeALinkOrHideAnotherModification() throws {
        let old = "Title\n\n[[Name|id-a]] and [[Name|id-b]]\n\nOld value.\n\nLast.\n"
        let new = old.replacingOccurrences(of: "Old value.", with: "New value.")
        let at = NSRange(location: 1, length: 0)
        for invalid in [new.replacingOccurrences(of: "id-a", with: "id-b"),
                        new.replacingOccurrences(of: "Last.", with: "Late."),
                        new.replacingOccurrences(of: "Name", with: "Same"),
                        new.replacingOccurrences(of: "New value.", with: "### Title."),
                        old.replacingOccurrences(of: "Name", with: "Same")] {
            #expect(try !adopt(old, invalid, in: at))
        }
        #expect(try !adopt(old, new, in: at, simulate: old))
        #expect(try !adopt(old, new, in: at, raw: true))
        for source in ["Title\n\n~~~\nOld value.\n~~~", "Title\n\n> Old value.\n", "Title\n\n- Old value.\n",
                       "---\nname: Old value.\n---\n\nEnd", "Title\n\n| A |\n|---|\n| Old value. |"] {
            #expect(try !adopt(source, source.replacingOccurrences(of: "Old", with: "New"), in: at))
        }
    }

    @Test func longerAndShorterCorrectionsAtADistanceKeepUnchangedLinksAndAttributes() throws {
        let start = "# Title\n\n[[Name|id-a]] and [[Name|id-b]]\n\nUntouched paragraph\n\n"
        for (one, two, tail) in [("Old value.", "This new value is longer.", "\n\nA final paragraph.\n"),
                                 ("End", "End of the document", ""),
                                 ("End", "End and more", "\n"),
                                 ("Kürzer", "Länger und schöner", "\n"),
                                 ("Old **bold** name.", "A new **bold** name.", "\n")] {
            let old = start + one + tail, new = start + two + tail
            let at = NSRange(location: 2, length: 0)
            #expect(try adopt(old, new, in: at))
            #expect(try adopt(new, old, in: at))
        }
    }

    @Test func changesAtAChunkBoundaryStillCheckTheRestOfTheDocument() throws {
        let at = NSRange(location: 2, length: 0)
        for offset in [4095, 4096, 4097] {
            let start = "Head 📎\n\n"
            let prefix = start + String(repeating: "a", count: offset - 2 - start.utf16.count) + "\n\n"
            let old = prefix + "Old.\n\nLast paragraph.\n"
            let new = prefix + "Now longer.\n\nLast paragraph.\n"
            #expect(try adopt(old, new, in: at))
            #expect(try !adopt(old, new.replacingOccurrences(of: "Last", with: "Late"), in: at))
        }
    }

    @Test func aDistantRestorationDoesNotLeaveUnrelatedMarkersRevealed() throws {
        for token in ["**strong**", "~~deleted~~", "_italic_", "`abc`"] {
            let prefix = "A \(token) word.\n\nA different **token** here.\n\n"
            let old = prefix + "Old value.\n", new = prefix + "New value.\n"
            let target = (new as NSString).range(of: "token").location + 1
            for (a, b) in [(5, target), (target, 5)] {
                #expect(try adopt(old, new, in: NSRange(location: b, length: 0), oldCaret: a))
            }
        }
    }

    @Test func aDeferredLinkSelectionAlsoRequiresStylingThePreviousParagraph() throws {
        let old = "A [Home](https://example.org) word.\n\nA different **token** here.\n\nOld value.\n"
        let new = old.replacingOccurrences(of: "Old value.", with: "New value.")
        // The text delegate leaves link selection to AppKit. A local
        // restoration of the last paragraph alone would keep stale ink.
        let prior = (old as NSString).range(of: "token").location + 1
        #expect(try !adopt(old, new, in: NSRange(location: 5, length: 0), oldCaret: prior))
    }

    @Test func rejectALiveTargetThatDiffersFromTheCachedTarget() throws {
        for token in ["[[Name|id-a]]", "![[Name|id-a|30]]", "[[Name]]"] {
            let old = "Title\n\n\(token)\n\nOld value.\n"
            let new = old.replacingOccurrences(of: "Old value.", with: "New value.")
            #expect(try !adopt(old, new, in: NSRange(location: 2, length: 0), corruptTarget: true))
        }
    }

    @Test func unequalLengthsStillCompareTheCompleteSuffix() throws {
        for offset in [0, 4095, 4096, 4097, 8195] {
            let prefix = "A\n\n", suffix = "\n\n" + String(repeating: "a", count: offset)
            let old = prefix + "Old" + suffix + "é\n"
            let accepted = prefix + "Substantially longer" + suffix + "é\n"
            let changed = prefix + "Substantially longer" + suffix + "e\u{301}\n"
            let alternate = prefix + "Substantially longer" + suffix + "ö\n"
            #expect(RestoredDisplay(before: old, after: accepted, visible: accepted, links: [:]) != nil)
            for next in [alternate, changed] {
                #expect(RestoredDisplay(before: old, after: next, visible: next, links: [:]) == nil)
            }
        }
    }

    @Test func movedOrChangedLinksRequireARebuild() throws {
        let old = "Head\n\nOld.\n\n[[Same|id-a]]\n"
        let at = NSRange(location: 2, length: 0)
        #expect(try !adopt(old, old.replacingOccurrences(of: "Old.", with: "A longer line."), in: at))
        let hidden = "Head\n\n[[Same|id-a]]\n\nOld.\n"
        let new = hidden.replacingOccurrences(of: "Old.", with: "A longer line.")
        #expect(try !adopt(hidden, new.replacingOccurrences(of: "id-a", with: "id-b"), in: at))
    }
}
