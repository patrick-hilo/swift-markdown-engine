import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("An already restored paragraph")
@MainActor
struct RestoredParagraphTests {
    private func adopt(_ source: String, _ replacement: String, selection: Int, compareAttributes: Bool = false,
                       replaceLineAt offset: Int? = nil) -> Bool {
        _ = NSApplication.shared
        let stack = HeightBehaviorStack(viewport: NSSize(width: 600, height: 400))
        let view = stack.textView
        let coordinator = NativeTextViewCoordinator(
            text: .constant(source), fontName: "Helvetica", fontSize: 14,
            isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil)
        view.isEditable = true
        view.delegate = coordinator
        coordinator.textView = view
        coordinator.configuration.rendersAlerts = true
        coordinator.rebuildTextStorageAndStyle(view, from: source)
        if let offset {
            let at = NSRange(location: offset, length: 0)
            let old = (source as NSString).paragraphRange(for: at)
            let new = (replacement as NSString).paragraphRange(for: at)
            view.textStorage?.replaceCharacters(in: old, with: (replacement as NSString).substring(with: new))
        } else {
            view.string = replacement
        }
        view.setSelectedRange(NSRange(location: selection, length: 0))
        guard coordinator.adoptRestoredParagraph(replacement, in: view) else { return false }
        #expect(coordinator.previousDisplayLength == replacement.utf16.count)
        #expect(coordinator.lastComputedStorage == replacement)
        #expect(coordinator.lastSyncedText == replacement)
        #expect(coordinator.parseState.currentBlocks == BlockParser.computeBlocks(replacement))
        if compareAttributes, let storage = view.textStorage {
            let local = NSAttributedString(attributedString: storage)
            coordinator.rebuildTextStorageAndStyle(view, from: replacement)
            #expect(view.selectedRange() == NSRange(location: selection, length: 0))
            for key: NSAttributedString.Key in [.font, .foregroundColor, .backgroundColor, .kern,
                                                .strikethroughStyle, .underlineStyle, .baselineOffset, .paragraphStyle, .link,
                                                .alertBarColor, .blockquoteLevel] {
                for index in 0..<storage.length {
                    let actual = local.attribute(key, at: index, effectiveRange: nil) as? NSObject
                    let expected = storage.attribute(key, at: index, effectiveRange: nil) as? NSObject
                    if actual != expected {
                        Issue.record("Attribute \(key) differs at \(index) in \(replacement)")
                        break
                    }
                }
            }
        }
        return true
    }

    @Test func quoteUndoMatchesFreshStylingOfTheEntireQuote() {
        for (prefix, one, two, suffix) in [
            ("Other\n\n> [!NOTE]\n", "> Body 🐝 **bold**", "> 222Body 🐝 **bold**", "\n> More.\n\nLast\n"),
            ("Start\n\n", "> [!TIP]", "> [!WARNING]", "\n> First\n> Second\n> Third\n\nFinal"),
            ("Start\n\n", "> [info]", "> [changed]", "\n> Plain text\n"),
            ("> Hello\n", "> Unicode ä and 👩‍💻", "> Unicode änd and 👩‍💻", "\n> World"),
            ("Outside\n\n", "> [!NOTE]", "> [!INVALID]", "\n> text\n> **bold**\n> Next\n")
        ] {
            let at = prefix.utf16.count
            let a = prefix + one + suffix, b = prefix + two + suffix
            #expect(adopt(a, b, selection: at + 2, compareAttributes: true, replaceLineAt: at))
            #expect(adopt(b, a, selection: at + 2, compareAttributes: true, replaceLineAt: at))
        }
    }

    @Test func keepQuotedStructuralEditsAndLiteralLookalikesOnTheFullPath() {
        for (a, b) in [
            ("> Line", "Line"), (">> Quote", "> Quote"), ("> > Nested", "> Nested"),
            ("> Link [a](old)", "> Link [a](new)"), ("> A [[name]]", "> B [[name]]"),
            ("> [!TIP]", "> [text](link)"), ("> [word]", "> [a b]"),
            ("~~~\n> Line\n~~~", "~~~\n> Changed\n~~~"), ("$$\n> Line\n$$", "$$\n> Changed\n$$")
        ] {
            let caret = (b as NSString).range(of: "> ").location
            #expect(!adopt(a, b, selection: caret == NSNotFound ? 0 : caret + 2))
        }
    }

    @Test func longTextComparisonIsLiteralAtEveryBufferBoundary() {
        let start = String(repeating: "α", count: 4095)
        let value = start + "📎 e\u{301}\u{327}" + String(repeating: "x", count: 28000)
        let bridged = NSTextStorage(string: value).string
        #expect(NativeTextViewCoordinator.sameSource(value, bridged))
        #expect(NativeTextViewCoordinator.sameSource(bridged, value))
        #expect(!NativeTextViewCoordinator.sameSource(bridged, value + "x"))
        #expect(!NativeTextViewCoordinator.sameSource(bridged, String(value.dropLast()) + "y"))
        let reordered = start + "📎 e\u{327}\u{301}" + String(repeating: "x", count: 28000)
        #expect(value == reordered)
        #expect(!NativeTextViewCoordinator.sameSource(bridged, reordered))
        #expect(!NativeTextViewCoordinator.sameSource(value, reordered))
        #expect(!NativeTextViewCoordinator.sameSource(bridged, value.replacingOccurrences(of: "📎", with: "📍")))
    }

    @Test func rejectsAnUnseenEditBeforeOrAfterTheRestoredLine() {
        let prefix = String(repeating: "line 📎\n\n", count: 550)
        let previous = prefix + "Old\n\n" + prefix
        let now = prefix + "New words\n\n" + prefix
        let selection = (prefix as NSString).length + 3
        #expect(adopt(previous, now, selection: selection))
        #expect(!adopt(previous, "L" + now.dropFirst(), selection: selection))
        #expect(!adopt(previous, now.dropLast(3) + "📍\n\n", selection: selection))
    }

    @Test func acceptsOrdinaryTextInEitherDirection() {
        let start = "A line\n\n# Section\n"
        let end = "A line again\n\n# Section\n"
        #expect(adopt(start, end, selection: 6))
        #expect(adopt(end, start, selection: 6))
    }

    @Test func acceptsUnchangedATXHeadingSyntaxInEitherDirection() {
        for level in 1...6 {
            let prefix = String(repeating: "#", count: level) + " "
            let before = "Top\n\n" + prefix + "Überblick\n\nParagraph.\n"
            let after = "Top\n\n" + prefix + "Ü!berblick\n\nParagraph.\n"
            #expect(adopt(before, after, selection: 7 + level))
            #expect(adopt(after, before, selection: 7 + level))
        }
    }

    @Test func rejectsHeadingStructureChangesAndLiteralLookalikes() {
        #expect(!adopt("# A\n", "## A\n", selection: 3))
        #expect(!adopt("# A\n", "A\n", selection: 1))
        #expect(!adopt("A\n", "# A\n", selection: 3))
        #expect(!adopt("# A\n", "# *A*\n", selection: 3))
        #expect(!adopt("~~~\n# A\n~~~\n", "~~~\n# B\n~~~\n", selection: 7))
        #expect(!adopt("####### A\n", "####### B\n", selection: 8))
        #expect(!adopt("# A\n", "# A\r", selection: 2))
    }

    @Test func acceptsCorrectionsAroundUnchangedInlineEmphasis() {
        for marker in ["**", "*", "_", "~~"] {
            let word = marker + "Text" + marker
            #expect(adopt("A \(word)\n", "An \(word)\n", selection: 2))
            #expect(adopt("## A \(word)\n", "## A! \(word)\n", selection: 4))
            #expect(adopt("A \(word)\n", "A \(marker)Texts\(marker)\n", selection: 6))
        }
        #expect(adopt("A **word**\n", "A word\n", selection: 2, compareAttributes: true))
        #expect(adopt("A *word*\n", "A _word_\n", selection: 2, compareAttributes: true))
        #expect(adopt("A **word**\n", "A **word*\n", selection: 2, compareAttributes: true))
    }

    @Test func inlineMarkerUndoMatchesAnIndependentFullRestyle() {
        for prefix in ["", "# ", "### "] {
            for word in ["word", "*word*", "**word**", "word**", "P*art", "_word_", "~~word~~", "A***B***"] {
                let plain = prefix + "A word here.\n"
                let edited = prefix + "A " + word + " here.\n"
                for caret in [prefix.utf16.count, prefix.utf16.count + 3] {
                    #expect(adopt(plain, edited, selection: caret, compareAttributes: true))
                    #expect(adopt(edited, plain, selection: caret, compareAttributes: true))
                }
            }
        }
    }

    @Test func keepsAnUnchangedTrailingInlineLinkLocal() {
        for prefix in ["", "# ", "### "] {
            let suffix = " [link](#part-0)\n"
            let old = prefix + "Part 4" + suffix
            let edited = prefix + "P!art 4" + suffix
            #expect(adopt(old, edited, selection: prefix.utf16.count + 3))
            #expect(adopt(edited, old, selection: prefix.utf16.count + 3))
            #expect(!adopt(old, prefix + "Part 4 [link](#part-1)\n", selection: 2))
            #expect(!adopt(old, prefix + "Part 4 ![link](#part-0)\n", selection: 2))
            #expect(!adopt(old, prefix + "Part 4 [link][ref]\n", selection: 2))
        }
        #expect(!adopt("A [Café](url)\n", "A [Cafe\u{301}](url)\n", selection: 1))
        #expect(!adopt("A [^n]\n", "AA [^n]\n", selection: 1))
    }

    @Test func restoresLeadingNumbersAndKeepsUnchangedInlineSyntax() {
        for start in ["", "# ", "## "] {
            for suffix in ["", " [link](https://example.invalid), then `code`.", " `code` and **bold**"] {
                let source = start + "Section **one**" + suffix + "\n"
                for prefix in ["2026", "Ä", "١٢"] {
                    let replacement = start + prefix + "Section **one**" + suffix + "\n"
                    let p = start.utf16.count
                    #expect(adopt(source, replacement, selection: p + prefix.utf16.count, compareAttributes: true))
                    #expect(adopt(replacement, source, selection: p, compareAttributes: true))
                }
            }
        }
    }

    @Test func restoresLiteralTextBeforeATXMarkersWithoutChangingTheirSpelling() {
        for prefix in ["X", "2026", "Hintergrund "] {
            for level in 1...6 {
                let original = String(repeating: "#", count: level) + " Section\n"
                #expect(adopt(original, prefix + original, selection: prefix.utf16.count, compareAttributes: true))
                #expect(adopt(prefix + original, original, selection: 0, compareAttributes: true))
            }
        }
    }

    @Test func restoresAnItemWithTheSameBulletAndTaskMarker() {
        for start in ["- ", "* ", "+ ", "- [ ] ", "- [x] "] {
            let original = start + "Item\n"
            let edited = start + "2026 Item\n"
            #expect(adopt(original, edited, selection: start.utf16.count + 5, compareAttributes: true))
            #expect(adopt(edited, original, selection: start.utf16.count, compareAttributes: true))
        }
    }

    @Test func leavesNewBoundariesAndChangedLinksToTheFullRebuild() {
        for (one, two) in [
            ("Item", "1. Item"), ("1) A", "1) B"), ("- [ ] A", "- [x] A"),
            ("+ old", "* old"), ("- A", "- [ ] A"), ("- [x] task", "task"),
            ("A [link](url), extra", "A [link](new), extra"),
            ("A [link](url), extra", "A [new](url), extra"),
            ("A `value`", "A `new`"), ("A [^n]", "AX [^n]"),
            ("# A", "abc## A"), ("## Old", "abc## New"), ("## A", "##A"),
            ("1 | A\n--|--", "2 | A\n--|--"), ("1. X", "2. X")
        ] {
            #expect(!adopt(one + "\n", two + "\n", selection: 1))
            #expect(!adopt(two + "\n", one + "\n", selection: 1))
        }
    }

    @Test func keepsMixedListsAndNeighbouringBlocksIntact() {
        for (prefix, one, two, suffix) in [
            ("- [x] Done\n", "- [ ] Item", "- [ ] 2026 Item", "\n- item\n1. A\n2. B\n"),
            ("1. First\n", "* Item", "* 7 Item", "\n+ Last\n"),
            ("**Lead**\n\n", "## Example", "7## Example", "\n\nA [link](https://example.invalid)\n"),
            ("Before\n\n", "## Title", "## 2026 Title", "\n\n## Next\n\nLast\n"),
            ("Header\n\n", "A [site](a), text", "An [site](a), text", "\n\nFinal\n")
        ] {
            let loc = prefix.utf16.count
            let a = prefix + one + suffix, b = prefix + two + suffix
            #expect(adopt(a, b, selection: loc + 2, compareAttributes: true, replaceLineAt: loc))
            #expect(adopt(b, a, selection: loc + 2, compareAttributes: true, replaceLineAt: loc))
        }
        for (before, after) in [("", "Next\n"), ("Before\n", ""), ("Last\n", "Next\n")] {
            let a = before + "## Title\n" + after, b = before + "2026## Title\n" + after
            #expect(!adopt(a, b, selection: before.utf16.count + 3))
            #expect(!adopt(b, a, selection: before.utf16.count + 3))
        }
    }

    @Test func editsProseOnEitherSideOfUnchangedLinksAndCode() {
        let source = "Absatz mit **Text**, [Link](https://example.invalid), und `code`.\n"
        for (insertion, changed) in [
            ("[Link]", "2026[Link]"), ("und", "und neuer Text"), ("und", "und im Frühsommer"),
            ("`code`.", "`code` am Ende."), ("**Text**", "**Text** für eine E-Mail")
        ] {
            let other = source.replacingOccurrences(of: insertion, with: changed)
            #expect(adopt(source, other, selection: 2, compareAttributes: true))
            #expect(adopt(other, source, selection: 2, compareAttributes: true))
        }
        for (a, b) in [
            ("T [A](x) [B](y)", "T [B](y) [A](x)"),
            ("T [A](x) `C`", "T [A](x) `c`"),
            ("T [A](x) `C`", "T [A](x) `C` `C`"),
            ("T A [[id]]", "T B [[id]]"), ("T [Ref][id]", "Tok [Ref][id]"),
            ("T ![A](x)", "Tab ![A](x)"), ("T [^a]", "Tab [^a]"),
            ("T `Open", "Tab `Open"), ("T ```A```", "Tab ```A```")
        ] {
            #expect(!adopt(a, b, selection: 1))
        }
    }

    @Test func restoresTypingInsideOneLabelOrCodeSpanAtTheCaret() {
        for prefix in ["Body text ", "## Überblick ", "- [ ] Prüfen "] {
            for span in ["[Name](#target)", "`Name`", "[`Name`](https://example.invalid)", "[``Name``](url)"] {
                let plain = prefix + span + " in [two](other)\n"
                let start = (plain as NSString).range(of: "Name").location
                for offset in [start, start + 2, start + 4] {
                    let inserted = "Ö2"
                    let replacement = (plain as NSString).replacingCharacters(
                        in: NSRange(location: offset, length: 0), with: inserted)
                    #expect(adopt(plain, replacement, selection: offset + 2, compareAttributes: true))
                    #expect(adopt(replacement, plain, selection: offset, compareAttributes: true))
                    #expect(!adopt(plain, replacement, selection: prefix.utf16.count - 1))
                }
            }
        }
    }

    @Test func doesNotTreatOtherEditsAsNativeTypingInsideASpan() {
        let line = "Text [Name](url) and `value`"
        for (start, end) in [
            ("url", "urlX"), ("Name", "Other"), ("Name", "Name*"),
            ("Name", "**Name**"), ("Name", "[Name]"), ("value", "X`value"),
            ("value", "Value"), ("value", "value\nx")
        ] {
            let changed = line.replacingOccurrences(of: start, with: end)
            let at = (line as NSString).range(of: start).location
            for offset in 0...end.utf16.count {
                #expect(!adopt(line, changed, selection: at + offset))
            }
        }
        #expect(!adopt("T [A](a) [B](b)", "T [AA](a) [B](B)", selection: 4))
        #expect(!adopt("T [A][b]", "T [AX][b]", selection: 5))
        #expect(!adopt("T ![A](b)", "T ![AX](b)", selection: 6))
        #expect(!adopt("T [Café](c)", "T [Cafe\u{301}](c)", selection: 8))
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
