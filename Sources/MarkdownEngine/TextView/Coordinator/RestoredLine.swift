import Foundation

/// Checks the syntax that a single native undo can safely restyle in isolation.
/// The caller proves that both surrounding spans and the visible text match.
enum RestoredLine {
    static func kind(before: String, after: String, isolated: Bool) -> BlockKind? {
        var old = before[...], new = after[...]
        func ending(_ body: inout Substring) -> Character? {
            body.last?.isNewline == true ? body.removeLast() : nil
        }
        guard ending(&old) == ending(&new) else { return nil }

        // Typing in front of an ATX marker makes it literal. Only accept
        // changes to the text before that marker, never to the syntax itself.
        if isolated, old.first == "#" && plainPrefix(in: new, before: old) { return .paragraph }
        if isolated, new.first == "#" && plainPrefix(in: old, before: new) { return .heading }

        let kind: BlockKind
        if let bullet = old.first, "-*+".contains(bullet), old.hasPrefix("\(bullet) ") {
            let prefix = ["\(bullet) [ ] ", "\(bullet) [x] ", "\(bullet) [X] "]
                .first { old.hasPrefix($0) } ?? "\(bullet) "
            guard new.hasPrefix(prefix) else { return nil }
            old = old.dropFirst(prefix.count)
            new = new.dropFirst(prefix.count)
            kind = .list
        } else if old.first == "#" {
            let level = old.prefix { $0 == "#" }.count
            guard level <= 6 else { return nil }
            let prefix = String(repeating: "#", count: level) + " "
            guard old.hasPrefix(prefix), new.hasPrefix(prefix) else { return nil }
            old = old.dropFirst(prefix.count)
            new = new.dropFirst(prefix.count)
            kind = .heading
        } else {
            guard !BlockParser.isListItem(before), !BlockParser.isListItem(after) else { return nil }
            kind = .paragraph
        }
        guard let a = preservedSpans(old), let b = preservedSpans(new), a == b else { return nil }
        return kind
    }

    private static func plainPrefix(in line: Substring, before heading: Substring) -> Bool {
        guard line.first?.isLetter == true || line.first?.isNumber == true,
              let marker = line.firstIndex(of: "#"),
              line[..<marker].allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }),
              line[marker...].utf8.elementsEqual(heading.utf8) else { return false }
        let level = heading.prefix { $0 == "#" }.count
        let body = heading.dropFirst(level)
        return level <= 6 && body.first == " " && preservedSpans(body.dropFirst()) != nil
    }

    // Only prose and emphasis may change. Use the same tokenizer as the
    // renderer to keep the spelling and order of each link and code span,
    // including Unicode sequences that compare equal as Swift strings.
    private static func preservedSpans(_ body: Substring) -> [[UInt8]]? {
        guard body.first?.isLetter == true || body.first?.isNumber == true else { return nil }
        func ordinary(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || " .,:;!?*_~-–—'’„“”".contains(c)
        }
        if body.allSatisfy(ordinary) { return [] }
        guard !body.contains("[["), !body.contains("[^"), !body.contains("!["),
              !body.contains("```"), !body.contains("|") else { return nil }

        let line = String(body)
        let text = line as NSString
        let tokens = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: line)
        var spans = [[UInt8]](), start = 0
        for token in tokens {
            switch token.kind {
            case .bold, .italic, .boldItalic: continue
            case .link:
                guard !ReferenceLinks.isReference(token.markerRanges, in: text) else { return nil }
            case .inlineCode: break
            default: return nil
            }
            if NSMaxRange(token.range) <= start { continue } // Code inside an already covered link.
            guard token.range.location >= start else { return nil }
            let gap = NSRange(location: start, length: token.range.location - start)
            guard text.substring(with: gap).allSatisfy(ordinary) else { return nil }
            spans.append(Array(text.substring(with: token.range).utf8))
            start = NSMaxRange(token.range)
        }
        return text.substring(from: start).allSatisfy(ordinary) ? spans : nil
    }
}
