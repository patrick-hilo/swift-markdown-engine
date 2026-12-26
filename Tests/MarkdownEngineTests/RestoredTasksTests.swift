import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Native task history")
@MainActor
struct RestoredTasksTests {
    private func adopt(_ source: String, _ replacement: String, in requestedRange: NSRange? = nil,
                       simulate: String? = nil, raw: Bool = false, corruptTarget: Bool = false,
                       oldCaret: Int? = nil, completeLines: Bool = false) throws -> Bool {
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
        if completeLines {
            let start = after.hasPrefix("Untouched paragraph\n\n") ? "Untouched paragraph\n\n".utf16.count : 0
            let tail = after.hasSuffix("\n\nTail [[Name]].") ? "\n\nTail [[Name]].".utf16.count : 0
            let part = next.substring(with: NSRange(location: start, length: next.length - start - tail))
            storage.replaceCharacters(in: NSRange(location: start, length: previous.length - start - tail), with: part)
            let links = WikiLinkService.makeDisplayState(from: simulate ?? replacement).metadata
            for (key, value) in links {
                guard let id = value.id else { continue }
                let name = NSRange(location: key.location + 2, length: key.length - 4)
                storage.addAttribute(.wikiLinkID, value: id, range: name)
            }
        } else if previous.length == next.length {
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

    @Test func completeFormattedParagraphsRetainDuplicateNamesAndDistinctIDs() throws {
        for marker in ["**", "*", "~~"] {
            let prefix = "Untouched paragraph\n\n"
            let lines = ["First [[Name|aa]].", "Second [[Name|bb]].", "Third 👋🏼 [[Name|cc]]."]
            let before = prefix + lines.joined(separator: "\n\n")
            let after = prefix + lines.map { marker + $0 + marker }.joined(separator: "\n\n")
            for (a, b) in [(before, after), (after, before)] {
                #expect(try adopt(a, b, completeLines: true))
                #expect(try !adopt(a, b, corruptTarget: true, completeLines: true))
            }
        }
    }

    @Test func formattingOnlyTouchesChosenLinesAndPreservesBothSides() throws {
        let start = "Untouched paragraph\n\n"
        let end = "\n\nTail [[Name|later]]."
        let plain = "Text [[Name|earlier]]."
        let styled = "**" + plain + "**"
        for (a,b) in [(plain,styled), (styled,plain)] {
            let body = WikiLinkService.makeDisplayState(from: start + b).display
            let caret = NSRange(location: body.utf16.count, length: 0)
            #expect(try adopt(start+a+end, start+b+end, in: caret, completeLines: true))
        }
    }

    @Test func formattingNeverTrustsVisibleNamesAloneOrASecondUnrelatedChange() throws {
        let plain = "Untouched paragraph\n\nA [[Name|aa]]\n\nB [[Name|bb]]"
        for alternate in ["Untouched paragraph\n\n**A [[Name|ab]]**\n\n**B [[Name|bb]]**",
                          "Untouched paragraph\n\n**A [[Name|bb]]**\n\n**B [[Name|aa]]**",
                          "Untouched paragraph\n\n**A [[Name|aa]]**\n\n_B [[Name|bb]]_",
                          "Untouched paragraph\n\n**A [[Name|aa]]**\n\n**C [[Name|bb]]**",
                          "Untouched paragraph\n\n**A [[Name|aa]]**\n\n**B [[Name|bb]]**!"] {
            #expect(try !adopt(plain, alternate, completeLines: true))
        }
    }

    @Test func formattingInsideAFenceOrAnAdjacentListNeedsTheNormalRestore() throws {
        for source in ["\u{60}\u{60}\u{60}md\n\nA [[Name|n]]\n\n\u{60}\u{60}\u{60}", "- one\nA [[Name|n]]"] {
            let styled = source.replacingOccurrences(of: "A [[Name|n]]", with: "**A [[Name|n]]**")
            let display = WikiLinkService.makeDisplayState(from: styled).display as NSString
            let caret = NSRange(location: display.range(of: "**A").upperBound, length: 0)
            #expect(try !adopt(source, styled, in: caret, completeLines: true))
        }
    }

    @Test func explicitFormattingProofRejectsPartialOrUnrelatedUnlabeledLinks() throws {
        let start = "Head [[Name|fixed]].\n\n"
        let tail = "\n\nAdjacent [[Name|next]].\n\nLate [[Name|last]]."
        let text = "Sentence [[Name|center]] and [[Name|other]]."
        let old = start + text + tail
        let rich = start + "**" + text + "**" + tail
        for (a,b) in [(old,rich), (rich,old)] {
            let prev = WikiLinkService.makeDisplayState(from: a)
            let after = WikiLinkService.makeDisplayState(from: b)
            let state = try #require(RestoredDisplay(before: a, after: b, visible: after.display, links: prev.metadata))
            let storage = NSTextStorage(string: after.display)
            var names: [String: NSRange] = [:]
            for (key,value) in after.metadata {
                let id = try #require(value.id)
                let name = NSRange(location: key.location + 2, length: key.length - 4)
                names[id] = name
                storage.addAttribute(.wikiLinkID, value: id, range: name)
            }
            #expect(state.additionalRestoration(in: storage) == [])
            #expect(state.additionalRestoration(in: nil) == nil)
            for (id,name) in names {
                storage.removeAttribute(.wikiLinkID, range: NSRange(location: name.location, length: 1))
                #expect(state.additionalRestoration(in: storage) == nil)
                storage.removeAttribute(.wikiLinkID, range: name)
                let extra = state.additionalRestoration(in: storage)
                switch id {
                case "next":
                    #expect(extra == [(after.display as NSString).paragraphRange(for: name)])
                case "center", "other":
                    #expect(extra == [])
                default:
                    #expect(extra == nil)
                }
                storage.addAttribute(.wikiLinkID, value: "invalid", range: name)
                #expect(state.additionalRestoration(in: storage) == nil)
                storage.addAttribute(.wikiLinkID, value: id, range: name)
            }
        }
    }

    @Test func onlyBoundedWholeIsolatedParagraphsTrustAnIdShift() throws {
        let first = "Line [[Name|first]]."
        let second = "Line [[Name|second]]."
        for (before,after) in [
            (first+"\n"+second, "**"+first+"**\n**"+second+"**"),
            ("Other\n"+first, "Other\n**"+first+"**"),
            (first+"\nOther", "**"+first+"**\nOther"),
            (first, "Line **[[Name|first]]**."),
            (first, "**Line [[Name|FIRST]].**"),
            (first, "**Line [[Name|first]].**\n"),
            ("# "+first, "**# "+first+"**"),
            (first+"\n\n"+second, "**"+first+"**\n\n**"+second+"**\n")
        ] {
            let next = WikiLinkService.makeDisplayState(from: after)
            let old = WikiLinkService.makeDisplayState(from: before)
            #expect(RestoredDisplay(before: before, after: after, visible: next.display, links: old.metadata) == nil)
        }
        let plain = Array(repeating: first, count: 97).joined(separator: "\n\n")
        let rich = Array(repeating: "**" + first + "**", count: 97).joined(separator: "\n\n")
        #expect(RestoredDisplay(before: plain, after: rich, visible: WikiLinkService.makeDisplayState(from: rich).display,
                                links: WikiLinkService.makeDisplayState(from: plain).metadata) == nil)
    }

    @Test func pairedHtmlAndHighlightCommandsOnlyShiftTheOriginalOpaqueIds() throws {
        let start = "Untouched paragraph\n\n"
        let lines = ["First [[Name|one]].", "Second 🙂 [[Name|two]]."]
        let original = start + lines.joined(separator: "\n\n")
        for (left,right) in [("<sub>", "</sub>"), ("<sup>", "</sup>"), ("<mark>", "</mark>"),
                             ("<u>", "</u>"), ("==", "==")] {
            let styled = start + lines.map { left + $0 + right }.joined(separator: "\n\n")
            #expect(try adopt(original, styled, completeLines: true))
            #expect(try adopt(styled, original, completeLines: true))
            #expect(try !adopt(original, styled, raw: true, completeLines: true))
            #expect(try !adopt(original, styled, simulate: original, completeLines: true))
        }
    }

    @Test func wrappingAnOrderedListCannotReuseItsFormerLayout() throws {
        for marker in ["1.", "24)"] {
            let item = marker + " Start [[Name|abc]]"
            let end = "\n\nTail [[Name|later]]."
            let before = item + end
            let after = "**" + item + "**" + end
            let caret = NSRange(location: WikiLinkService.makeDisplayState(from: "**" + item + "**").display.utf16.count, length: 0)
            #expect(try !adopt(before, after, in: caret, completeLines: true))
        }
    }
}
