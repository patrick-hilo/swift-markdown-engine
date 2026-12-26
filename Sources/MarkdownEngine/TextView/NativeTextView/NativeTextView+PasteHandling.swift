//
//  NativeTextView+PasteHandling.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 16.03.26.
//
//

import AppKit

/// Hosts that need to save a document or encode an image asynchronously
/// can accept a bitmap-only paste from the document's own text view.
@MainActor public protocol MarkdownImagePasting: AnyObject {
    /// Return true if the host took responsibility for this paste, including cancellation.
    func pasteMarkdownImage(_ data: Data, in view: NSTextView) -> Bool
}

extension NativeTextView {
    private static let pastableTextExtensions: Set<String> = [
        "md", "markdown", "mdown", "mkd", "txt", "text"
    ]

    override func pasteAsPlainText(_ sender: Any?) {
        if beginTableCellEditingForSelection(), let field = tableCellEditor { field.pasteAsPlainText(sender); return }
        super.pasteAsPlainText(sender)
    }

    override func paste(_ sender: Any?) {
        if beginTableCellEditingForSelection(), let field = tableCellEditor { field.paste(sender); return }
        guard isEditable else {
            super.paste(sender)
            return
        }

        if !pasteContent(from: .general) { pasteAsPlainText(sender) }
    }

    func pasteContent(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable else { return false }
        if let imageEmbed = onPasteImage?(pasteboard), !imageEmbed.isEmpty {
            insertBlockEmbed(imageEmbed)
            return true
        }

        if let host = window?.windowController as? any MarkdownImagePasting,
           let type = Self.bitmapType(in: pasteboard), isEditable, !hasMarkedText(),
           !selectionTouchesCode, let data = pasteboard.data(forType: type),
           host.pasteMarkdownImage(data, in: self) { return true }

        // Our own copy: prefer the private raw-markdown flavor so an in-app
        // copy→paste round-trips byte-exact. The derived HTML flavor is lossy
        // (e.g. the HTML renderer drops the `|UUID` of a wiki link), so this
        // must win over the HTML branch below.
        if let ownMarkdown = pasteboard.string(forType: MarkdownPasteboardWriter.markdownType), !ownMarkdown.isEmpty {
            insertPreservingBlockquote(ownMarkdown)
            return true
        }

        let plain = pasteboard.string(forType: .string)
        let rich = pasteboard.availableType(from: [.html, .rtf]) != nil
        if rich, configuration.pastesFormattedProse, configuration.rawSourceMode || selectionTouchesCode {
            if let plain, !plain.isEmpty {
                insertPasted(plain, replacementRange: selectedRange())
                return true
            }
            return false
        }

        let html = pasteboard.string(forType: .html)
        if let html, Self.htmlHasBlockStructure(html), let markdown = HTMLToMarkdownConverter.markdown(fromHTML: html) {
            insertPreservingBlockquote(markdown)
            return true
        }

        if configuration.pastesFormattedProse, rich,
           let markdown = Self.formattedProse(from: pasteboard, html: html, plain: plain) {
            insertPreservingBlockquote(markdown)
            return true
        }

        if let pasted = plain, !pasted.isEmpty {
            insertPreservingBlockquote(normalizingPlainTextBullets(pasted))
            return true
        }

        if let fileText = textFromPastedFileURL(pasteboard: pasteboard), !fileText.isEmpty {
            insertPreservingBlockquote(fileText)
            return true
        }

        return false
    }

    /// Insert pasted content as its own coalescing-fenced undo step: the paste
    /// enters via `insertText` (the typing path), so without fences before and
    /// after, the next edit coalesces into it and one Cmd+Z reverts both.
    private func insertPasted(_ text: String, replacementRange: NSRange) {
        breakUndoCoalescing()
        insertText(text, replacementRange: replacementRange)
        undoManager?.setActionName("Paste")
        breakUndoCoalescing()
    }

    /// Insert pasted text, extending the `>` prefix to every line when the
    /// caret sits on a blockquote line — so a multi-line paste stays quoted
    /// instead of only its first line landing after the existing marker.
    private func insertPreservingBlockquote(_ text: String) {
        let sel = selectedRange()
        var prepared = MarkdownLists.blockquoteContinuedPaste(text, at: sel.location, in: string)
        // A paste ENDING in a table row would park the caret inside the table,
        // keeping its raw pipe source on screen. Add a line break so the caret
        // lands on a fresh line below and the table renders immediately.
        if endsInTableRow(prepared) { prepared += "\n" }
        insertPasted(prepared, replacementRange: sel)
    }

    /// Last line looks like a `|…|` table row and no newline follows it yet.
    private func endsInTableRow(_ text: String) -> Bool {
        guard !text.hasSuffix("\n"),
              let lastLine = text.split(separator: "\n", omittingEmptySubsequences: false).last
        else { return false }
        let t = lastLine.trimmingCharacters(in: .whitespaces)
        return t.count >= 3 && t.hasPrefix("|") && t.hasSuffix("|")
    }

    private func insertBlockEmbed(_ embed: String) {
        let sel = selectedRange()
        let nsText = string as NSString
        var prefix = ""
        var suffix = ""
        if sel.location > 0, nsText.character(at: sel.location - 1) != 0x0A {
            prefix = "\n"
        }
        let afterLocation = sel.location + sel.length
        if afterLocation < nsText.length, nsText.character(at: afterLocation) != 0x0A {
            suffix = "\n"
        }
        insertPasted(prefix + embed + suffix, replacementRange: sel)
    }

    /// Reads the textual content of a pasted markdown/text file URL — the
    /// fallback that makes iOS Universal Clipboard pastes useful.
    private func textFromPastedFileURL(pasteboard: NSPasteboard) -> String? {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL] ?? []
        for url in urls where url.isFileURL {
            guard Self.pastableTextExtensions.contains(url.pathExtension.lowercased()) else { continue }
            if let s = try? String(contentsOf: url, encoding: .utf8) { return s }
            if let s = try? String(contentsOf: url) { return s }
        }
        return nil
    }

    private func normalizingPlainTextBullets(_ text: String) -> String {
        let pattern = #"^([ \t]*)[•‣◦·][ \t]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines) else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        let code = MarkdownTokenizer.parseTokensViaAST(in: text, registry: configuration.extensionRegistry)
            .filter { $0.kind == .codeBlock || $0.kind == .inlineCode }
        let result = NSMutableString(string: text)
        for match in matches.reversed() where !MarkdownDetection.isInsideCodeBlock(range: match.range, codeTokens: code) {
            let marker = NSMaxRange(match.range(at: 1))
            result.replaceCharacters(in: NSRange(location: marker, length: NSMaxRange(match.range) - marker), with: "- ")
        }
        return result as String
    }

    /// A rich selection, file or private Markdown can advertise an image
    /// as a preview. Leave that transfer with its original handler.
    static func bitmapType(in board: NSPasteboard) -> NSPasteboard.PasteboardType? {
        guard let image = board.availableType(from: [.png, .tiff]),
              board.availableType(from: [.string, .html, .rtf, .rtfd, .pdf, .fileURL, .URL,
                                         MarkdownPasteboardWriter.markdownType]) == nil else { return nil }
        return image
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(paste(_:)) {
            let pasteboard = NSPasteboard.general
            // Checking the Edit menu must not load a multi-megabyte TIFF.
            if window?.windowController is any MarkdownImagePasting, onPasteImage == nil {
                if Self.bitmapType(in: pasteboard) != nil { return isEditable }
            } else if PasteboardImageReader.canPasteImage(from: pasteboard) { return true }
            if textFromPastedFileURL(pasteboard: pasteboard) != nil { return true }
        }
        return super.validateUserInterfaceItem(item)
    }

    private var selectionTouchesCode: Bool {
        let selection = selectedRange()
        if let coordinator = delegate as? NativeTextViewCoordinator {
            return coordinator.isInsideCode(range: selection, in: string)
        }
        return MarkdownDetection.isInsideCodeBlock(range: selection, in: string, registry: configuration.extensionRegistry)
    }

    /// Keep a single rich paragraph only if its visible text agrees with
    /// the plain flavor. Preserve boundary whitespace from the clipboard.
    private static func formattedProse(from board: NSPasteboard, html: String?, plain: String?) -> String? {
        let candidate: String?
        if let html {
            guard html.utf8.count <= 512 * 1024, openingTagCount(html, "p", stopAfter: 2) == 1,
                  ["strong", "em", "b", "i", "s", "del", "a", "code"].contains(where: {
                      openingTagCount(html, $0, stopAfter: 1) > 0
                  }) else { return nil }
            candidate = HTMLToMarkdownConverter.markdown(fromHTML: html)
        } else {
            candidate = board.data(forType: .rtf).flatMap(RTFToMarkdownConverter.markdown)
        }
        guard let candidate, candidate.utf8.count <= 128 * 1024 else { return nil }
        guard let plain else { return candidate }
        let visible = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !visible.isEmpty, let body = plain.range(of: visible),
              let parsed = try? AttributedString(markdown: candidate, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)),
              String(parsed.characters) == visible else { return nil }
        return plain[..<body.lowerBound] + candidate + plain[body.upperBound...]
    }

    // MARK: - HTML structure guard

    /// True when `html` carries block-level structure worth converting to
    /// Markdown — a list, heading, table, blockquote, preformatted block, or
    /// horizontal rule. Inline-only markup (<div>/<span>/<b>/<i>/<a>/<p>) is not
    /// enough: converting it would mangle VS Code's per-line <div> code or turn
    /// a casually copied bold word / link into stray markdown, so those pastes
    /// should fall through to the clean plain-text flavor instead.
    static func htmlHasBlockStructure(_ html: String) -> Bool {
        // "li" included bare: Chromium serializes a within-list selection as
        // naked <li> elements without the ul/ol wrapper (Claude/ChatGPT copies).
        let blockTags = ["ul", "ol", "li", "h1", "h2", "h3", "h4", "h5", "h6",
                         "table", "blockquote", "pre", "hr"]
        for tag in blockTags where openingTagCount(html, tag, stopAfter: 1) > 0 {
            return true
        }
        // Formatted prose (chatbot / web / Word copy): several real paragraphs
        // plus inline formatting. A lone styled word/sentence (≤1 <p>) and
        // VS Code's div/span code (no <p> at all) stay on the plain-text path.
        let inlineTags = ["strong", "em", "b", "i", "code", "mark", "del", "s", "a", "u"]
        if openingTagCount(html, "p", stopAfter: 2) >= 2,
           inlineTags.contains(where: { openingTagCount(html, $0, stopAfter: 1) > 0 }) {
            return true
        }
        return false
    }

    /// Occurrences of an opening `<tag>` / `<tag …>` / `<tag/>` in `html`,
    /// case-insensitive. The boundary check keeps prefixes from matching
    /// (`<p` vs `<pre`, `<b` vs `<br>`, `<s` vs `<span`). Stops counting at
    /// `stopAfter` so callers pay only for the answer they need.
    private static func openingTagCount(_ html: String, _ tag: String, stopAfter: Int) -> Int {
        let needle = "<" + tag
        var count = 0
        var searchRange = html.startIndex..<html.endIndex
        while let r = html.range(of: needle, options: .caseInsensitive, range: searchRange) {
            if r.upperBound < html.endIndex {
                let c = html[r.upperBound]
                if c == ">" || c == "/" || c == " " || c == "\t" || c == "\n" || c == "\r" {
                    count += 1
                    if count >= stopAfter { return count }
                }
            }
            searchRange = r.upperBound..<html.endIndex
        }
        return count
    }
}
