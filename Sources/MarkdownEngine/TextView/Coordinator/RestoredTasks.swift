import AppKit

/// AppKit can restore text without textDidChange. Match the old and new
/// storage coordinates, the current link IDs and every displayed character
/// before reusing layout outside a restored range.
struct RestoredDisplay {
    enum Change {
        case tasks([Int])
        case paragraph(NSRange)
        case formatted([NSRange])
    }

    let current: NSString
    let change: Change
    let links: Metadata

    typealias Metadata = [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata]

    private static func sameLinks(_ a: Metadata, _ b: Metadata) -> Bool {
        guard a.count == b.count else { return false }
        for (range, value) in a {
            guard let other = b[range], value.storageRange == other.storageRange else { return false }
            switch (value.id, other.id) {
            case (nil, nil): break
            case let (.some(lhs), .some(rhs)) where lhs.utf8.elementsEqual(rhs.utf8): break
            default: return false
            }
        }
        return true
    }

    init?(before: String, after: String, visible: String,
          links: [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata]) {
        guard abs(before.utf16.count - after.utf16.count) <= 4096 else { return nil }
        // Never infer identity from display text alone. A label can be
        // repeated throughout the document with different hidden targets.
        let prior = WikiLinkService.makeDisplayState(from: before)
        let next = WikiLinkService.makeDisplayState(from: after)
        guard Self.sameLinks(links, prior.metadata),
              NativeTextViewCoordinator.sameSource(next.display, visible) else { return nil }
        let old = prior.display as NSString, new = next.display as NSString
        if Self.sameLinks(links, next.metadata), let change = Self.difference(old, new) {
            self.change = change
        } else {
            guard new.length - old.length == after.utf16.count - before.utf16.count,
                  let wrapped = Wrapping(old, new),
                  let stored = Wrapping(before as NSString, after as NSString),
                  wrapped.marker == stored.marker, wrapped.lines.count == stored.lines.count else { return nil }
            self.change = .formatted(wrapped.lines)
        }
        self.current = new
        self.links = next.metadata
    }

    /// A new selection can restyle the restored span before the app has
    /// published its source. That removes IDs at the shifted positions.
    /// Only reconstruct absent IDs for a proven wrap. Never accept a
    /// conflicting or partial run, an unknown label or a distant change.
    func additionalRestoration(in storage: NSTextStorage?) -> [NSRange]? {
        guard !links.isEmpty else { return [] }
        guard let storage, storage.length == current.length else { return nil }
        var adjacent: NSRange?
        for (key, expected) in links {
            // Each range comes from the parsed replacement text.
            let marker = current.character(at: key.location) == 0x21 ? 3 : 2
            let name = NSRange(location: key.location + marker, length: key.length - marker - 2)
            guard name.length > 0 else { return nil }
            var run = NSRange()
            let target = storage.attribute(.wikiLinkID, at: name.location, longestEffectiveRange: &run, in: name)
            guard run == name else { return nil }
            switch (expected.id, target) {
            case (nil, nil): break
            case let (.some(id), live as String) where id.utf8.elementsEqual(live.utf8): break
            case (.some, nil):
                guard case .formatted(let lines) = change,
                      let first = lines.first, let last = lines.last else { return nil }
                if name.location >= first.location, name.upperBound <= last.upperBound { continue }
                let line = current.paragraphRange(for: name)
                guard line.location == last.upperBound + 1, line.length <= 4096,
                      current.character(at: last.upperBound) == 10 else { return nil }
                adjacent = line
            default: return nil
            }
        }
        return adjacent.map { [$0] } ?? []
    }

    /// A format command can change the positions of every following link.
    /// Prove the same wrapping in storage (including opaque identifiers) and
    /// on screen. Checking visible labels alone would accept a swapped ID.
    private struct Wrapping {
        let marker: String
        let lines: [NSRange]

        init?(_ old: NSString, _ new: NSString) {
            let adds = old.length < new.length
            let plain = adds ? old : new, rich = adds ? new : old
            let extra = rich.length - plain.length
            guard (2...4096).contains(extra) else { return nil }
            let start = plain.commonPrefix(with: rich as String, options: .literal).utf16.count
            guard start < plain.length, start == 0 || (start > 1 &&
                  plain.character(at: start - 1) == 10 && plain.character(at: start - 2) == 10),
                  NativeTextViewCoordinator.sameUnits(plain, at: 0, rich, at: 0, length: start) else { return nil }
            let sample = rich.substring(with: NSRange(location: start, length: min(6, rich.length - start)))
            let choices = [("**", "**"), ("*", "*"), ("~~", "~~"), ("==", "=="),
                           ("<u>", "</u>"), ("<mark>", "</mark>"), ("<sub>", "</sub>"), ("<sup>", "</sup>")]
            guard let (open, close) = choices.first(where: { sample.hasPrefix($0.0) }) else { return nil }
            let width = open.utf16.count + close.utf16.count
            let count = extra / width
            guard width * count == extra, (1...96).contains(count) else { return nil }

            var a = start, b = start, result: [NSRange] = []
            for item in 0..<count {
                guard a < plain.length, b < rich.length else { return nil }
                let line = plain.paragraphRange(for: NSRange(location: a, length: 0))
                let wrapped = rich.paragraphRange(for: NSRange(location: b, length: 0))
                guard line.location == a, wrapped.location == b, wrapped.upperBound - start <= 8192,
                      line.length > 0, line.length + width == wrapped.length else { return nil }
                let newline = plain.character(at: line.upperBound - 1) == 10
                let content = plain.substring(with: NSRange(location: a, length: line.length - (newline ? 1 : 0)))
                // An ordered list can start with a digit. Wrapping it in
                // emphasis changes the block type, so the new parse alone
                // cannot prove that the previous layout was ordinary prose.
                guard let first = content.unicodeScalars.first, CharacterSet.alphanumerics.contains(first),
                      !CharacterSet.decimalDigits.contains(first) ||
                        BlockParser.computeBlocks(content).first?.kind == .paragraph,
                      !content.contains(where: { "\r\n\u{2028}\u{2029}\u{60}\\<>".contains($0) }),
                      (open + content + close + (newline ? "\n" : "")).utf8
                        .elementsEqual(rich.substring(with: wrapped).utf8) else { return nil }
                result.append(adds ? wrapped : line)
                a = line.upperBound
                b = wrapped.upperBound
                if item + 1 < count {
                    guard newline, a < plain.length, b < rich.length,
                          plain.character(at: a) == 10, rich.character(at: b) == 10 else { return nil }
                    a += 1
                    b += 1
                }
            }
            guard a == plain.length || plain.character(at: a) == 10,
                  plain.length - a == rich.length - b,
                  NativeTextViewCoordinator.sameUnits(plain, at: a, rich, at: b, length: plain.length - a) else { return nil }
            marker = open
            lines = result
        }
    }

    private static func isTick(_ value: UInt16) -> Bool { value == 88 || value == 120 }

    /// Find a single restored paragraph or a group of checkboxes in one
    /// pass. A surrogate pair or a checkbox can straddle the buffer boundary.
    private static func difference(_ old: NSString, _ new: NSString) -> Change? {
        let length = min(old.length, new.length)
        guard length > 0 else { return nil }
        let size = min(length, 4096)
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: 2 * size) { buffer in
            let lhs = buffer.baseAddress!, rhs = lhs.advanced(by: size)
            var offsets: [Int] = []
            for start in stride(from: 0, to: length, by: size) {
                let range = NSRange(location: start, length: min(size, length - start))
                old.getCharacters(lhs, range: range)
                new.getCharacters(rhs, range: range)
                if memcmp(lhs, rhs, range.length * MemoryLayout<unichar>.stride) == 0 { continue }
                for index in 0..<range.length where lhs[index] != rhs[index] {
                    let i = start + index
                    guard old.length == new.length, i > 0, i + 1 < length,
                          new.character(at: i - 1) == 91, new.character(at: i + 1) == 93,
                          lhs[index] == 32 && isTick(rhs[index]) || isTick(lhs[index]) && rhs[index] == 32 else {
                        guard offsets.isEmpty else { return nil }
                        return paragraph(old, new, first: i)
                    }
                    offsets.append(i)
                }
            }
            if old.length != new.length { return paragraph(old, new, first: length) }
            return offsets.isEmpty ? nil : .tasks(offsets)
        }
    }

    /// The editor can leave the caret in the title while undo restores a
    /// different paragraph. Check every UTF-16 unit following that paragraph.
    private static func paragraph(_ old: NSString, _ new: NSString, first: Int) -> Change? {
        let at = NSRange(location: first, length: 0)
        let prior = old.paragraphRange(for: at), line = new.paragraphRange(for: at)
        guard prior.location == line.location,
              (1...4096).contains(prior.length), (1...4096).contains(line.length),
              old.length - prior.upperBound == new.length - line.upperBound,
              NativeTextViewCoordinator.sameUnits(old, at: prior.upperBound, new, at: line.upperBound,
                                                  length: new.length - line.upperBound),
              RestoredLine.kind(before: old.substring(with: prior), after: new.substring(with: line),
                                isolated: false, caret: nil) == .paragraph else { return nil }
        return .paragraph(line)
    }
}

/// A checkbox-looking string is only safe if the parser classifies it as a task.
struct RestoredTasks {
    let ticks: [Int]
    let display: NSString

    func affectedRanges(in blocks: [Block]) -> [NSRange]? {
        var result: [NSRange] = []
        for offset in ticks {
            guard let i = Block.containing(offset, in: blocks), blocks[i].kind == .list else { return nil }
            let line = display.lineRange(for: NSRange(location: offset, length: 0))
            guard NSIntersectionRange(line, blocks[i].range) == line,
                  DocumentAST.taskMarker(line, display)?.tick.location == offset else { return nil }
            // Contiguous rows share a style pass. Never clear a paragraph
            // in the gap between two distant tasks.
            if let last = result.last, last.upperBound == line.location {
                result[result.count - 1].length += line.length
            } else {
                result.append(line)
            }
        }
        return result
    }
}
