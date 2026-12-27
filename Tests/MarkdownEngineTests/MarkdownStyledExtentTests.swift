import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Styled selection in a Markdown block")
struct MarkdownStyledExtentTests {
    private func resolve(_ text: String, _ selection: NSRange, _ unit: MarkdownTextUnit = .styled) -> MarkdownStyledExtent? {
        let state = DocumentParseState()
        let registry = ExtensionRegistry(extensions: [StrikethroughExtension(), HighlightExtension()],
                                         referenceLinks: true)
        let tokens = state.tokens(for: text, edit: nil, registry: registry)
        return MarkdownStyledExtent.resolve(selection, in: text as NSString, blocks: state.currentBlocks, tokens: tokens, unit: unit)
    }

    @Test func choosesTheInnermostStyleAndKeepsTheDestinationSeparate() throws {
        for (markdown, target, inner, label) in [
            ("Vor **außen *Zielwort* Ende** danach", "Zielwort", "*Zielwort*", "Zielwort"),
            ("Vor **außen *Zielwort* Ende** danach", "außen", "**außen *Zielwort* Ende**", "außen *Zielwort* Ende"),
            ("[Zielwort](#ende)", "Zielwort", "[Zielwort](#ende)", "Zielwort"),
            ("[**Zielwort**](#ende)", "Zielwort", "**Zielwort**", "Zielwort"),
            ("Vor `**Zielwort**` danach", "Zielwort", "`**Zielwort**`", "**Zielwort**"),
            ("- **Öl Zielwort 🐳**", "Zielwort", "**Öl Zielwort 🐳**", "Öl Zielwort 🐳"),
            ("> ~~Zielwort~~", "Zielwort", "~~Zielwort~~", "Zielwort"),
            ("## ==Zielwort==", "Zielwort", "==Zielwort==", "Zielwort"),
        ] {
            let text = "Pätsch 👩‍💻\n\n" + markdown + "\n\n**Nachher**\n"
            let location = (text as NSString).range(of: target).location
            let scope = try #require(resolve(text, NSRange(location: location + 1, length: 0)), "\(markdown)")
            #expect((text as NSString).substring(with: scope.range) == inner)
            #expect((text as NSString).substring(with: scope.content) == label)
            #expect(resolve(text, scope.range) == scope)
        }
    }

    @Test func ignoresOpaqueBlocksImagesURLsAndPartialSelections() {
        for text in ["---\nkey: **Zielwort**\n---\n", "```\n**Zielwort**\n```",
                     "![Zielwort](bild.png)", "Vor [Text](Zielwort) danach",
                     "Vor ![Foto](Zielwort) danach", "| Name | Ort |\n| --- | --- |\n| **Zielwort** | A |"] {
            let word = (text as NSString).range(of: "Zielwort")
            #expect(resolve(text, word) == nil, "\(text)")
        }
        let text = "Vor **Zielwort** danach"
        #expect(resolve(text, NSRange(location: 2, length: 11)) == nil)
        #expect(resolve(text, NSRange(location: 9, length: 11)) == nil)
        #expect(resolve(text, NSRange(location: text.utf16.count + 1, length: 0)) == nil)
        #expect(resolve(text, NSRange(location: NSNotFound, length: 5)) == nil)
    }

    @Test func localTextUnitsUseCurrentLineAndKeepDelimitersIntact() throws {
        for (markdown, target, unit, selected, removed) in [
            ("Vor ein-Zielwort-Zwei danach.", "Zielwort", MarkdownTextUnit.word, "Zielwort", "Zielwort"),
            ("Vor **Zielwort** danach.", "Zielwort", .word, "Zielwort", "**Zielwort** "),
            ("Eins. **Hier im Zielwort.** Ende.", "Zielwort", .sentence, "Hier im Zielwort.", "**Hier im Zielwort.** "),
            ("Eins. **Hier im Zielwort.** Ende.", "Ende", .sentence, "Ende.", "Ende."),
            ("Vor *eins* und Zielwort nach **zwei**.", "Zielwort", .styled,
             "Vor *eins* und Zielwort nach **zwei**.", "Vor *eins* und Zielwort nach **zwei**."),
            ("- [ ] Zielwort\r\n- [x] Ende", "Zielwort", .block, "Zielwort", "- [ ] Zielwort\r\n"),
            ("> Vor\n> Im Zielwort danach\n> Ende", "Zielwort", .block, "Im Zielwort danach", "> Im Zielwort danach"),
            ("# Überschrift Zielwort", "Zielwort", .block, "Überschrift Zielwort", "# Überschrift Zielwort"),
            ("Öl 🐳 Zielwort", "Zielwort", .styled, "Öl 🐳 Zielwort", "Öl 🐳 Zielwort"),
        ] {
            let text = ("👨‍👩‍👦\n\n" + markdown + "\n\nBleibt.\n") as NSString
            let pos = text.range(of: target).location + 2
            let scope = try #require(resolve(text as String, NSRange(location: pos, length: 0), unit), "\(markdown)")
            #expect(text.substring(with: scope.content) == selected, "\(markdown)")
            #expect(text.substring(with: scope.range) == removed, "\(markdown)")
            #expect(resolve(text as String, scope.content, unit) == scope, "\(markdown)")
        }
    }

    @Test func endOfTextDoesNotMoveToAnotherParagraph() {
        let s = "Wort"
        #expect(resolve(s, NSRange(location: 4, length: 0), .word)?.content == NSRange(location: 0, length: 4))
        #expect(resolve(s + "\n", NSRange(location: 5, length: 0), .word) == nil)
        #expect(resolve("", .init(location: 0, length: 0), .block) == nil)
        #expect(resolve("A\n\nB", NSRange(location: 0, length: 4), .block) == nil)
    }

    @Test func findsTheLastStyledBlockInALongDocument() throws {
        let prefix = String(repeating: "**a** und `b`\n\n", count: 3000)
        let text = prefix + "Vor **Zielwort** danach"
        let range = (text as NSString).range(of: "Zielwort")
        let scope = try #require(resolve(text, range))
        #expect(scope.content == range)
        #expect(scope.range == NSRange(location: range.location - 2, length: range.length + 4))
    }

    @Test func sentenceAndWordEnumerationAgreeInBothDirections() throws {
        for line in [
            "Erstens. Wir prüfen das. Dann geht es weiter! Ende 🎶.",
            "Öl und Cafe\u{301}. Zahlen wie 13,50 EUR sind klar. Fertig?",
            "Ein Zielwort folgt auf eins. Zwei. Drei. Vier. Fünf.",
            "Anfang. Hier ist ein langer Satz mit einer Zahl 12345. Schluss!",
        ] {
            let ns = line as NSString
            for (unit, option) in [(MarkdownTextUnit.word, NSString.EnumerationOptions.byWords),
                                   (.sentence, .bySentences)] {
                var expected = [NSRange]()
                ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length),
                                       options: option) { _, range, _, _ in expected.append(range) }
                for range in expected {
                    let hit = range.location + range.length / 2
                    let value = try #require(resolve(line, NSRange(location: hit, length: 0), unit))
                    #expect(value.content == range, "\(line), \(range)")
                }
            }
        }
        let line = "Eins.\r\nHier steht Zielwort.\r\nEnde."
        let word = (line as NSString).range(of: "Zielwort")
        let sentence = try #require(resolve(line, word, .sentence))
        #expect((line as NSString).substring(with: sentence.range) == "Hier steht Zielwort.")
    }

    @Test func fastLineChecksMatchMarkerGrammar() {
        for line in ["Text. \n", "www.test", "Wort - [x] keine Aufgabe", "A--", "a * *", "x [ ]", "Öl"] {
            #expect(MarkdownStyler.hrLineRange(at: 0, in: line) == nil)
            #expect(MarkdownStyler.taskSyntaxRange(at: 1, in: line) == nil)
            #expect(MarkdownStyler.bulletSyntaxRange(at: 0, in: line) == nil)
        }
        for line in ["---\n", " \t *** \r\n", "\u{00a0}___\u{00a0}"] {
            #expect(MarkdownStyler.hrLineRange(at: 1, in: line)?.length == line.utf16.count)
        }
        for line in ["• [x] eins", "1. [ ] zwei", " \t + [ ] drei", "- [X] fertig", "١. [ ] vier"] {
            let start = (line as NSString).range(of: "[").location
            #expect(MarkdownStyler.taskSyntaxRange(at: start, in: line) != nil)
        }
        #expect(MarkdownStyler.bulletSyntaxRange(at: 0, in: "- Liste") != nil)
    }

    @MainActor @Test func selectingANestedLinkLabelRevealsItsMarkersWithoutNavigating() throws {
        for size in [1, 1500] {
            let prefix = String(repeating: "Wörter mit **Fett** und *kursiv*. ", count: size)
            let source = "Vorher\n\n" + prefix + "[**Test**](#ende) zuletzt.\n\nNachher"
            let host = try TableCellEditorTests.Harness(source)
            defer { host.close() }
            let view = host.view, text = source as NSString
            let storage = try #require(view.textStorage)
            let word = text.range(of: "Test")
            let line = text.paragraphRange(for: word)
            let marker = text.range(of: "[**Test**]").location
            let after = NSRange(location: text.range(of: "zuletzt").location + 1, length: 0)
            for selection in [after, word, line, word, after] {
                view.setSelectedRange(selection)
                let before = NSAttributedString(attributedString: storage)
                let markerFont = try #require(storage.attribute(.font, at: marker, effectiveRange: nil) as? NSFont)
                let small = host.coordinator.configuration.markers.hiddenMarkerFontSize
                #expect((markerFont.pointSize > small) == (selection == word))
                if selection == word { #expect(view.textExtent(for: .styled)?.content == word) }
                host.coordinator.restyleParagraphs([line], in: view)
                #expect(before.isEqual(to: storage), "\(size) \(selection)")
                #expect(view.string == source)
                #expect(view.selectedRange() == selection)
            }
        }
    }

    @MainActor @Test func localEmphasisChecksBothMarkersBeforeChangingEither() throws {
        let start = String(repeating: "Wörter mit **Fett** und *kursiv*. ", count: 520)
        let source = start + "Hier **Test** zuletzt.\n\nNachher"
        let host = try TableCellEditorTests.Harness(source)
        defer { host.close() }
        let view = host.view, text = source as NSString, coordinator = host.coordinator
        let storage = try #require(view.textStorage)
        let paragraph = text.paragraphRange(for: NSRange(location: 0, length: 0))
        let parsed = coordinator.parsedDocument(for: source)
        let word = text.range(of: "Test")
        let i = try #require(parsed.tokens.firstIndex { $0.contentRange == word })
        let token = parsed.tokens[i]
        let right = try #require(token.markerRanges.last)
        let first = try #require(token.markerRanges.first)
        let full = NSAttributedString(attributedString: storage)
        coordinator.previousActiveTokenIndices = []
        coordinator.activeTokenIndices = [i]
        let activate = {
            coordinator.refreshEmphasis(view, old: [], text: text, paragraph: paragraph, parsed: parsed)
        }
        coordinator.stagedStylingActive = true
        #expect(!activate())
        coordinator.stagedStylingActive = false
        storage.addAttribute(.underlineStyle, value: 1, range: right)
        let altered = NSAttributedString(attributedString: storage)
        #expect(!activate())
        #expect(altered.isEqual(to: storage))
        storage.removeAttribute(.underlineStyle, range: right)
        #expect(full.isEqual(to: storage))
        #expect(activate())
        for marker in [first, right] {
            let font = try #require(storage.attribute(.font, at: marker.location, effectiveRange: nil) as? NSFont)
            #expect(font.pointSize == 15)
        }
        #expect(storage.attributedSubstring(from: word).isEqual(to: full.attributedSubstring(from: word)))
        coordinator.previousActiveTokenIndices = [i]
        coordinator.activeTokenIndices = []
        #expect(coordinator.refreshEmphasis(view, old: [i], text: text, paragraph: paragraph, parsed: parsed))
        #expect(full.isEqual(to: storage))
    }

    @MainActor @Test func longSelectionsProduceTheSameAttributesAsFullRestyling() throws {
        let start = String(repeating: "Wörter mit **Fett** und *kursiv*. ", count: 540)
        for part in ["**Test**", "*Test*", "_Test_", "**außen *Test* Ende**", "~~Test~~"] {
            let source = "Vorher\n\n" + start + part + " zuletzt. https://example.org/weg\n\nNachher"
            let host = try TableCellEditorTests.Harness(source)
            defer { host.close() }
            let view = host.view, text = source as NSString
            let storage = try #require(view.textStorage)
            let word = text.range(of: "Test")
            let line = text.paragraphRange(for: word)
            let outside = NSRange(location: word.upperBound + 6, length: 0)
            for selection in [outside, NSRange(location: word.location + 1, length: 0), word, line, word, outside] {
                view.setSelectedRange(selection)
                let before = NSAttributedString(attributedString: storage)
                let typing = view.typingAttributes as NSDictionary
                host.coordinator.restyleParagraphs([line], in: view)
                #expect(before.isEqual(to: storage), "\(part), \(selection)")
                #expect(typing.isEqual(to: view.typingAttributes))
                #expect(view.string == source)
                #expect(view.selectedRange() == selection)
            }
        }
    }
}
