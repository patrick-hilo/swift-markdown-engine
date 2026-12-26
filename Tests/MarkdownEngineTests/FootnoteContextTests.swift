import AppKit
import Testing
@testable import MarkdownEngine

private struct Footnote: MarkdownExtension {
    let id = "test.footnote"
    let inline: InlineSyntax? = InlineSyntax(open: "[^", close: "]", parsesContent: false,
        rejectsOpenerRun: false, isFootnoteReference: true)
    func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [.baselineOffset: 4] }
    func html(childrenHTML: String) -> String { "<sup>\(childrenHTML)</sup>" }
}

struct FootnoteContextTests {
    @Test func activatingLinkGrammarRebuildsTheCensusForTheUnchangedBuffer() {
        let source = "[Example][site] and [^n]\n\n[site]: #top\n\n`[^hidden]`\n"
        let state = DocumentParseState()
        let enabled = ExtensionRegistry(extensions: [Footnote()], referenceLinks: true)
        for _ in 0..<2 {
            _ = state.tokens(for: source, edit: nil, registry: .empty)
            #expect(state.currentReferences == .empty)
            let tokens = state.tokens(for: source, edit: nil, registry: enabled)
            #expect(state.currentReferences != .empty)
            #expect(tokens.filter { $0.kind == .extensionSpan("test.footnote") }.count == 1)
            #expect(state.currentFootnoteRanges == FootnoteContext.protectedRanges(in: source as NSString))
        }
    }

    @Test func linkPairsAtBothEdgesOfTheEditAgreeWithALiteralScan() {
        for text in ["", "[", "]", "[^", "]:", "[x^ ]x:", "[[^a]]:", "]:[^]:[^", "🙂[x^字]:"] {
            let old = Array(text.utf16)
            let initial = LinkMarkerCounts(old)
            for i in 0...old.count {
                for j in i...old.count {
                    for replacement in ["", ":", "]", "^[^", "[", "][", "]:[^a]:", "ä"] {
                        let insert = Array(replacement.utf16)
                        let diff = BufferDiff(changeStart: i, changeEndOld: j, changeEndNew: i + insert.count,
                                              delta: insert.count - (j - i))
                        var new = old
                        new.replaceSubrange(i..<j, with: insert)
                        let result = initial.updating(diff, old: old, new: new)
                        let pairs = zip(new, new.dropFirst())
                        #expect(result.footnote == pairs.filter { $0 == 91 && $1 == 94 }.count)
                        #expect(result.definition == pairs.filter { $0 == 93 && $1 == 58 }.count)
                    }
                }
            }
        }
    }

    @Test func firstAndLastDelimiterMayBeIntroducedOrRemovedByDeletingOneCharacter() {
        let registry = ExtensionRegistry(extensions: [Footnote()], referenceLinks: true)
        let state = DocumentParseState()
        var source = "Read [a][b]. [x^one]\n\n[b]x: #top\n\n`[x^ignore]`\n"
        _ = state.tokens(for: source, edit: nil, registry: registry)
        for (old, next) in [("[x^", "[^"), ("]x:", "]:"), ("[x^", "[^"),
                            ("]:", "]x:"), ("[^", "[x^"), ("[^", "[x^"), ("]x:", "]:")] {
            let range = (source as NSString).range(of: old)
            source = (source as NSString).replacingCharacters(in: range, with: next)
            let edit = ParseEditDescriptor(editedRange: NSRange(location: range.location, length: next.utf16.count),
                                           delta: next.utf16.count - range.length)
            _ = state.tokens(for: source, edit: edit, registry: registry)
            let fresh = DocumentParseState()
            _ = fresh.tokens(for: source, edit: nil, registry: registry)
            #expect(state.currentFootnoteRanges == fresh.currentFootnoteRanges)
            #expect(state.currentReferences == fresh.currentReferences)
        }
        state.invalidate()
        _ = state.tokens(for: "Clean.", edit: nil, registry: registry)
        #expect(state.currentFootnoteRanges.isEmpty)
        #expect(state.currentReferences == .empty)
    }

    @Test func shiftingWordEditsMatchesAFullContextScan() {
        let source = """
        ---
        title: "title"
        ---
        Alpha bravo [^a] and [linked words](file.md) here.
        Some text ![alt [^hidden]](target) and [^b].
        Wörter! Eine Pause: kurz, aber gut.
        Text before a period. Next to a reference [^later].
        [^a]: definition

        <div>
        Literal [^b]
        </div>

        <!-- note
        Plain words [^c]
        -->
        Before <span>text</span> and [^end].
        """
        let registry = ExtensionRegistry(extensions: [Footnote()])
        let original = Array(source.utf16)
        let ranges = FootnoteContext.protectedRanges(in: source as NSString)
        var covered = 0
        for offset in 0..<original.count {
            for replacement in ["", "q", " new word ", ".", ": ", "!", "ä", "字"] {
                let length = replacement.isEmpty ? 1 : 0
                let affected = NSRange(location: offset, length: length)
                let updated = (source as NSString).replacingCharacters(in: affected, with: replacement)
                let diff = BufferDiff(changeStart: offset, changeEndOld: offset + length,
                                      changeEndNew: offset + replacement.utf16.count, delta: replacement.utf16.count - length)
                guard FootnoteContext.canShiftAfterWordEdit(old: original, new: Array(updated.utf16), diff: diff) else { continue }
                covered += 1
                let expected = FootnoteContext.protectedRanges(in: updated as NSString)
                #expect(FootnoteContext.shifted(ranges, diff: diff) == expected)
                let state = DocumentParseState()
                _ = state.tokens(for: source, edit: nil, registry: registry)
                let change = ParseEditDescriptor(editedRange: NSRange(location: offset, length: replacement.utf16.count), delta: diff.delta)
                let actual = state.tokens(for: updated, edit: change, registry: registry)
                #expect(state.currentFootnoteRanges == expected)
                let tokens = MarkdownTokenizer.fullTokens(blocks: BlockParser.computeBlocks(updated, registry: registry),
                                                          ns: updated as NSString, registry: registry)
                #expect(actual.map(\.kind) == tokens.map(\.kind))
                #expect(actual.map(\.range) == tokens.map(\.range))
            }
        }
        #expect(covered > 70)
    }

    @Test func punctuationAndLettersKeepFootnoteAndReferenceContextInProse() {
        let registry = ExtensionRegistry(extensions: [Footnote()], referenceLinks: true)
        let prefix = "A [^n] and [text][url].\n\n[^n]: first\n\n[url]: #target\n\n"
        for (start, end) in [("Nächster Satz", " is here.\n"), ("Résumé", "\n"), ("Üben", "\n"), ("Prüfung", "")] {
            var text = prefix + start + end
            let state = DocumentParseState()
            _ = state.tokens(for: text, edit: nil, registry: registry)
            var cursor = (prefix + start).utf16.count
            for character in ". Was heißt das? Über Äpfel: würzig, süß; voilà! " {
                let insertion = String(character)
                let updated = (text as NSString).replacingCharacters(in: NSRange(location: cursor, length: 0), with: insertion)
                let diff = BufferDiff(changeStart: cursor, changeEndOld: cursor,
                                      changeEndNew: cursor + insertion.utf16.count, delta: insertion.utf16.count)
                let last = state.currentFootnoteRanges.last.map(NSMaxRange) ?? 0
                #expect(FootnoteContext.canShiftAfterWordEdit(old: Array(text.utf16), new: Array(updated.utf16),
                                                             diff: diff, lastProtectedEnd: last))
                let change = ParseEditDescriptor(editedRange: NSRange(location: cursor, length: diff.delta), delta: diff.delta)
                let actual = state.tokens(for: updated, edit: change, registry: registry)
                let fresh = DocumentParseState()
                let expected = fresh.tokens(for: updated, edit: nil, registry: registry)
                #expect(actual.map(\.kind) == expected.map(\.kind))
                #expect(actual.map(\.range) == expected.map(\.range))
                #expect(state.currentFootnoteRanges == fresh.currentFootnoteRanges)
                #expect(state.currentReferences == fresh.currentReferences)
                text = updated
                cursor += insertion.utf16.count
            }
        }
    }

    @Test func editingTheEndOfAnUnclosedProtectedRegionStillRescans() {
        let registry = ExtensionRegistry(extensions: [Footnote()], referenceLinks: true)
        for marker in ["<!--", "<div>", "~~~", "$$", "---", "<!-- [^note]"] {
            let text = marker + "\nHidden [^note]\nProse"
            let updated = text + "."
            let old = Array(text.utf16)
            let ranges = FootnoteContext.protectedRanges(in: text as NSString)
            let diff = BufferDiff(changeStart: old.count, changeEndOld: old.count,
                                  changeEndNew: old.count + 1, delta: 1)
            #expect(!FootnoteContext.canShiftAfterWordEdit(old: old, new: Array(updated.utf16), diff: diff,
                                                          lastProtectedEnd: ranges.last.map(NSMaxRange) ?? 0))
            let state = DocumentParseState()
            _ = state.tokens(for: text, edit: nil, registry: registry)
            _ = state.tokens(for: updated, edit: ParseEditDescriptor(
                editedRange: NSRange(location: old.count, length: 1), delta: 1), registry: registry)
            #expect(state.currentFootnoteRanges == FootnoteContext.protectedRanges(in: updated as NSString))
        }
    }

    @Test func ambiguousEditsNeverShiftFootnoteProtectionBlindly() {
        for (old, new) in [
            ("Text [a] (file)", "Text [a](file)"),
            ("Text [name] url\n", "Text [name]: url\n"),
            ("Text [image](x)\n", "Text ![image](x)\n"),
            ("Text <!x-- end\n", "Text <!-- end\n"),
            ("Text $.$\n", "Text $$\n"),
            ("Text [x^a]", "Text [^a]"),
            ("Text <!-x- comment", "Text <!-- comment"),
            ("Text --x>", "Text -->"),
            ("text", "   text"),
            ("word", "w\nord"),
            ("<di>", "<div>"),
            ("<!-- [^x]\nWord", "<!-- [^x]\nWords"),
            ("A", "[^A]")
        ] {
            let a = Array(old.utf16), b = Array(new.utf16)
            guard let diff = BlockParser.scanDiff(old: a, new: b) else { continue }
            #expect(!FootnoteContext.canShiftAfterWordEdit(old: a, new: b, diff: diff))
        }
    }

    @Test func referencesAndProtectedContexts() {
        let source = """
        ---
        title: "[^yaml]"
        ---

        Prose [^a] and **bold [^b]**, `[^code]`, \\[^escaped].
        [label [^link]](target) ![alt [^image]](image.png)
        Text <span title="[^attribute]">text</span> <!-- [^comment] -->.

        [^a]: Definition [^inside]
            continuation [^continuation]

            [^indented]

        ```
        [^fenced]
        ```

        <div>
        [^html]
        </div>

        - Item [^list]
            - Nested [^nested]
        > Quote [^quote]

        End [^last]. [^bad label] [^] [^unclosed
        """
        let registry = ExtensionRegistry(extensions: [Footnote()])
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: source, registry: registry)
        let labels = tokens.filter { $0.kind == .extensionSpan("test.footnote") }
            .map { (source as NSString).substring(with: $0.contentRange) }
        #expect(labels == ["a", "b", "list", "nested", "quote", "last"])
        let html = MarkdownHTMLRenderer.html(from: source, extensions: [Footnote()])
        for label in ["a", "b", "list", "nested", "quote", "last"] { #expect(html.contains("<sup>\(label)</sup>")) }
        for label in ["yaml", "code", "escaped", "link", "image", "attribute", "comment", "inside", "continuation", "indented", "fenced", "html"] {
            #expect(!html.contains("<sup>\(label)</sup>"))
        }
    }

    @Test func contextChangesInvalidateCachedTokens() {
        let registry = ExtensionRegistry(extensions: [Footnote()])
        for source in ["---\ntitle: [^a]\n---\n", "text\ntitle: [^a]\n---\n", "---\ntitle: [^a]\n---\n"] {
            let tokens = MarkdownTokenizer.parseTokensViaAST(in: source, registry: registry)
            #expect(tokens.contains { $0.kind == .extensionSpan("test.footnote") } == source.hasPrefix("text"))
        }
    }
}

extension FootnoteContextTests {
    @Test func otherProtectedBlocks() {
        let source = """
        [link]: path "[^title]"

        > [^quoted]: Definition [^body]

        > ```
        > [^codeInQuote]
        > ```

        ~~~
        [^tilde]
        ~~~

        $$
        [^math]
        $$

        Text <!-- unfinished [^comment]
        """
        let registry = ExtensionRegistry(extensions: [Footnote()])
        #expect(!MarkdownTokenizer.parseTokensViaAST(in: source, registry: registry).contains {
            $0.kind == .extensionSpan("test.footnote")
        })
        #expect(!MarkdownHTMLRenderer.html(from: source, extensions: [Footnote()]).contains("<sup>"))
    }

    @Test func nestedLinkAndImageLabelsRemainWholeConstructs() {
        for source in ["[a [nested] label](target)", "[a `]` label](target)", #"[a \] label](target)"#, "![a [nested] label](image.png)"] {
            let nodes = InlineParser.parse(source)
            #expect(nodes.count == 1)
            switch nodes.first {
            case .link, .image: break
            default: Issue.record("Label was split: \(source)")
            }
        }
        #expect(MarkdownHTMLRenderer.html(from: "[a [nested] label](target)").contains("href=\"target\""))
        #expect(!MarkdownHTMLRenderer.html(from: "[outer [inner](one)](two)").contains("href=\"two\""))
        let malformed = "[a [nested] label(target)"
        #expect(!InlineParser.parse(malformed).contains { if case .link = $0 { return true }; return false })
    }
}

extension FootnoteContextTests {
    @Test func inlineHTMLAndAutolinksDoNotProtectFollowingProse() {
        let source = "<https://example.com> prose[^n]\n<em>x</em> prose[^m]\n\n$$x$$\n\nProse[^mathAfter]\n"
        let html = MarkdownHTMLRenderer.html(from: source, extensions: [Footnote()])
        #expect(html.contains("<sup>n</sup>"))
        #expect(html.contains("<sup>m</sup>"))
        #expect(html.contains("<sup>mathAfter</sup>"))
    }

    @Test func fenceInfoDoesNotCloseCodeAndLinkedImagesStayLinks() {
        let source = "```\n[^a]\n```not-a-close\n[^b]\n```\n\nProse[^c]\n"
        let tokens = MarkdownTokenizer.parseTokensViaAST(in: source, registry: ExtensionRegistry(extensions: [Footnote()]))
        let references = tokens.filter { $0.kind == .extensionSpan("test.footnote") }
        #expect(references.map { (source as NSString).substring(with: $0.contentRange) } == ["c"])
        let linkedImage = "[![alt](image.png)](target)"
        guard case .link(let range, _, _, _, _) = InlineParser.parse(linkedImage).first else {
            Issue.record("Linked image lost outer link"); return
        }
        #expect(range == NSRange(location: 0, length: linkedImage.utf16.count))
        #expect(MarkdownHTMLRenderer.html(from: linkedImage).contains("href=\"target\""))
    }
}
