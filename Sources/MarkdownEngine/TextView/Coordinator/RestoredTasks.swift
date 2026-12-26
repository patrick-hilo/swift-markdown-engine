import AppKit

/// AppKit can restore several checkboxes without going through textDidChange.
/// Prove the document differs only in the states of existing list tasks.
struct RestoredTasks {
    let ticks: [Int]
    let display: NSString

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

    private static func isTick(_ value: UInt16) -> Bool { value == 88 || value == 120 }

    /// Compare UTF-16 in bounded chunks. A surrogate pair or a checkbox
    /// can straddle the boundary, so check the brackets in the full string.
    private static func changedTicks(_ old: NSString, _ new: NSString) -> [Int]? {
        let length = new.length
        guard length == old.length, length >= 3 else { return nil }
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
                    guard i > 0, i + 1 < length, new.character(at: i - 1) == 91, new.character(at: i + 1) == 93,
                          lhs[index] == 32 && isTick(rhs[index]) || isTick(lhs[index]) && rhs[index] == 32 else { return nil }
                    offsets.append(i)
                }
            }
            return offsets.isEmpty ? nil : offsets
        }
    }

    init?(before: String, after: String, visible: String,
          links: [WikiLinkService.RangeKey: WikiLinkService.LinkMetadata]) {
        guard before.utf16.count == after.utf16.count else { return nil }
        // Never infer identity from display text alone. A label can be
        // repeated throughout the document with different hidden targets.
        let prior = WikiLinkService.makeDisplayState(from: before)
        let next = WikiLinkService.makeDisplayState(from: after)
        guard Self.sameLinks(links, prior.metadata), Self.sameLinks(links, next.metadata),
              NativeTextViewCoordinator.sameSource(next.display, visible),
              let offsets = Self.changedTicks(prior.display as NSString, next.display as NSString) else { return nil }
        ticks = offsets
        display = next.display as NSString
    }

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
