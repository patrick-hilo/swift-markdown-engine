import AppKit

/// Only prose with emphasis is handled here. Code editors also put styled,
/// monospaced text on the pasteboard. Keep their whitespace and plain text.
enum RTFToMarkdownConverter {
    static func markdown(from data: Data) -> String? {
        guard data.count <= 512 * 1024, data.starts(with: #"{\rtf"#.utf8),
              let text = try? NSAttributedString(data: data, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                                 documentAttributes: nil),
              text.length > 0, text.length <= 64 * 1024, !text.string.contains("\u{fffc}") else { return nil }
        let source = text.string as NSString
        var result = ""
        var styled = false
        var unsupported = false
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, stop in
            let font = value as? NSFont
            guard font?.isFixedPitch != true else {
                unsupported = true
                stop.pointee = true
                return
            }
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let markers = (traits.contains(.bold) ? "**" : "") + (traits.contains(.italic) ? "*" : "")
            let run = source.substring(with: range)
            let trimmed = run.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !markers.isEmpty, !trimmed.isEmpty, let body = run.range(of: trimmed) else {
                result += HTMLToMarkdownConverter.escapeMarkdown(run)
                return
            }
            styled = true
            result += run[..<body.lowerBound] + markers + HTMLToMarkdownConverter.escapeMarkdown(trimmed)
            result += markers + run[body.upperBound...]
        }
        guard !unsupported, styled else { return nil }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
