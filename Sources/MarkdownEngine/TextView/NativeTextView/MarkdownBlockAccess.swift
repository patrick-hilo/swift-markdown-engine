import AppKit

extension Block {
    static func containing(_ start: Int, in blocks: [Block]) -> Int? {
        var lo = 0, hi = blocks.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if NSMaxRange(blocks[mid].range) <= start { lo = mid + 1 } else { hi = mid }
        }
        guard lo < blocks.count, NSLocationInRange(start, blocks[lo].range) else { return nil }
        return lo
    }
}

/// A snapshot for a host paragraph command. Ranges refer to displayed UTF-16
/// text. A multi-line selection extending through a line break ends on that line.
public enum MarkdownBlockSelection: Equatable, Sendable {
    /// The selected lines can be wrapped in another block.
    case prose
    /// The enclosing quotation, with the optional name inside its alert marker.
    case quote(range: NSRange, alertName: NSRange?)
    /// A single displayed formula, including both delimiters.
    case math(range: NSRange)
    /// The selection touches a code fence, table, metadata, an extension or a
    /// mixture of quotes or math with other blocks. Do not splice a new block.
    case protected

    // The block parser accepts suffixes such as "$$ and more". Unwrapping
    // such a line is ambiguous. Check only the line containing the first
    // closing token, even in a very long formula, during menu validation.
    private static func canUnwrapMath(in range: NSRange, text: NSString) -> Bool {
        guard range.length >= 4 else { return false }
        let final = text.lineRange(for: NSRange(location: range.upperBound - 1, length: 0))
        var start = final.location
        if start == range.location {
            let open = text.range(of: "$$", options: .literal, range: final)
            guard open.location != NSNotFound else { return false }
            start = open.upperBound
        }
        let end = NSMaxRange(final)
        let close = text.range(of: "$$", options: .literal, range: NSRange(location: start, length: end - start))
        guard close.location != NSNotFound else { return false }
        for i in close.upperBound..<end {
            switch text.character(at: i) {
            case 32, 9, 13, 10: continue
            default: return false
            }
        }
        return true
    }

    static func resolve(_ selection: NSRange, in text: NSString, blocks: [Block]) -> Self? {
        guard selection.location >= 0, selection.location <= text.length,
              selection.length >= 0, selection.length <= text.length - selection.location else { return nil }
        var start = selection.location
        if start == text.length {
            guard start > 0 else { return .prose }
            switch text.character(at: start - 1) {
            case 10, 13: return .prose
            default: start -= 1
            }
        }
        let last = selection.length == 0 ? start : selection.upperBound - 1
        guard let lo = Block.containing(start, in: blocks) else { return nil }
        for index in lo..<blocks.count {
            let block = blocks[index]
            let single = index == lo && last < block.range.upperBound
            switch block.kind {
            case .paragraph, .heading, .list, .thematicBreak, .blank:
                if last < block.range.upperBound { return .prose }
            case .blockquote where single:
                let header = MarkdownAlert.header(in: text, quote: block.range)
                return .quote(range: block.range, alertName: header?.name)
            case .blockLatex where single:
                return canUnwrapMath(in: block.range, text: text) ? .math(range: block.range) : .protected
            default: return .protected
            }
        }
        return nil
    }
}

/// Read the focused block from the editor's existing parse without re-parsing
/// the whole document for menu commands.
@MainActor public protocol MarkdownBlockAccess: AnyObject {
    /// Returns nil for transient input or when the editor has no matching parse.
    var selectedMarkdownBlock: MarkdownBlockSelection? { get }
}

extension NativeTextView: MarkdownBlockAccess {
    public var selectedMarkdownBlock: MarkdownBlockSelection? {
        guard !configuration.rawSourceMode, !hasMarkedText(), selectedRanges.count == 1,
              let coordinator = delegate as? NativeTextViewCoordinator else { return nil }
        let text = string
        let parsed = coordinator.parsedDocument(for: text)
        return MarkdownBlockSelection.resolve(selectedRange(), in: text as NSString, blocks: parsed.blocks)
    }
}
