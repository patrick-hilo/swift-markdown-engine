//
//  MarkdownHTMLRenderer.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 09.07.26.
//
//  A clean Markdown → HTML fragment renderer. The editor's NSTextStorage holds
//  RAW markdown styled in place (syntax markers merely colored, thematic breaks
//  drawn by a layout fragment, tables as image attachments), so the default copy
//  serializes junk. This walks the semantic `DocumentAST` and emits a clean HTML
//  fragment — a sequence of block elements, no <html>/<body> wrapper — that the
//  copy override wraps and places on the pasteboard.
//

import Foundation

public enum MarkdownHTMLRenderer {

    /// A semantic request from the same parsed nodes used for text output.
    /// Hosts can opt in to pre-rendering figures without injecting raw HTML.
    public enum Figure: Hashable, Sendable {
        case math(String, block: Bool)
        case code(String, String)
    }

    public struct FigureImage: Sendable {
        public let png: Data
        public let width: Int
        public let descent: Int

        public init(png: Data, width: Int, descent: Int = 0) {
            self.png = png
            self.width = width
            self.descent = descent
        }
    }

    /// One dimension is enough for consumers that cannot apply a stylesheet.
    /// The other dimension follows the intrinsic aspect ratio.
    public struct InlineImage: Sendable {
        public enum Size: Sendable { case intrinsic, width(Int), height(Int) }
        public let source: String
        public let size: Size

        public init(source: String, size: Size = .intrinsic) {
            self.source = source
            self.size = size
        }
    }

    /// An export can embed local raster resources or omit a destination.
    /// When a destination is omitted its label still appears as text.
    public struct Destinations {
        let link: (String) -> String?
        let image: (String) -> String?
        let inlineImage: ((String) -> InlineImage?)?
        let figure: ((Figure) -> FigureImage?)?

        /// Optional print marker. The caller supplies a trusted URL for each
        /// visible heading and consumes the resulting link after pagination.
        public var headingMarker: ((_ level: Int, _ title: String) -> String)?

        public init(link: @escaping (String) -> String? = { $0 },
                    image: @escaping (String) -> String? = { $0 },
                    inlineImage: ((String) -> String?)? = nil,
                    figure: ((Figure) -> FigureImage?)? = nil) {
            self.link = link
            self.image = image
            self.inlineImage = inlineImage.map { load in
                { path in load(path).map { InlineImage(source: $0) } }
            }
            self.figure = figure
        }

        public init(link: @escaping (String) -> String? = { $0 },
                    image: @escaping (String) -> String? = { $0 },
                    sizedInlineImage: @escaping (String) -> InlineImage?,
                    figure: ((Figure) -> FigureImage?)? = nil) {
            self.link = link
            self.image = image
            self.inlineImage = sizedInlineImage
            self.figure = figure
        }
    }

    /// Render `markdown` to an HTML fragment (block elements joined by newlines).
    /// `extensions` render their spans (e.g. `<mark>` for highlight); an
    /// unregistered extension's syntax stays literal text. Set `formattedTables`
    /// to render inlines and column alignment instead of plain escaped cells.
    /// Enable alerts to render standard GitHub alert blockquotes with a heading.
    /// Disable inlineStyles to omit styling from renderer-generated elements.
    /// Any custom extensions remain responsible for their own HTML.
    /// Enable groupHeadingAndText to wrap a heading and its first short
    /// paragraph in a container for paginated output.
    public static func html(
        from markdown: String,
        extensions: [any MarkdownExtension] = [],
        directives: [any MarkdownDirective] = [],
        directiveSettings: DirectiveRegistrySettings = .default,
        destinations: Destinations = .init(),
        formattedTables: Bool = false,
        headingNavigation: Bool = false,
        referenceLinks: Bool = false,
        inlineStyles: Bool = true,
        groupHeadingAndText: Bool = false,
        alerts: Bool = false
    ) -> String {
        let ns = markdown as NSString
        var env = Env(registry: ExtensionRegistry(
                          extensions: extensions,
                          directives: DirectiveRegistry(directives: directives, settings: directiveSettings),
                          referenceLinks: referenceLinks
                      ),
                      byID: {
                          var out: [String: any MarkdownExtension] = [:]
                          for ext in extensions { out[ext.id] = ext }
                          return out
                      }(),
                      directivesByID: {
                          var out: [String: any MarkdownDirective] = [:]
                          for directive in directives { out[directive.id] = directive }
                          return out
                      }(), destinations: destinations, formattedTables: formattedTables, inlineStyles: inlineStyles, alerts: alerts)
        let sourceBlocks = BlockParser.parse(markdown, registry: env.registry)
        if referenceLinks { env.references = ReferenceLinks.parse(in: ns, blocks: sourceBlocks) }
        let blocks = DocumentAST.parse(markdown, precomputedBlocks: sourceBlocks, registry: env.registry)
        if headingNavigation { return withNavigation(blocks, ns: ns, env: env, grouping: groupHeadingAndText) }
        return joined(blocks, ns: ns, grouping: groupHeadingAndText) { block(for: $0, ns: ns, env: env) }
    }

    private static func joined(_ blocks: [BlockNode], ns: NSString, grouping: Bool,
                               render: (BlockNode) -> String?) -> String {
        guard grouping else { return blocks.compactMap(render).joined(separator: "\n") }
        var pieces: [String] = []
        var followsHeading = false
        for node in blocks {
            guard let html = render(node) else { continue }
            // WebKit can break after a heading even with break-after:avoid.
            // Keep a short paragraph with it, but let long prose, pictures
            // and the generated contents list flow across page boundaries.
            if followsHeading, case .paragraph(let range, let children) = node,
               range.length <= 1_024, html.hasPrefix("<p>"), !imageOnly(children, in: ns) {
                let heading = pieces.removeLast()
                pieces.append("<div class=\"heading-with-text\">\n\(heading)\n\(html)\n</div>")
            } else {
                pieces.append(html)
            }
            if case .heading = node { followsHeading = true } else { followsHeading = false }
        }
        return pieces.joined(separator: "\n")
    }

    /// Use the same plain heading labels as the editor. Distinct, stable IDs
    /// let ordinary fragment links and the contents marker share destinations.
    private static func withNavigation(_ blocks: [BlockNode], ns: NSString, env: Env, grouping: Bool) -> String {
        var ids: [Int: String] = [:]
        var markers: [Int: String] = [:]
        var identifiers = HeadingIdentifiers()
        var items: [String] = []
        for node in blocks {
            guard case .heading(let level, let range, _, let children) = node else { continue }
            let title = ContentsSnapshot.titleWithoutClosingHashes(ContentsSnapshot.plainText(children, in: ns))
            guard !title.isEmpty else { continue }
            let id = identifiers.insert(title)
            ids[range.location] = id
            if let marker = env.destinations.headingMarker {
                // Out of flow and empty. Do not wrap the title: it may itself contain a link.
                let href = escape(marker(level, title))
                markers[range.location] = "<a href=\"\(href)\" style=\"position:absolute;width:3px;height:3px\"></a>"
            }
            let style = env.inlineStyles ? " style=\"margin-left: \(max(0, level - 1))em\"" : ""
            items.append("<div\(style)><a href=\"#\(id)\">\(escape(title))</a></div>")
        }
        let contents = "<nav aria-label=\"Table of contents\">\n" + items.joined(separator: "\n") + "\n</nav>"
        return joined(blocks, ns: ns, grouping: grouping) { node in
            if case .heading(let level, let range, _, let children) = node, let id = ids[range.location] {
                let tag = min(max(level, 1), 6)
                let mark = markers[range.location] ?? ""
                return "<h\(tag) id=\"\(id)\">\(mark)\(renderInlines(children, ns: ns, env: env))</h\(tag)>"
            }
            if case .paragraph(let range, _) = node, !items.isEmpty,
               ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("[toc]") == .orderedSame {
                return contents
            }
            return block(for: node, ns: ns, env: env)
        }
    }

    /// Extension lookup threaded through the render walk.
    private struct Env {
        let registry: ExtensionRegistry
        let byID: [String: any MarkdownExtension]
        var directivesByID: [String: any MarkdownDirective] = [:]
        var destinations: Destinations = .init()
        var formattedTables = false
        var inlineStyles = true
        var imageParagraph = false
        var alerts = false
        var references = ReferenceLinks.empty
        static let empty = Env(registry: .empty, byID: [:])

        /// The directive behind an AST node id, or nil when the node is an
        /// ordinary extension span.
        func directive(forNodeID nodeID: String) -> (any MarkdownDirective)? {
            DirectiveRegistry.directiveID(forNodeID: nodeID).flatMap { directivesByID[$0] }
        }
    }

    /// Render a directive node: arguments are recovered from the prefix marker,
    /// exactly as the styler does, so HTML and on-screen styling can never
    /// disagree about what was passed.
    private static func directiveHTML(
        _ directive: any MarkdownDirective,
        node: ExtensionInlineNode,
        bodyHTML: String,
        ns: NSString
    ) -> String {
        let prefix = node.markers.first ?? node.range
        let arguments = DirectiveArguments(
            parsing: DirectiveScanner.argumentsRange(inPrefix: prefix, of: ns),
            in: ns,
            schema: directive.syntax.parameters
        )
        return directive.html(arguments: arguments, bodyHTML: bodyHTML)
    }

    // MARK: - Blocks

    private static func block(for node: BlockNode, ns: NSString, env: Env) -> String? {
        switch node {
        case .heading(let level, _, _, let inlines):
            let l = min(max(level, 1), 6)
            return "<h\(l)>\(renderInlines(inlines, ns: ns, env: env))</h\(l)>"

        case .paragraph(let range, let inlines):
            if env.registry.referenceLinks, ReferenceLinks.isDefinitionBlock(ns.substring(with: range)) { return nil }
            var paragraph = env
            if env.destinations.inlineImage != nil {
                paragraph.imageParagraph = imageOnly(inlines, in: ns)
            }
            return "<p>\(renderInlines(inlines, ns: ns, env: paragraph))</p>"

        case .blockquote(let range, _):
            return renderBlockquote(range: range, ns: ns, env: env)

        case .list(_, let items):
            return renderList(items: items, ns: ns, env: env)

        case .frontMatter(let range):
            let content = ns.substring(with: range).trimmingCharacters(in: .newlines)
            return "<pre class=\"frontmatter\">\(escape(content))</pre>"

        case .codeBlock(let range):
            return renderCodeBlock(range: range, ns: ns, env: env)

        case .blockLatex(let range):
            if let provider = env.destinations.figure {
                let raw = ns.substring(with: range) as NSString
                if let content = BlockLevelTokenizer.tokens(for: .blockLatex, in: raw).first?.contentRange {
                    let tex = raw.substring(with: content).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let image = figureHTML(.math(tex, block: true), using: provider, styled: env.inlineStyles) { return image }
                }
            }
            return "<pre>\(escape(ns.substring(with: range).trimmingCharacters(in: .newlines)))</pre>"

        case .table(let range):
            return renderTable(range: range, ns: ns, env: env)

        case .thematicBreak:
            return "<hr>"

        case .blank:
            return nil

        case .ext(let node):
            guard let ext = env.byID[node.extensionID] else {
                return "<p>\(escape(ns.substring(with: node.range).trimmingCharacters(in: .newlines)))</p>"
            }
            // Content lines are separate lines of one block — keep them as
            // <br> breaks so multi-line bodies don't collapse to one line.
            let inner = renderInlines(node.inlines, ns: ns, env: env)
                .trimmingCharacters(in: .newlines)
                .replacingOccurrences(of: "\n", with: "<br>\n")
            return ext.html(childrenHTML: inner)
        }
    }

    /// Blockquote inlines are parsed over the block range *including* the `> `
    /// markers, so strip the markers per line and re-parse the content clean.
    private static func renderBlockquote(range: NSRange, ns: NSString, env: Env) -> String {
        let alert = env.alerts ? MarkdownAlert.header(in: ns, quote: range)?.kind : nil
        let start = alert == nil ? range.location : ns.lineRange(for: NSRange(location: range.location, length: 0)).upperBound
        let raw = ns.substring(with: NSRange(location: start, length: max(0, range.upperBound - start)))
        let stripped = raw
            .components(separatedBy: "\n")
            .map(stripQuoteMarkers)
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        let registry = env.registry.preparingFootnoteContext(in: stripped as NSString)
        let inlines = InlineParser.parse(stripped, registry: registry)
        let body = renderInlines(inlines, ns: stripped as NSString, env: env)
        guard let alert else { return "<blockquote>\(body)</blockquote>" }
        let bar = env.inlineStyles ? " style=\"border-left: 3px solid \(alert.css); padding-left: 1em\"" : ""
        let heading = env.inlineStyles ? " style=\"color: \(alert.css)\"" : ""
        return "<blockquote class=\"markdown-alert markdown-alert-\(alert.rawValue.lowercased())\"\(bar)>"
            + "<p\(heading)><strong>\(alert.title)</strong></p><p>\(body)</p></blockquote>"
    }

    /// Drop leading indent (≤3 spaces/tabs) then one-or-more `>` each with an
    /// optional trailing space, matching the block styler's marker scan.
    static func stripQuoteMarkers(_ line: String) -> String {
        var s = Substring(line)
        var indent = 0
        while let c = s.first, c == " " || c == "\t", indent < 3 { s = s.dropFirst(); indent += 1 }
        while s.first == ">" {
            s = s.dropFirst()
            if s.first == " " || s.first == "\t" { s = s.dropFirst() }
        }
        return String(s)
    }

    /// Emit `<ul>`/`<ol>` groups, switching container when ordered-ness flips
    /// and opening a nested list inside the preceding `<li>` when an item is
    /// indented deeper.
    private static func renderList(items: [ListItem], ns: NSString, env: Env) -> String {
        var index = 0
        // The shallowest item is the outer level: starting at the FIRST item's
        // indent dropped every shallower item after it (a copy opening on a sub-item).
        return renderListLevel(items, &index, indent: items.map(\.indent).min() ?? 0, ns: ns, env: env)
    }

    /// One nesting level, consuming items until one is shallower than `indent`.
    ///
    /// `ListItem.indent` counts raw leading space/tab CHARACTERS, not levels,
    /// so depth is read as a stack (deeper pushes, shallower pops) instead of
    /// divided by a fixed unit — a tab-indented, a 2-space and a 4-space list
    /// then all nest the same way.
    private static func renderListLevel(_ items: [ListItem], _ index: inout Int,
                                        indent: Int, ns: NSString, env: Env) -> String {
        var out: [String] = []
        var currentOrdered: Bool?
        var buffer: [String] = []

        func flush() {
            guard let ordered = currentOrdered, !buffer.isEmpty else { return }
            let tag = ordered ? "ol" : "ul"
            out.append("<\(tag)>\n" + buffer.joined(separator: "\n") + "\n</\(tag)>")
            buffer.removeAll()
        }

        while index < items.count {
            let item = items[index]
            if item.indent < indent { break }
            if item.indent > indent {
                let sub = renderListLevel(items, &index, indent: item.indent, ns: ns, env: env)
                // The sublist belongs INSIDE the item it hangs under, before
                // that item's `</li>`. A deeper item with nothing above it
                // (a document opening on an indented bullet) stands alone.
                if let last = buffer.last, last.hasSuffix("</li>") {
                    buffer[buffer.count - 1] = String(last.dropLast(5)) + "\n" + sub + "\n</li>"
                } else {
                    flush()
                    out.append(sub)
                }
                continue
            }
            if currentOrdered != item.ordered {
                flush()
                currentOrdered = item.ordered
            }
            buffer.append(listItem(item, ns: ns, env: env))
            index += 1
        }
        flush()
        return out.joined(separator: "\n")
    }

    private static func listItem(_ item: ListItem, ns: NSString, env: Env) -> String {
        let content = renderInlines(item.inlines, ns: ns, env: env)
        if item.checkbox != nil {
            // GFM task markup so markdown consumers (Obsidian etc.) restore
            // `- [ ]` on paste. Rich targets get this stripped to a plain
            // bullet by the pasteboard writer (user's call).
            let box = item.checked
                ? "<input type=\"checkbox\" checked disabled> "
                : "<input type=\"checkbox\" disabled> "
            return "<li>\(box)\(content)</li>"
        }
        return "<li>\(content)</li>"
    }

    /// Fenced code: drop the opening ```lang / closing ``` fence lines, escape body.
    private static func renderCodeBlock(range: NSRange, ns: NSString, env: Env) -> String {
        let raw = ns.substring(with: range)
        var lines = raw.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }   // drop trailing-newline artifact

        let language = CodeFence(lines.first ?? "")?.info
        var body = Array(lines.dropFirst())
        if !body.isEmpty { body.removeLast() } // The block parser paired the closing line.

        let source = body.joined(separator: "\n")
        if let language, !language.isEmpty, let provider = env.destinations.figure,
           let image = figureHTML(.code(language, source), using: provider, styled: env.inlineStyles) { return image }
        let escaped = escape(source)
        if let language, !language.isEmpty {
            return "<pre><code class=\"language-\(escape(language))\">\(escaped)</code></pre>"
        }
        return "<pre><code>\(escaped)</code></pre>"
    }

    private static func renderTable(range: NSRange, ns: NSString, env: Env) -> String {
        let raw = ns.substring(with: range)
        guard let parsed = MarkdownStyler.parseTableSource(raw) else {
            return "<pre>\(escape(raw.trimmingCharacters(in: .newlines)))</pre>"
        }
        func cells(_ row: [String], tag: String) -> String {
            row.enumerated().map { index, text in
                guard env.formattedTables else { return "<\(tag)>\(escape(text))</\(tag)>" }
                let content = renderInlines(InlineParser.parse(text, registry: env.registry), ns: text as NSString, env: env)
                let align: String
                switch env.inlineStyles ? parsed.alignments[index] : .left {
                case .left: align = ""
                case .center: align = " style=\"text-align:center\""
                case .right: align = " style=\"text-align:right\""
                }
                return "<\(tag)\(align)>\(content)</\(tag)>"
            }.joined()
        }
        let head = cells(parsed.header, tag: "th")
        let body = parsed.rows.map { "<tr>" + cells($0, tag: "td") + "</tr>" }.joined()
        return "<table><thead><tr>\(head)</tr></thead><tbody>\(body)</tbody></table>"
    }

    // MARK: - Inlines

    /// `linkable` is false inside an explicit link's title text, where wrapping
    /// a URL-shaped run in its own anchor would nest `<a>` inside `<a>`.
    private static func renderInlines(_ nodes: [InlineNode], ns: NSString, env: Env, linkable: Bool = true) -> String {
        var out = ""
        for node in nodes { out += renderInline(node, ns: ns, env: env, linkable: linkable) }
        return out
    }

    private static func renderInline(_ node: InlineNode, ns: NSString, env: Env, linkable: Bool = true) -> String {
        switch node {
        case .text(let r):
            let s = ns.substring(with: r)
            return linkable ? escapeAndAutolink(s, destinations: env.destinations) : escape(s)

        case .code(_, let content):
            return "<code>\(escape(ns.substring(with: content)))</code>"

        case .emphasis(let kind, _, _, let children):
            let inner = renderInlines(children, ns: ns, env: env, linkable: linkable)
            switch kind {
            case .italic:     return "<em>\(inner)</em>"
            case .bold:       return "<strong>\(inner)</strong>"
            case .boldItalic: return "<strong><em>\(inner)</em></strong>"
            }

        case .link(let range, _, let url, let markers, let children):
            let label = renderInlines(children, ns: ns, env: env, linkable: false)
            let raw: String
            if ReferenceLinks.isReference(markers, in: ns) {
                guard let destination = env.references.lookup(url, in: ns) else { return escape(ns.substring(with: range)) }
                raw = destination
            } else {
                raw = ReferenceLinks.inlineDestination(ns.substring(with: url))
            }
            // Only a parsed, angle-wrapped address can include spaces.
            // Never turn a malformed title into part of a URL.
            let address = raw.utf8.contains(32) && (ReferenceLinks.isReference(markers, in: ns) ||
                ReferenceLinks.address(ns.substring(with: url)) != nil)
                ? raw.replacingOccurrences(of: " ", with: "%20") : raw
            guard let href = env.destinations.link(address) else { return label }
            return "<a href=\"\(escape(href))\">\(label)</a>"

        case .image(_, let alt, let url, _):
            let address = ReferenceLinks.inlineDestination(ns.substring(with: url))
            return imageHTML(raw: address, alt: ns.substring(with: alt), env: env)

        case .wikiLink(_, let name, _, _):
            return escape(ns.substring(with: name))

        case .imageEmbed(_, let target, _):
            let raw = ns.substring(with: target)
            return imageHTML(raw: raw, alt: raw, env: env)

        case .ext(let node):
            // A self-contained directive has no body; a container's body is
            // its content range.
            if let directive = env.directive(forNodeID: node.extensionID) {
                let inner = node.markers.isEmpty
                    ? ""
                    : (node.children.isEmpty
                        ? escape(ns.substring(with: node.contentRange))
                        : renderInlines(node.children, ns: ns, env: env))
                return directiveHTML(directive, node: node, bodyHTML: inner, ns: ns)
            }
            guard let ext = env.byID[node.extensionID] else {
                return escape(ns.substring(with: node.range))   // unknown id → literal
            }
            let inner = node.children.isEmpty
                ? escape(ns.substring(with: node.contentRange))
                : renderInlines(node.children, ns: ns, env: env, linkable: linkable)
            return ext.html(childrenHTML: inner)

        case .inlineLatex(let range, let content, _):
            if let provider = env.destinations.figure,
               let image = figureHTML(.math(ns.substring(with: content), block: false), using: provider, styled: env.inlineStyles) {
                return image
            }
            return escape(ns.substring(with: range))

        case .escape(_, let character, _):
            return escape(ns.substring(with: character))
        }
    }

    private static func figureHTML(_ figure: Figure, using provider: (Figure) -> FigureImage?, styled: Bool) -> String? {
        guard let image = provider(figure),
              image.png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
              (1...8192).contains(image.width), (0...4096).contains(image.descent) else { return nil }
        let kind: String
        let alt: String
        let style: String
        switch figure {
        case .math(let tex, let block):
            kind = block ? "math-block" : "math-inline"
            alt = tex
            style = block || !styled ? "" : " style=\"vertical-align: -\(image.descent)px\""
        case .code(let language, _):
            kind = "code-figure"
            alt = language
            style = ""
        }
        let url = "data:image/png;base64," + image.png.base64EncodedString()
        return "<img class=\"\(kind)\" width=\"\(image.width)\"\(style) alt=\"\(escape(alt))\" src=\"\(url)\">"
    }

    private static func imageOnly(_ nodes: [InlineNode], in text: NSString) -> Bool {
        var found = false
        for node in nodes {
            if case .text(let range) = node {
                guard text.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return false }
                continue
            }
            guard !found else { return false }
            switch node {
            case .image, .imageEmbed: found = true
            case .link(_, _, _, _, let label) where imageOnly(label, in: text): found = true
            default: return false
            }
        }
        return found
    }

    private static func imageHTML(raw: String, alt: String, env: Env) -> String {
        let small = env.imageParagraph ? nil : env.destinations.inlineImage
        let image: InlineImage?
        if let small { image = small(raw) }
        else { image = env.destinations.image(raw).map { InlineImage(source: $0) } }
        guard let image else { return escape(alt.isEmpty ? "[Image]" : alt) }
        var attributes = small == nil ? "" : " class=\"inline-image\""
        switch image.size {
        case .width(let w) where w > 0: attributes += " width=\"\(w)\""
        case .height(let h) where h > 0: attributes += " height=\"\(h)\""
        default: break
        }
        return "<img\(attributes) src=\"\(escape(image.source))\" alt=\"\(escape(alt))\">"
    }

    // MARK: - Autolinking

    // Built once: rebuilding the detector per render is the styler's documented
    // 43ms trap (ENG-8g1b).
    private static let autoLinkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Escape a text run, wrapping bare URLs/emails in anchors. The editor's
    /// styler linkifies these via the same system detector, but rich-paste
    /// consumers (Mail, Outlook) take the pasteboard's HTML/RTF flavor verbatim
    /// and never run their own link detection on it — without a real `<a>` a
    /// URL that is clickable in the editor pastes as dead text. Code spans
    /// never reach this path (they are their own inline node), matching the
    /// styler's in-code exclusion.
    private static func escapeAndAutolink(_ s: String, destinations: Destinations) -> String {
        guard let detector = autoLinkDetector else { return escape(s) }
        let ns = s as NSString
        let matches = detector.matches(in: s, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return escape(s) }

        var out = ""
        var cursor = 0
        for match in matches {
            guard let url = match.url, let href = destinations.link(url.absoluteString) else { continue }
            out += escape(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            out += "<a href=\"\(escape(href))\">\(escape(ns.substring(with: match.range)))</a>"
            cursor = NSMaxRange(match.range)
        }
        out += escape(ns.substring(from: cursor))
        return out
    }

    // MARK: - Escaping

    static func escape(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            default: out.append(ch)
            }
        }
        return out
    }
}
