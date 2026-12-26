import Foundation

/// Checks the syntax that a single native undo can safely restyle in isolation.
/// The caller proves that both surrounding spans and the visible text match.
enum RestoredLine {
    static func kind(before: String, after: String, isolated: Bool, caret: Int?) -> BlockKind? {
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
        if old.hasPrefix("> "), new.hasPrefix("> ") {
            let previous = old.dropFirst(2), current = new.dropFirst(2)
            // A standalone quote label can change or cease to be an alert.
            // In either case the caller will repaint the entire quotation.
            if quoteLabel(previous), quoteLabel(current) { return .blockquote }
            old = previous
            new = current
            kind = .blockquote
        } else if let bullet = old.first, "-*+".contains(bullet), old.hasPrefix("\(bullet) ") {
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
        guard let a = spans(in: old, quote: kind == .blockquote),
              let b = spans(in: new, quote: kind == .blockquote), a.count == b.count else { return nil }
        if a.elementsEqual(b, by: { $0.literal == $1.literal }) { return kind }
        guard let caret, let pair = zip(a, b).first(where: { $0.literal != $1.literal }),
              editedContent(of: pair, before: old, after: new,
                            at: caret - after[..<new.startIndex].utf16.count) else { return nil }
        return kind
    }

    /// With the same word boundaries and byte-identical punctuation the
    /// emphasis markers on adjacent quote lines keep their meaning. A label
    /// beginning with [ can still change the accent of the entire quotation.
    static func sameQuoteStructure(_ before: String, _ after: String) -> Bool {
        guard !before.hasPrefix("> ["), !after.hasPrefix("> [") else { return false }
        func structure(_ line: String) -> [UInt8] {
            var result: [UInt8] = []
            var word = false
            for byte in line.utf8 {
                switch byte {
                case 48...57, 65...90, 97...122:
                    if !word { result.append(65) }
                    word = true
                default:
                    result.append(byte)
                    word = false
                }
            }
            return result
        }
        return structure(before) == structure(after)
    }

    private static func quoteLabel(_ body: Substring) -> Bool {
        guard body.first == "[", body.last == "]", body.count >= 3 else { return false }
        let text = body.dropFirst().dropLast()
        let label = text.first == "!" ? text.dropFirst() : text
        return !label.isEmpty && label.allSatisfy { $0.isASCII && $0.isLetter }
    }

    private static func plainPrefix(in line: Substring, before heading: Substring) -> Bool {
        guard line.first?.isLetter == true || line.first?.isNumber == true,
              let marker = line.firstIndex(of: "#"),
              line[..<marker].allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }),
              line[marker...].utf8.elementsEqual(heading.utf8) else { return false }
        let level = heading.prefix { $0 == "#" }.count
        let body = heading.dropFirst(level)
        return level <= 6 && body.first == " " && spans(in: body.dropFirst()) != nil
    }

    private typealias Span = (token: MarkdownToken, literal: [UInt8])

    // If any span changed, allow just one run of plain typing at the
    // restored caret. Verify every other UTF-16 unit, including the link
    // destination, delimiters and the contents of all other spans.
    private static func editedContent(of pair: (Span, Span), before: Substring,
                                      after: Substring, at caret: Int) -> Bool {
        let a = pair.0.token, b = pair.1.token
        guard a.kind == b.kind, a.contentRange.location == b.contentRange.location else { return false }
        let old = String(before) as NSString, new = String(after) as NSString
        let delta = new.length - old.length
        let start = caret - max(0, delta)
        guard delta != 0, start >= a.contentRange.location,
              start <= min(NSMaxRange(a.contentRange), NSMaxRange(b.contentRange)),
              b.contentRange.length - a.contentRange.length == delta else { return false }
        let (long, short) = delta > 0 ? (new, old) : (old, new)
        let added = long.substring(with: NSRange(location: start, length: abs(delta)))
        return added.allSatisfy { $0.isLetter || $0.isNumber || $0 == " " }
            && NativeTextViewCoordinator.sameUnits(long, at: 0, short, at: 0, length: start)
            && NativeTextViewCoordinator.sameUnits(long, at: start + abs(delta), short, at: start, length: short.length - start)
    }

    // Use the renderer's tokenizer. Compare bytes because Swift string
    // equality can fold different Unicode spellings into one.
    private static func spans(in body: Substring, quote: Bool = false) -> [Span]? {
        guard body.first?.isLetter == true || body.first?.isNumber == true else { return nil }
        func ordinary(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || " .,:;!?*_~-–—'’„“”".contains(c) ||
                (quote && c.unicodeScalars.first?.properties.isEmojiPresentation == true)
        }
        if body.allSatisfy(ordinary) { return [] }
        guard !body.contains("[["), !body.contains("[^"), !body.contains("!["),
              !body.contains("```"), !body.contains("|") else { return nil }

        let line = String(body)
        let text = line as NSString
        let tokens = MarkdownTokenizer.cachedBlockTokens(kind: .paragraph, sub: line)
        var spans = [Span](), start = 0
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
            spans.append((token, Array(text.substring(with: token.range).utf8)))
            start = NSMaxRange(token.range)
        }
        return text.substring(from: start).allSatisfy(ordinary) ? spans : nil
    }
}
