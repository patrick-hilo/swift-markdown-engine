import AppKit

/// AppKit can restore text without textDidChange. Match the old and new
/// storage coordinates, the current link IDs and every displayed character
/// before reusing layout outside a restored range.
struct RestoredDisplay {
    enum Change {
        case tasks([Int])
        case paragraph(NSRange)
    }

    let current: NSString
    let change: Change
    private let links: Metadata

    private typealias Metadata = [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata]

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
        guard Self.sameLinks(links, prior.metadata), Self.sameLinks(links, next.metadata),
              NativeTextViewCoordinator.sameSource(next.display, visible),
              let change = Self.difference(prior.display as NSString, next.display as NSString) else { return nil }
        self.current = next.display as NSString
        self.change = change
        self.links = links
    }

    /// TextKit can restore a different attributed run for the same display
    /// name. A subsequent edit prefers that run over the cached identifier.
    /// Check the entire name (including image links) before trusting it.
    func matchesTargets(in storage: NSTextStorage?) -> Bool {
        guard !links.isEmpty else { return true }
        guard let storage, storage.length == current.length else { return false }
        for (key, expected) in links {
            // sameLinks already proved these ranges against the parsed text.
            let marker = current.character(at: key.location) == 0x21 ? 3 : 2
            let name = NSRange(location: key.location + marker, length: key.length - marker - 2)
            guard name.length > 0 else { return false }
            var run = NSRange()
            let target = storage.attribute(.wikiLinkID, at: name.location, longestEffectiveRange: &run, in: name)
            guard run == name else { return false }
            switch (expected.id, target) {
            case (nil, nil): break
            case let (.some(id), live as String) where id.utf8.elementsEqual(live.utf8): break
            default: return false
            }
        }
        return true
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
