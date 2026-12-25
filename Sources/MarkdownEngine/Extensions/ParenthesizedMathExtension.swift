import AppKit

/// Opt in to TeX's \(…\) inline delimiters. They are recognized during
/// backslash scanning so an ordinary Markdown escape retains its meaning
/// unless a complete, math-like pair exists. The node uses the same
/// renderer and source reveal as $…$.
public struct ParenthesizedMathExtension: MarkdownExtension {
    public init() {}
    public let id = "markdown-engine.parenthesizedTeX"
    public var inline: InlineSyntax? { InlineSyntax(open: #"\("#, close: #"\)"#, parsesContent: false) }
    public func contentAttributes(theme: MarkdownEditorTheme) -> [NSAttributedString.Key: Any] { [:] }
    public func html(childrenHTML: String) -> String { #"\("# + childrenHTML + #"\)"# }
}
