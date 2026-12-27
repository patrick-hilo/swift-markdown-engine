import AppKit

public enum MarkdownTextUnit: Sendable { case block, sentence, styled, word }

/// Both ranges use the text view's UTF-16 offsets. Select the readable text.
/// On deletion also remove its own delimiters, link destination or list marker.
public struct MarkdownStyledExtent: Equatable, Sendable {
    public let range: NSRange
    public let content: NSRange
    public let extensionID: String?

    private init(_ range: NSRange, content: NSRange? = nil, extensionID: String? = nil) {
        self.range = range
        self.content = content ?? range
        self.extensionID = extensionID
    }

    static func resolve(_ selection: NSRange, in text: NSString, blocks: [Block], tokens: [MarkdownToken],
                        unit: MarkdownTextUnit) -> Self? {
        guard selection.location >= 0, selection.location <= text.length, selection.length >= 0,
              selection.length <= text.length - selection.location, text.length > 0 else { return nil }
        let position = min(selection.location, text.length - 1)
        guard let index = Block.containing(position, in: blocks) else { return nil }
        let block = blocks[index]
        guard selection.upperBound <= block.range.upperBound else { return nil }
        switch block.kind {
        case .paragraph, .heading, .list, .blockquote: break
        case .fencedCode where unit == .block: break
        default: return nil
        }

        // Tokens are grouped by block. Token ranges within a block can nest.
        let group = tokensInBlock(block.range, tokens)
        guard let body = paragraph(block, at: position, in: text, tokens: group),
              body.content.length > 0, body.range.upperBound <= text.length,
              body.content.location <= selection.location,
              selection.upperBound <= body.content.upperBound else { return nil }
        if unit == .block { return body }

        var style: Self?
        for token in group {
            switch token.kind {
            case .heading, .blockquote: continue
            default: break
            }
            let span = token.range, content = token.contentRange
            let inside = selection.length == 0 ? NSLocationInRange(selection.location, span)
                                               : NSIntersectionRange(selection, span).length > 0
            guard inside else { continue }
            // An already selected paragraph can contain multiple inline spans.
            if selection == body.content && selection != span { continue }
            guard contains(body.content, span), content.length > 0, contains(span, content),
                  selection == span || contains(content, selection) else {
                if selection.length > 0 && contains(selection, span) { continue }
                return nil
            }
            let id: String?
            switch token.kind {
            case .bold, .italic, .boldItalic, .inlineCode, .link, .wikiLink, .inlineLatex: id = nil
            case .extensionSpan(let name): id = name
            default: return nil
            }
            if style.map({ span.length < $0.range.length }) ?? true {
                style = Self(span, content: content, extensionID: id)
            }
        }
        let scope = style ?? Self(body.content)
        if unit == .styled { return scope }

        return linguisticUnit(unit, selection: selection, in: text, body: body.content, style: style, tokens: group)
    }

    private static func contains(_ outer: NSRange, _ inner: NSRange) -> Bool {
        outer.location <= inner.location && inner.upperBound <= outer.upperBound
    }

    private static func tokensInBlock(_ range: NSRange, _ tokens: [MarkdownToken]) -> ArraySlice<MarkdownToken> {
        func first(_ offset: Int) -> Int {
            var left = 0, right = tokens.count
            while left < right {
                let mid = left + (right - left) / 2
                if tokens[mid].range.location < offset { left = mid + 1 } else { right = mid }
            }
            return left
        }
        return tokens[first(range.location)..<first(range.upperBound)]
    }

    private static func paragraph(_ block: Block, at position: Int, in text: NSString,
                                  tokens: ArraySlice<MarkdownToken>) -> Self? {
        var trimmed = block.range
        while trimmed.length > 0, [10, 13].contains(text.character(at: trimmed.upperBound - 1)) {
            trimmed.length -= 1
        }
        switch block.kind {
        case .paragraph: return Self(trimmed)
        case .list:
            let line = text.lineRange(for: NSRange(location: position, length: 0))
            guard contains(block.range, line), let content = DocumentAST.listContent(line, text) else { return nil }
            return Self(line, content: content)
        case .blockquote:
            guard let quote = tokens.first(where: { $0.kind == .blockquote &&
                $0.range.location <= position && position <= $0.range.upperBound }) else { return nil }
            return Self(quote.range, content: quote.contentRange)
        case .heading, .fencedCode:
            let kind: MarkdownTokenKind = block.kind == .heading ? .heading : .codeBlock
            guard let target = tokens.first(where: { $0.kind == kind }),
                  contains(trimmed, target.contentRange) else { return nil }
            return Self(trimmed, content: target.contentRange)
        default: return nil
        }
    }

    private static func linguisticUnit(_ unit: MarkdownTextUnit, selection: NSRange, in text: NSString,
                                        body: NSRange, style: Self?, tokens: ArraySlice<MarkdownToken>) -> Self? {
        let limits = unit == .word ? style?.content ?? body : body
        let hit = selection.location == limits.upperBound ? selection.location - 1 : selection.location
        guard NSLocationInRange(hit, limits) else { return nil }

        // Sentence boundaries must not extend into a neighbouring list item.
        var first = 0, endOfLine = 0
        text.getLineStart(&first, end: nil, contentsEnd: &endOfLine, for: NSRange(location: hit, length: 0))
        let line = NSIntersectionRange(limits, NSRange(location: first, length: endOfLine - first))
        guard NSLocationInRange(hit, line) else { return nil }
        let source = text.substring(with: line) as NSString
        var found: NSRange?
        let option: NSString.EnumerationOptions = unit == .word ? .byWords : .bySentences
        var options: NSString.EnumerationOptions = [option, .substringNotRequired]
        if hit - line.location > line.length / 2 { options.insert(.reverse) }
        source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: options) { _, range, _, stop in
            if NSLocationInRange(hit - line.location, range) {
                found = NSRange(location: line.location + range.location, length: range.length)
                stop.pointee = true
            }
        }
        guard var target = found else { return nil }
        func skipSpaces(from start: Int, to end: Int) -> Int {
            var offset = start
            while offset < end, [32, 9].contains(text.character(at: offset)) { offset += 1 }
            return offset
        }
        // A sentence ending in ".** " is normally split *before* the closing
        // markers. Keep both delimiters with the preceding sentence.
        for token in tokens {
            switch token.kind {
            case .heading, .blockquote: continue
            default: break
            }
            let span = token.range, content = token.contentRange
            guard NSIntersectionRange(target, span).length > 0, !contains(target, span) else { continue }
            if contains(content, target) { continue }
            if target.location >= content.upperBound && span.upperBound <= hit {
                let start = skipSpaces(from: span.upperBound, to: target.upperBound)
                target = NSRange(location: start, length: target.upperBound - start)
            } else if contains(target, content), contains(body, span) {
                target = NSUnionRange(target, span)
            } else { return nil }
        }
        guard contains(body, target), target.length > 0, NSLocationInRange(hit, target) else { return nil }
        var visible = target, remove = target, end = min(body.upperBound, endOfLine)
        if let style {
            if style.content == target || style.range == target {
                visible = style.content
                remove = style.range
            } else if contains(style.content, target) {
                end = style.content.upperBound
            }
        }
        remove.length = skipSpaces(from: remove.upperBound, to: end) - remove.location
        return Self(remove, content: visible, extensionID: style?.extensionID)
    }
}

@MainActor public protocol MarkdownStyledScopeAccess: AnyObject {
    func textExtent(for unit: MarkdownTextUnit) -> MarkdownStyledExtent?
}

extension NativeTextView: MarkdownStyledScopeAccess {
    public func textExtent(for unit: MarkdownTextUnit) -> MarkdownStyledExtent? {
        guard let coordinator = commandCoordinator else { return nil }
        let text = string
        let parsed = coordinator.parsedDocument(for: text)
        return MarkdownStyledExtent.resolve(selectedRange(), in: text as NSString,
                                             blocks: parsed.blocks, tokens: parsed.tokens, unit: unit)
    }
}
