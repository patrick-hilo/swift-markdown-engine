import Foundation

/// Definitions are data, never inlined into the editor source. Link nodes
/// retain local UTF-16 ranges, even when their definition is in another block.
struct ReferenceLinks: Equatable {
    private struct Definition: Equatable {
        let address: String
        let lineIndex: Int
    }
    private var values: [String: Definition] = [:]
    private(set) var lines: [NSRange] = []
    static let empty = ReferenceLinks()

    static func parse(in text: NSString, blocks: [Block]) -> ReferenceLinks {
        var result = ReferenceLinks()
        // Gate the expensive part. The ordinary document, even with many
        // inline links and no definitions, needs no substring allocations.
        guard text.range(of: "]:", options: .literal).location != NSNotFound else { return result }
        for block in blocks where block.kind == .paragraph {
            let range = block.range
            guard range.length >= 5, NSMaxRange(range) <= text.length else { continue }
            var i = range.location
            while i < range.location + 3 && text.character(at: i) == 32 { i += 1 }
            guard text.character(at: i) == 91, text.character(at: i + 1) != 94 else { continue }
            let content = text.substring(with: range)
            var cursor = content.startIndex
            var offset = range.location
            for line in content.split(whereSeparator: \.isNewline) {
                guard let (key, target) = definition(line) else { break }
                offset += content[cursor..<line.startIndex].utf16.count
                let extent = NSRange(location: offset, length: line.utf16.count)
                // Retain every definition for styling. Only the first one
                // supplies a destination, including when labels differ in case.
                if result.values[key] == nil {
                    result.values[key] = Definition(address: target, lineIndex: result.lines.count)
                }
                result.lines.append(extent)
                cursor = line.endIndex
                offset += extent.length
            }
        }
        return result
    }

    /// The caller has proved that the edit cannot touch a definition.
    /// Both the caret and the cached lines use UTF-16 offsets.
    func shiftingLines(after diff: BufferDiff) -> Self {
        guard diff.delta != 0, let last = lines.last, last.location > diff.changeStart else { return self }
        var copy = self
        copy.lines = FootnoteContext.shifted(lines, diff: diff)
        return copy
    }

    /// Moving a definition must not force a redraw of every linked paragraph.
    func hasSameTargets(as other: Self) -> Bool { values == other.values }

    private static func key(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func definition(_ line: Substring) -> (String, String)? {
        let start = line.prefix(while: { $0 == " " })
        guard start.count <= 3 else { return nil }
        let trimmed = line.dropFirst(start.count)
        guard trimmed.first == "[", let end = trimmed.firstIndex(of: "]"), trimmed[end...].hasPrefix("]:") else { return nil }
        let name = trimmed.dropFirst()[..<end]
        guard name.first != "^", !name.contains("["), name.utf16.count <= 999 else { return nil }
        let id = key(String(name))
        guard !id.isEmpty, let target = address(String(trimmed[end...].dropFirst(2))) else { return nil }
        return (id, String(target))
    }

    /// Bounds of the destination alone, excluding angle brackets and an
    /// optional Markdown title. Do not truncate malformed titles into working
    /// links. The common single-token form returns the entire slice.
    static func address(_ raw: String) -> Substring? {
        var rest = raw[...]
        while rest.first?.isWhitespace == true { rest.removeFirst() }
        while rest.last?.isWhitespace == true { rest.removeLast() }
        guard !rest.isEmpty else { return nil }
        let target: Substring
        if rest.first == "<" {
            guard let end = rest.firstIndex(of: ">") else { return nil }
            target = rest.dropFirst()[..<end]
            rest = rest[rest.index(after: end)...]
        } else {
            target = rest.prefix(while: { !$0.isWhitespace })
            rest = rest[target.endIndex...]
        }
        guard !target.isEmpty, !target.contains("<"), !target.contains(">"),
              !target.contains("\\"), !target.utf8.contains(where: { $0 < 32 }) else { return nil }
        if !rest.isEmpty {
            guard rest.first?.isWhitespace == true else { return nil }
            let title = rest.drop(while: \.isWhitespace)
            guard title.count >= 2, (title.first == "\"" && title.last == "\"")
                || (title.first == "'" && title.last == "'")
                || (title.first == "(" && title.last == ")") else { return nil }
        }
        return target
    }

    /// Parse only when the token may have a title or a wrapper. Regular
    /// links are the hot path for styling and HTML export.
    static func inlineDestination(_ raw: String) -> String {
        guard raw.first == "<" || raw.utf8.contains(where: { $0 <= 32 }) else { return raw }
        return address(raw).map(String.init) ?? raw
    }

    /// Recheck the indexed line before selecting the destination. Never
    /// return offsets into unrelated text if the view has already changed.
    func destinationRange(for label: String, in text: NSString) -> NSRange? {
        let wanted = Self.key(label)
        guard let entry = values[wanted] else { return nil }
        let line = lines[entry.lineIndex]
        guard NSMaxRange(line) <= text.length else { return nil }
        var startOfLine = 0, endOfContent = 0
        text.getLineStart(&startOfLine, end: nil, contentsEnd: &endOfContent,
                          for: NSRange(location: line.location, length: 0))
        guard startOfLine == line.location, endOfContent == NSMaxRange(line),
              let (name, address) = Self.definition(text.substring(with: line)[...]),
              name == wanted, address.utf8.elementsEqual(entry.address.utf8) else { return nil }
        let start = text.range(of: "]:", options: .literal, range: line)
        guard start.location != NSNotFound else { return nil }
        let value = text.range(of: address, options: .literal, range: NSRange(
            location: start.upperBound, length: line.upperBound - start.upperBound))
        return value.location == NSNotFound ? nil : value
    }

    static func isDefinitionBlock(_ content: String) -> Bool {
        guard content.contains("]:") else { return false }
        let lines = content.split(whereSeparator: \.isNewline)
        return !lines.isEmpty && lines.allSatisfy { definition($0) != nil }
    }

    static func isReference(_ markers: [NSRange], in text: NSString) -> Bool {
        markers.count == 4 && markers[2].location < text.length && text.character(at: markers[2].location) == 91
    }

    func lookup(_ range: NSRange, in text: NSString) -> String? {
        values[Self.key(text.substring(with: range))]?.address
    }

    func editorURL(_ range: NSRange, in text: NSString) -> URL? {
        lookup(range, in: text).flatMap(Self.openableURL)
    }

    /// Keep a relative document path distinct from a network address.
    /// The host may have its own file navigation, so do not manufacture a URL.
    static func openableURL(_ target: String) -> URL? {
        // A fragment starts with #. Every allowed URL scheme contains a colon.
        guard target.utf8.first == UInt8(ascii: "#") || target.utf8.contains(UInt8(ascii: ":")),
              !target.contains("\\"),
              !target.utf8.contains(where: { $0 < 32 || $0 == 127 }),
              let url = URL(string: target), url.user == nil, url.password == nil else { return nil }
        if target.hasPrefix("#") { return target.utf16.count > 1 ? url : nil }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false ? url : nil
        case "mailto": return url.path.isEmpty ? nil : url
        default: return nil
        }
    }
}

/// One disambiguation rule for in-document clicks, the HTML outline and
/// generated heading IDs. Resolve on click instead of allocating on every edit.
struct HeadingIdentifiers {
    private var used: Set<String> = []
    private var next: [String: Int] = [:]

    mutating func insert(_ title: String) -> String {
        let base = title.lowercased().split(whereSeparator: { $0.isWhitespace })
            .map { $0.filter { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" } }
            .filter { !$0.isEmpty }.joined(separator: "-")
        let stem = base.isEmpty ? "section" : base
        var id = stem
        var suffix = next[stem, default: 1]
        while !used.insert(id).inserted {
            id = "\(stem)-\(suffix)"
            suffix += 1
        }
        next[stem] = suffix
        return id
    }

    static func target(_ fragment: String, in text: NSString, tokens: [MarkdownToken], registry: ExtensionRegistry) -> Int? {
        var ids = HeadingIdentifiers()
        for token in tokens where token.kind == .heading && NSMaxRange(token.contentRange) <= text.length {
            let nodes = InlineParser.parse(text, range: token.contentRange, registry: registry)
            let title = ContentsSnapshot.titleWithoutClosingHashes(ContentsSnapshot.plainText(nodes, in: text))
            guard !title.isEmpty else { continue }
            if ids.insert(title) == fragment.lowercased() { return token.range.location }
        }
        return nil
    }
}
