import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Relative Markdown destinations")
struct MarkdownDocumentLinkTests {
    @Test func decodeOnceAndKeepTheHeadingSeparate() throws {
        let link = try #require(MarkdownDocumentLink("./Dokumente/Fr%C3%BCh%20%231.md#%C3%BCbersicht-1"))
        #expect(link.components == ["Dokumente", "Früh #1.md"])
        #expect(link.fragment == "%C3%BCbersicht-1")
        #expect(MarkdownDocumentLink("100%2520%25.MARKDOWN")?.components == ["100%20%.MARKDOWN"])
        #expect(MarkdownDocumentLink("Datei %3F.md#")?.components == ["Datei ?.md"])
        #expect(MarkdownDocumentLink("📄/👩🏽‍💻.md")?.components == ["📄","👩🏽‍💻.md"])
        #expect(MarkdownDocumentLink("../eins.md")?.components == ["..", "eins.md"])
        #expect(ReferenceLinks.openableURL("../eins.md") == nil)
        #expect(MarkdownDocumentLink("Hilfe/A%2emD")?.components == ["Hilfe", "A.mD"])
        #expect(MarkdownDocumentLink("Hilfe/\u{0301}A.md#\u{0301}Ü")?.components == ["Hilfe", "\u{0301}A.md"])
        #expect(MarkdownDocumentLink("Hilfe/\u{0301}A.md#\u{0301}Ü")?.fragment == "\u{0301}Ü")
        #expect(MarkdownDocumentLink("Ü.md#Text:Absatz")?.fragment == "Text:Absatz")
    }

    @Test(arguments: [
        "", "#abc", "/root.md", "//share/doc.md", "folder//test.md", "~name/a.md", "file:///tmp/x.md",
        "file%3Apath.md", "mailto:a.md", "smb://test/x.md", "https://example.org/a.md",
        "bad%.md", "a%00.md", "a%7F.md", "a%0Ab.md", "%5cwindows.md", "a\\b.md",
        "folder%2Fout.md", "%2Ftmp%2Fout.md", "a.md?query=x.md", "a.txt", "a.md.zip",
        ".md", "..md", "a.md/.", "a.md/%2e", "x%85.md", "X\u{2028}.md", "bad%3Apath.md",
        "a.md?\u{0301}next.md", "a.md#%C2%85", "a.md#%E2%80%A9", "a%5c.md", "a.md/#part",
        "a.command", "README.md/", "a.md#%0a", "a.md#bad%", "x%FF.md"
    ])
    func malformedOrUnrelatedTargetsCannotBecomeDocumentLinks(_ address: String) {
        #expect(MarkdownDocumentLink(address) == nil)
    }

    @Test func externalSchemesDoNotGainALocalFallback() throws {
        for address in ["https://example.invalid/page.md", "mailto:report.md", "#section.md"] {
            guard case .standard(let value) = EditorLinkDestination(address) else {
                Issue.record("Expected an ordinary URL for \(address)")
                continue
            }
            #expect(value.absoluteString == address)
        }
        guard case .document(let address) = EditorLinkDestination("folder/file.md") else {
            Issue.record("Document paths must stay with the host")
            return
        }
        #expect(address == "folder/file.md")
    }
}
