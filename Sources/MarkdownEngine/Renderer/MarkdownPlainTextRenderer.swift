import Foundation

/// A readable text selection with no rich representations. The selection alone
/// is parsed. No URLs are resolved and no embedded resources are opened.
public enum MarkdownPlainTextRenderer {
    public static func text(
        from markdown: String,
        extensions: [any MarkdownExtension] = [],
        referenceLinks: Bool = false
    ) -> String {
        let ns = markdown as NSString
        let registry = ExtensionRegistry(extensions: extensions, referenceLinks: referenceLinks)
        let blocks = DocumentAST.parse(markdown, registry: registry)
        var output = ""
        for block in blocks {
            let raw = ns.substring(with: block.range)
            let end = raw.last.flatMap { $0.isNewline ? String($0) : nil } ?? ""
            switch block {
            case .heading(_, _, _, let nodes):
                output += ContentsSnapshot.titleWithoutClosingHashes(ContentsSnapshot.plainText(nodes, in: ns)) + end
            case .paragraph(_, let nodes):
                if !referenceLinks || !ReferenceLinks.isDefinitionBlock(raw) {
                    output += ContentsSnapshot.plainText(nodes, in: ns)
                }
            case .blockquote:
                let withoutMarkers = raw.components(separatedBy: "\n")
                    .map(MarkdownHTMLRenderer.stripQuoteMarkers).joined(separator: "\n")
                output += inline(withoutMarkers, registry)
            case .list(_, let items):
                for item in items {
                    let prefix = ns.substring(with: NSRange(location: item.range.location, length: item.indent))
                    let mark = item.checkbox != nil ? (item.checked ? "☑" : "☐")
                        : (item.ordered ? ns.substring(with: item.marker) : "•")
                    output += prefix + mark + " " + ContentsSnapshot.plainText(item.inlines, in: ns)
                    let suffix = NSMaxRange(item.contentRange)
                    output += ns.substring(with: NSRange(location: suffix, length: NSMaxRange(item.range) - suffix))
                }
            case .table:
                if let table = MarkdownStyler.parseTableSource(raw) {
                    let rows = [table.header] + table.rows
                    let separator = end.isEmpty ? "\n" : end
                    output += rows.map { row in
                        row.map { inline($0, registry) }.joined(separator: "\t")
                    }.joined(separator: separator) + end
                } else {
                    output += raw
                }
            case .codeBlock:
                // Keep literal code, including blank lines and the final terminator.
                let code = raw as NSString
                let first = NSMaxRange(code.lineRange(for: NSRange(location: 0, length: 0)))
                let last = code.lineRange(for: NSRange(location: code.length - 1, length: 0)).location
                guard last >= first else { output += raw; continue }
                var body = code.substring(with: NSRange(location: first, length: last - first))
                if body.last?.isNewline == true { body.removeLast() }
                output += body + end
            case .thematicBreak:
                output += "───" + end
            case .ext(let block):
                output += ContentsSnapshot.plainText(block.inlines, in: ns)
            case .frontMatter, .blockLatex, .blank:
                output += raw
            }
        }
        return output
    }

    private static func inline(_ content: String, _ registry: ExtensionRegistry) -> String {
        ContentsSnapshot.plainText(InlineParser.parse(content, registry: registry), in: content as NSString)
    }
}
