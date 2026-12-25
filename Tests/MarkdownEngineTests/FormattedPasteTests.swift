import AppKit
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Paste formatted prose")
struct FormattedPasteTests {
    private let html = "<p><strong>Fett</strong> und <em>fein</em></p>"
    private let rtf = #"{\rtf1\ansi \b Fett\b0  und \i fein\i0}"#

    private func pasted(_ plain: String = "Fett und fein", html: String? = nil, rtf: String? = nil,
                        raw: String? = nil, source: String = "", at: Int = 0,
                        enabled: Bool = true, sourceMode: Bool = false) -> String {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString(plain, forType: .string)
        if let html { board.setString(html, forType: .html) }
        if let rtf { board.setData(Data(rtf.utf8), forType: .rtf) }
        if let raw { board.setString(raw, forType: MarkdownPasteboardWriter.markdownType) }
        let view = NativeTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        view.isEditable = true
        view.configuration.pastesFormattedProse = enabled
        view.configuration.rawSourceMode = sourceMode
        view.string = source
        view.setSelectedRange(NSRange(location: at, length: 0))
        #expect(view.pasteContent(from: board))
        return view.string
    }

    @Test func singleParagraphPreservesBoldAndItalicInBothFlavors() {
        #expect(pasted(html: html) == "**Fett** und *fein*")
        #expect(pasted(rtf: rtf) == "**Fett** und *fein*")
        #expect(pasted(html: html, rtf: rtf) == "**Fett** und *fein*")
        #expect(pasted("  Fett und fein\n", html: html) == "  **Fett** und *fein*\n")
        #expect(pasted("🔍 Suche", html: "<p>🔍 <b>Suche</b></p>") == "🔍 **Suche**")
    }

    @Test func prefersExactEditorSourceAndProtectsCode() {
        #expect(pasted(html: html, rtf: rtf, raw: "[[Text|id]]") == "[[Text|id]]")
        #expect(pasted(html: html, sourceMode: true) == "Fett und fein")
        #expect(pasted(html: html, source: "~~~swift\n\n~~~", at: 9) == "~~~swift\nFett und fein\n~~~")
        #expect(pasted(html: html, source: "```swift\n\n```", at: 9) == "```swift\nFett und fein\n```")
        #expect(pasted(rtf: rtf, source: "Test `x`", at: 6) == "Test `Fett und feinx`")
        #expect(pasted("    print()", html: "<div><b>print</b>()</div>") == "    print()")
    }

    @Test func ambiguousOrUnformattedTextFallsBackLosslessly() {
        #expect(pasted(html: html, enabled: false) == "Fett und fein")
        #expect(pasted(rtf: rtf, enabled: false) == "Fett und fein")
        #expect(pasted("abc", rtf: rtf) == "abc")
        #expect(pasted("a  b", html: "<p><b>a</b> b</p>") == "a  b")
        #expect(pasted("  hello", rtf: #"{\rtf1\ansi   hello}"#) == "  hello")
        #expect(pasted("  **x**\n") == "  **x**\n")
    }
}
