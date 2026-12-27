import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Live contents markers", .serialized)
@MainActor
struct ContentsTests {
    typealias Harness = TableCellEditorTests.Harness
    let sample = "[TOC]\n\n# Eins\n## Zwei\n### Drei\n# Vier\n"

    private func enable(_ h: Harness) throws {
        h.view.configuration.rendersTableOfContents = true
        h.coordinator.configuration = h.view.configuration
        h.coordinator.cachedParsedDocument = nil
        let full = NSRange(location: 0, length: (h.view.string as NSString).length)
        h.coordinator.restyleParagraphs([full], in: h.view)
        let manager = try #require(h.view.textLayoutManager)
        manager.ensureLayout(for: manager.documentRange)
    }

    private func layout(_ h: Harness) -> ContentsLayout? {
        h.view.textStorage?.attribute(.contentsLayout, at: 0, effectiveRange: nil) as? ContentsLayout
    }

    @Test func oneClickableRowPerHeadingAndMarkerIsEditableWithoutChangingSource() throws {
        let h = try Harness(sample)
        defer { h.close() }
        #expect(layout(h) == nil)
        try enable(h)
        let toc = try #require(layout(h))
        #expect(toc.labels.map(\.title) == ["Eins", "Zwei", "Drei", "Vier"])
        #expect(toc.labels.map(\.level) == [1, 2, 3, 1])
        let x = h.view.textContainerOrigin.x + 5
        let first = try #require((0..<120).first { y in
            h.view.contentsItem(at: CGPoint(x: x, y: CGFloat(y)))?.index == 0
        })
        let point = CGPoint(x: x, y: CGFloat(first) + 3.5 * toc.rowHeight)
        #expect(h.view.contentsItem(at: point)?.index == 3)
        let event = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: h.view.convert(point, to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: h.window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        #expect(h.view.followContentsItem(event))
        #expect(h.view.selectedRange().location == (sample as NSString).range(of: "# Vier").location)
        h.view.setSelectedRange(NSRange(location: 2, length: 0))
        #expect(layout(h) == nil)
        h.view.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(layout(h)?.labels.count == 4)
        #expect(h.view.string == sample)
    }

    @Test func sourceUpdateKeepsDestinationsFreshAndRebuildsTitles() async throws {
        let h = try Harness(sample)
        defer { h.close() }
        try enable(h)
        let range = (sample as NSString).range(of: "Zwei")
        h.view.insertText("Ein anderer Titel", replacementRange: range)
        for _ in 0..<4 { await Task.yield() }
        #expect(layout(h)?.labels.map(\.title) == ["Eins", "Ein anderer Titel", "Drei", "Vier"])
        let expected = (h.view.string as NSString).range(of: "# Vier").location
        #expect(h.coordinator.cachedParsedDocument?.classified.contents?.destinations.last == expected)
    }

    @Test func adoptingAnIsolatedHeadingUpdatesLocalAndDistantContents() async throws {
        let doc = "[TOC]\n\n# First\n\n## Second\n\n# Last\n"
        let h = try Harness(doc)
        defer { h.close() }
        try enable(h)
        let at = (doc as NSString).range(of: "## Second").location
        for line in ["2026## Second", "## Second", "## 2026 Second", "## Second"] {
            let before = (h.view.string as NSString).paragraphRange(for: NSRange(location: at, length: 0))
            h.view.textStorage?.replaceCharacters(in: before, with: line + "\n")
            h.view.setSelectedRange(NSRange(location: at + 3, length: 0))
            let restored = doc.replacingOccurrences(of: "## Second", with: line)
            try #require(h.coordinator.adoptRestoredParagraph(restored, in: h.view))
            await withCheckedContinuation { wait in DispatchQueue.main.async { wait.resume() } }
            let headings = line.hasPrefix("#") ? ["First", String(line.dropFirst(3)), "Last"] : ["First", "Last"]
            #expect(layout(h)?.labels.map(\.title) == headings)
            #expect(h.coordinator.cachedParsedDocument?.classified.contents?.destinations.last ==
                    (restored as NSString).range(of: "# Last").location)
            #expect(h.view.string == restored)
        }
    }

    @Test func exportUsesUniqueTargetsAndNoNestedAnchors() {
        let doc = "[toc]\n\n## **One** [link](https://example.org)\n\n## One link\n\n# <raw> & **Two**\n\n```\n[TOC]\n```"
        let html = MarkdownHTMLRenderer.html(from: doc, headingNavigation: true)
        #expect(html.contains("<a href=\"#one-link\">One link</a>"))
        #expect(html.contains("<a href=\"#one-link-1\">One link</a>"))
        #expect(html.contains("<h2 id=\"one-link-1\">One link</h2>"))
        #expect(html.contains("&lt;raw&gt; &amp; Two</a>"))
        #expect(html.contains("[TOC]"))
        #expect(!MarkdownHTMLRenderer.html(from: doc).contains("<nav"))
    }

    @Test func printMarkersFollowContentsLabelsAndEscapeTheirURLs() {
        var labels = [String]()
        var destinations = MarkdownHTMLRenderer.Destinations()
        destinations.headingMarker = { level, title in
            labels.append("\(level) \(title)")
            return "print://entry/\(labels.count)?a=\"&b=2"
        }
        let doc = "## [**Erste**](https://example.org) ##\n\n[TOC]\n\n```markdown\n# Beispiel\n```\n\n# Erste"
        let html = MarkdownHTMLRenderer.html(from: doc, destinations: destinations, headingNavigation: true)
        #expect(labels == ["2 Erste", "1 Erste"])
        #expect(html.components(separatedBy: "print://entry/").count == 3)
        #expect(html.contains(#"href="print://entry/1?a=&quot;&amp;b=2""#))
        #expect(html.contains(#"></a><a href="https://example.org">"#))
        #expect(html.contains(##"<a href="#erste-1">Erste</a>"##))
        #expect(!MarkdownHTMLRenderer.html(from: doc, headingNavigation: true).contains("position:absolute"))
        _ = MarkdownHTMLRenderer.html(from: doc, destinations: destinations)
        #expect(labels.count == 2)
    }

    @Test func layoutDrawsOnlyRowsInTheDirtyRect() {
        let labels = Array(repeating: ContentsSnapshot.Label(title: "**Heading**", level: 1), count: 1000)
        let layout = ContentsLayout(labels: labels, font: NSFont.systemFont(ofSize: 15), width: 400, color: .labelColor)
        let origin = CGPoint(x: 12, y: 80)
        let line = layout.rowHeight
        let clip = CGRect(x: 12, y: 80 + line * 740.5, width: 390, height: line * 2)
        #expect(layout.visibleRows(in: clip, origin: origin) == 740..<743)
        #expect(layout.visibleRows(in: CGRect(x: 20, y: 0, width: 100, height: 75), origin: origin).isEmpty)
        #expect(layout.item(at: CGPoint(x: 10, y: line * 741.5)) == 741)
    }

    @Test func ignoresFencesMetadataAndInlineText() throws {
        let source = "---\ntitle: T\n[toc]\n---\n\nText [toc].\n\n```\n[TOC]\n# Code\n```\n\n# Real\n"
        let h = try Harness(source)
        defer { h.close() }
        try enable(h)
        #expect(h.coordinator.cachedParsedDocument?.classified.contents == nil)
    }
}
