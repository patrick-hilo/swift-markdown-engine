import Foundation

/// Definitions are data, never inlined into the editor source. Link nodes
/// retain local UTF-16 ranges, even when their definition is in another block.
struct ReferenceLinks: Equatable {
    private var values: [String: String] = [:]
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
            for line in text.substring(with: range).split(whereSeparator: \.isNewline) {
                guard let (key, target) = definition(line) else { break }
                if result.values[key] == nil { result.values[key] = target }
            }
        }
        return result
    }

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
        let rest = trimmed[end...].dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty, !rest.isEmpty else { return nil }
        let pieces = rest.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let target = pieces.first else { return nil }
        if pieces.count == 2 {
            let title = pieces[1].trimmingCharacters(in: .whitespaces)
            guard title.count >= 2, (title.first == "\"" && title.last == "\"")
                || (title.first == "'" && title.last == "'")
                || (title.first == "(" && title.last == ")") else { return nil }
        }
        var value = target
        if target.hasPrefix("<"), target.hasSuffix(">") { value = target.dropFirst().dropLast() }
        guard !value.isEmpty, !value.contains("<"), !value.contains(">"), !value.contains("\\") else { return nil }
        return (id, String(value))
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
        values[Self.key(text.substring(with: range))]
    }

    func editorURL(_ range: NSRange, in text: NSString) -> URL? {
        guard let target = lookup(range, in: text), let url = URL(string: target) else { return nil }
        if target.hasPrefix("#") { return url }
        switch url.scheme?.lowercased() {
        case "http", "https": return url.host?.isEmpty == false ? url : nil
        case "mailto": return url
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
