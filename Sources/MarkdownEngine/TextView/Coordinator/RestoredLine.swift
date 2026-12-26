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
        guard let a = literalTail(old), let b = literalTail(new), a.utf8.elementsEqual(b.utf8) else { return nil }
        return kind
    }

    private static func plainPrefix(in line: Substring, before heading: Substring) -> Bool {
        guard line.first?.isLetter == true || line.first?.isNumber == true,
              let marker = line.firstIndex(of: "#"),
              line[..<marker].allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " }),
              line[marker...].utf8.elementsEqual(heading.utf8) else { return false }
        let level = heading.prefix { $0 == "#" }.count
        let body = heading.dropFirst(level)
        return level <= 6 && body.first == " " && literalTail(body.dropFirst()) != nil
    }

    // Emphasis stays inside this line. Any link or inline code after it
    // must keep its exact spelling, including the rest of the line.
    private static func literalTail(_ body: Substring) -> Substring? {
        guard body.first?.isLetter == true || body.first?.isNumber == true else { return nil }
        let plain = body.prefix { $0.isLetter || $0.isNumber || " .,:;!?*_~".contains($0) }
        let tail = body[plain.endIndex...]
        guard !tail.isEmpty else { return tail }
        guard plain.last == " ", !tail.contains("[["), !tail.contains("[^"),
              !tail.contains("!["), !tail.contains("```"), !tail.contains("|") else { return nil }
        if tail.first == "[" {
            guard let close = tail.firstIndex(of: "]"), tail[close...].hasPrefix("]("),
                  tail[close...].contains(")") else { return nil }
        } else {
            guard tail.first == "`", tail.dropFirst().contains("`") else { return nil }
        }
        return tail
    }
}
