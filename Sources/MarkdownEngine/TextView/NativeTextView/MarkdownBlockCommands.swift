import AppKit

/// The complete blocks touched by a selection, in displayed UTF-16 coordinates.
/// A nonempty selection ends on its last character, including a line break.
public struct MarkdownBlockExtent: Equatable, Sendable {
    /// Includes the final line terminator if one is present.
    public let range: NSRange
    /// Inserting before YAML at offset zero would turn the metadata into prose.
    public let startsWithFrontMatter: Bool
    /// An extension can consume through EOF without a closing delimiter.
    public let endsWithExtension: Bool
    /// The body between the fences when a single code block is selected.
    public let code: NSRange?

    static func resolve(_ selection: NSRange, in text: NSString, blocks: [Block]) -> Self? {
        guard selection.location >= 0, selection.location <= text.length,
              selection.length >= 0, selection.length <= text.length - selection.location else { return nil }
        var start = selection.location
        if start == text.length {
            if start == 0 || text.character(at: start - 1) == 10 || text.character(at: start - 1) == 13 {
                return Self(range: selection, startsWithFrontMatter: false, endsWithExtension: false, code: nil)
            }
            start -= 1
        }
        let last = selection.length == 0 ? start : selection.upperBound - 1
        guard let lo = Block.containing(start, in: blocks), let hi = Block.containing(last, in: blocks) else { return nil }
        let first = blocks[lo], final = blocks[hi]
        // A run of blank lines is one parser block but each line remains
        // a distinct place to type. Never jump across the whole run.
        let lower = first.kind == .blank
            ? text.lineRange(for: NSRange(location: start, length: 0)).location : first.range.location
        let upper = final.kind == .blank
            ? text.lineRange(for: NSRange(location: last, length: 0)).upperBound : final.range.upperBound
        guard lower <= start, upper > last, upper <= text.length else { return nil }
        var code: NSRange?
        if lo == hi, first.kind == .fencedCode {
            let from = text.lineRange(for: NSRange(location: lower, length: 0)).upperBound
            let to = text.lineRange(for: NSRange(location: upper - 1, length: 0)).location
            if from <= to { code = NSRange(location: from, length: to - from) }
        }
        let endsWithExtension: Bool
        if case .ext = final.kind { endsWithExtension = true } else { endsWithExtension = false }
        return Self(range: NSRange(location: lower, length: upper - lower),
                    startsWithFrontMatter: first.kind == .frontMatter,
                    endsWithExtension: endsWithExtension, code: code)
    }
}

/// A checkbox in a parsed list item. Its position does not depend on the
/// marker's current presentation, including while editing the raw syntax.
public struct MarkdownTaskMarker: Equatable, Sendable {
    /// The single UTF-16 unit between the square brackets.
    public let tick: NSRange
    /// Both lowercase and uppercase X mean complete.
    public let checked: Bool

    static func selected(_ selection: NSRange, in text: NSString, blocks: [Block],
                         matching state: Bool? = nil, firstOnly: Bool = false) -> [Self] {
        guard selection.location >= 0, selection.location <= text.length,
              selection.length >= 0, selection.length <= text.length - selection.location else { return [] }
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        guard line.length > 0, let lo = Block.containing(line.location, in: blocks) else { return [] }
        let end = selection.length == 0 ? line.upperBound : selection.upperBound
        var result: [Self] = []
        for i in lo..<blocks.count {
            let block = blocks[i]
            if block.range.location >= end { break }
            guard block.kind == .list else { continue }
            var cursor = max(line.location, block.range.location)
            let limit = min(block.range.upperBound, end)
            while cursor < limit {
                let item = text.lineRange(for: NSRange(location: cursor, length: 0))
                guard item.upperBound > cursor, item.upperBound <= block.range.upperBound else { return [] }
                if let marker = DocumentAST.taskMarker(item, text), state == nil || state == marker.checked {
                    result.append(marker)
                    if firstOnly { return result }
                }
                cursor = item.upperBound
            }
        }
        return result
    }
}

/// Commands can use the live parse without exposing the internal block tree.
/// The editor declines transient input, multiple selections and raw source.
@MainActor public protocol MarkdownBlockCommandAccess: AnyObject {
    /// The smallest complete run of blocks covering the current selection.
    var selectedBlockExtent: MarkdownBlockExtent? { get }
    /// Pass nil for either state. Limit the result during menu validation.
    func selectedTaskMarkers(matching state: Bool?, firstOnly: Bool) -> [MarkdownTaskMarker]
    /// Change all touched tasks in one native edit. Returns false if none
    /// would change or if the text system declines the edit.
    @discardableResult func setSelectedTasks(checked: Bool) -> Bool
}

extension NativeTextView: MarkdownBlockCommandAccess {
    var commandCoordinator: NativeTextViewCoordinator? {
        if #available(macOS 15.0, *), isWritingToolsActive { return nil }
        guard !editorWasDismantled, !configuration.rawSourceMode, !hasMarkedText(), selectedRanges.count == 1,
              let coordinator = delegate as? NativeTextViewCoordinator, !coordinator.isWritingToolsActive else { return nil }
        return coordinator
    }

    private var commandContext: (NSRange, NSString, [Block])? {
        guard let coordinator = commandCoordinator else { return nil }
        let text = string
        return (selectedRange(), text as NSString, coordinator.parsedDocument(for: text).blocks)
    }

    /// The current paragraph or block, without re-parsing on a cache hit.
    public var selectedBlockExtent: MarkdownBlockExtent? {
        guard let (selection, text, blocks) = commandContext else { return nil }
        return MarkdownBlockExtent.resolve(selection, in: text, blocks: blocks)
    }

    /// Only list items participate. Code, metadata and literal examples are skipped.
    public func selectedTaskMarkers(matching state: Bool?, firstOnly: Bool) -> [MarkdownTaskMarker] {
        guard let (selection, text, blocks) = commandContext else { return [] }
        return MarkdownTaskMarker.selected(selection, in: text, blocks: blocks, matching: state, firstOnly: firstOnly)
    }

    /// Commit only the changed task states, preserving the user's selection,
    /// every inline attribute and the text system's normal undo registration.
    @discardableResult
    public func setSelectedTasks(checked: Bool) -> Bool {
        guard isEditable, pendingTaskUpdate == nil, let storage = textStorage,
              let (selection, text, blocks) = commandContext else { return false }
        let markers = MarkdownTaskMarker.selected(selection, in: text, blocks: blocks, matching: !checked, firstOnly: false)
        guard let first = markers.first?.tick, let last = markers.last?.tick else { return false }
        let range = NSRange(location: first.location, length: last.upperBound - first.location)
        guard range.upperBound <= storage.length else { return false }
        let replacement = NSMutableAttributedString(attributedString: storage.attributedSubstring(from: range))
        let tick = checked ? "x" : " "
        replacement.beginEditing()
        for marker in markers {
            let at = marker.tick.location - range.location
            replacement.mutableString.replaceCharacters(in: NSRange(location: at, length: 1), with: tick)
        }
        replacement.endEditing()
        guard shouldChangeText(in: range, replacementString: replacement.string) else { return false }
        storage.replaceCharacters(in: range, with: replacement)
        if selectedRange() != selection { setSelectedRange(selection) }
        pendingTaskUpdate = (range, selection, markers.count)
        defer { pendingTaskUpdate = nil }
        didChangeText()
        return true
    }
}
