import AppKit

/// An editor selection whose literal content must not be parsed as a new
/// Markdown document. Reading it never writes to the pasteboard.
@MainActor public protocol MarkdownLiteralSelectionAccess: AnyObject {
    var literalSelection: MarkdownLiteralSelection? { get }
}

public struct MarkdownLiteralSelection: Equatable, Sendable {
    enum Kind { case code, inline, table, metadata }
    let kind: Kind
    public let text: String

    public var html: String {
        let escaped = MarkdownHTMLRenderer.escape(text)
        switch kind {
        case .code: return "<pre><code>\(escaped)</code></pre>"
        case .inline: return "<code>\(escaped)</code>"
        case .table, .metadata: return "<pre>\(escaped)</pre>"
        }
    }
}

extension NativeTextView: MarkdownLiteralSelectionAccess {
    public var literalSelection: MarkdownLiteralSelection? {
        let range = selectedRange()
        guard range.length > 0, !configuration.rawSourceMode, !hasMarkedText(),
              NSMaxRange(range) <= (string as NSString).length else { return nil }
        if let table = validTableSelection() {
            return MarkdownLiteralSelection(kind: .table, text: table.text)
        }
        guard let coordinator = delegate as? NativeTextViewCoordinator else { return nil }
        let tokens = coordinator.parsedDocument(for: string).codeTokens
        guard let token = tokens.first(where: { NSIntersectionRange(range, $0.range) == range }) else { return nil }
        let source = string as NSString
        if token.kind == .frontMatter {
            return MarkdownLiteralSelection(kind: .metadata, text: source.substring(with: range))
        }
        let part = NSIntersectionRange(range, token.contentRange)
        guard part.length > 0 else { return nil }
        var result = source.substring(with: part)
        if token.kind == .codeBlock, NSMaxRange(range) > NSMaxRange(part), result.last?.isNewline == true {
            result.removeLast()
        }
        return MarkdownLiteralSelection(kind: token.kind == .codeBlock ? .code : .inline, text: result)
    }
}
