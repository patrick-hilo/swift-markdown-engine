import AppKit

/// The image under the editor caret. Resolution relative to the document
/// and access to local files belong to the embedding app.
public struct MarkdownImageSelection: Equatable, Sendable {
    public let range: NSRange
    public let destination: String
}

@MainActor public protocol MarkdownImageCommandAccess: AnyObject {
    var selectedMarkdownImage: MarkdownImageSelection? { get }
    func markdownImage(in selection: NSRange) -> MarkdownImageSelection?
    var onImageContextMenu: (@MainActor (NSMenu, NSTextView, MarkdownImageSelection) -> Void)? { get set }
}

extension NativeTextView: MarkdownImageCommandAccess {
    public var selectedMarkdownImage: MarkdownImageSelection? {
        guard selectedRanges.count == 1 else { return nil }
        return markdownImage(in: selectedRange())
    }

    func renderedMarkdownImage(at point: CGPoint) -> MarkdownImageSelection? {
        let offset = textContainerOrigin
        let local = CGPoint(x: point.x - offset.x, y: point.y - offset.y)
        guard !configuration.rawSourceMode, visibleRect.contains(point),
              let fragment = textLayoutManager?.textLayoutFragment(for: local) as? MarkdownTextLayoutFragment
        else { return nil }
        let frame = fragment.layoutFragmentFrame
        let origin = CGPoint(x: frame.minX + offset.x, y: frame.minY + offset.y)
        guard let index = fragment.imageAnchor(at: point, origin: origin) else { return nil }
        // A nonempty range excludes the trailing edge of an adjacent token.
        return markdownImage(in: NSRange(location: index, length: 1))
    }

    public func markdownImage(in selection: NSRange) -> MarkdownImageSelection? {
        guard !hasMarkedText(), let coordinator = commandCoordinator else { return nil }
        let source = string, text = source as NSString
        let at = selection.location
        guard at >= 0, at <= text.length, selection.length >= 0, selection.length <= text.length - at else { return nil }
        let parsed = coordinator.parsedDocument(for: source), index = parsed.classified
        // Search only the two neighbours. At a shared boundary prefer
        // the next image, except when the previous image is selected.
        var candidate: MarkdownToken?
        for tokens in [index.imageLink, index.imageEmbed] {
            for (_, token) in MarkdownStyler.scopedSlice(tokens, lo: max(0, at - 1), hi: at + 1) {
                guard token.range.location <= at, selection.upperBound <= token.range.upperBound else { continue }
                if candidate == nil || token.range.location == at { candidate = token }
            }
        }
        guard let token = candidate,
              MarkdownStyler.scopedSlice(index.table, lo: token.range.location, hi: token.range.upperBound).isEmpty,
              !MarkdownDetection.isInsideCodeBlock(range: token.range, codeTokens: parsed.codeTokens)
        else { return nil }
        if token.kind == .imageEmbed {
            guard let reference = ImageEmbedReference(content: text.substring(with: token.contentRange)) else { return nil }
            return MarkdownImageSelection(range: token.range, destination: reference.name)
        }
        guard let address = token.imageAddressRange else { return nil }
        return MarkdownImageSelection(range: token.range, destination: ReferenceLinks.inlineDestination(text.substring(with: address)))
    }
}
