import AppKit

/// A link under the caret or containing the exact selection. All ranges
/// refer to the displayed UTF-16 string. Reference offsets are resolved on
/// demand so an earlier edit cannot silently redirect the command.
public struct MarkdownLinkSelection: Equatable, Sendable {
    /// The entire link including its delimiters.
    public let range: NSRange
    /// The address without the optional title. Nil for a missing definition.
    public let address: String?
    /// A URL for explicit web, email or heading navigation. Relative paths stay local.
    public var openableURL: URL? { address.flatMap(ReferenceLinks.openableURL) }
    /// A direct destination, excluding wrappers and any title.
    public let inlineAddress: NSRange?
    /// The explicit or implied reference label, if this is a reference.
    public let reference: String?

    static func resolve(_ token: MarkdownToken, in text: NSString, definitions: ReferenceLinks) -> Self? {
        let span = token.range
        guard token.kind == .link, span.location >= 0, span.upperBound <= text.length else { return nil }
        let markers = token.markerRanges
        if markers.count == 2, text.character(at: span.location) == 60 {
            return Self(range: span, address: text.substring(with: token.contentRange),
                        inlineAddress: token.contentRange, reference: nil)
        }
        guard markers.count == 4, markers[2].upperBound <= markers[3].location,
              markers[3].upperBound <= span.upperBound else { return nil }
        let start = markers[2].upperBound
        let target = NSRange(location: start, length: markers[3].location - start)
        if ReferenceLinks.isReference(markers, in: text) {
            let label = target.length == 0 ? token.contentRange : target
            return Self(range: span, address: definitions.lookup(label, in: text),
                        inlineAddress: nil, reference: text.substring(with: label))
        }
        let raw = text.substring(with: target)
        guard let address = ReferenceLinks.address(raw) else { return nil }
        let relative = NSRange(address.startIndex..<address.endIndex, in: raw)
        return Self(range: span, address: String(address),
                    inlineAddress: NSRange(location: start + relative.location, length: relative.length), reference: nil)
    }
}

/// Read the parsed selection without relying on currently hidden syntax.
@MainActor public protocol MarkdownLinkCommandAccess: AnyObject {
    /// A direct link, reference or detected web address. Nil for ambiguous input.
    var selectedMarkdownLink: MarkdownLinkSelection? { get }
    /// Whether the editor is in normal Markdown text, outside another link.
    var canInsertLinkReference: Bool { get }
    /// Locate the first definition's address in the current document.
    func definitionAddress(for label: String) -> NSRange?
    /// Resolve a fragment, including duplicate-heading suffixes, on demand.
    func locationOfHeading(fragment: String) -> Int?
}

extension NativeTextView: MarkdownLinkCommandAccess {
    private func linkContext(at selection: NSRange) -> (MarkdownLinkSelection?, Bool) {
        guard configuration.resolvesReferenceLinks, let coordinator = commandCoordinator else { return (nil, false) }
        let source = string, text = source as NSString
        guard selection.location >= 0, selection.location <= text.length, selection.length >= 0,
              selection.length <= text.length - selection.location else { return (nil, false) }
        let parsed = coordinator.parsedDocument(for: source)
        if let index = Block.containing(selection.location, in: parsed.blocks),
           parsed.blocks[index].kind == .table { return (nil, false) }
        let active = coordinator.activeTokenIndices(parsed: parsed, selection: selection, in: text, suppressed: false)
        var candidate: MarkdownToken?
        for i in active {
            let token = parsed.tokens[i]
            let contains = token.range.location <= selection.location && token.range.upperBound >= selection.upperBound
            guard contains || NSIntersectionRange(token.range, selection).length > 0 else { continue }
            switch token.kind {
            case .link:
                guard contains else { return (nil, false) }
                // At the seam of adjacent links prefer the one beginning here.
                if candidate == nil || token.range.location == selection.location { candidate = token }
            case .frontMatter, .codeBlock, .inlineCode, .imageEmbed, .imageLink, .wikiLink,
                 .inlineLatex, .blockLatex, .extensionBlock, .table:
                return (nil, false)
            default: break
            }
        }
        if let candidate {
            return (MarkdownLinkSelection.resolve(candidate, in: text, definitions: parsed.classified.references), false)
        }

        // Plain addresses have no delimiters. Honor only URL-valued links:
        // a wiki identifier is private metadata, never a copyable web target.
        if let storage = textStorage, storage.length > 0 {
            // AppKit places a caret after the final glyph. Check its left
            // neighbour only for a caret, preferring the link on the right.
            let right = selection.location
            for offset in [right, right - 1] {
                guard offset >= 0, offset < storage.length, selection.length == 0 || offset == right,
                      storage.attribute(.link, at: offset, effectiveRange: nil) is URL else { continue }
                var found = NSRange()
                if let url = storage.attribute(.link, at: offset, longestEffectiveRange: &found,
                        in: NSRange(location: 0, length: storage.length)) as? URL,
                   found.location <= right, selection.upperBound <= found.upperBound {
                    return (MarkdownLinkSelection(range: found, address: url.relativeString,
                            inlineAddress: found, reference: nil), false)
                }
            }
        }
        // Active styling normally follows only the leading edge. A plain
        // label must not cut through a later code span either.
        if selection.length > 0 && MarkdownDetection.isInsideCodeBlock(
            range: selection, codeTokens: parsed.codeTokens
        ) { return (nil, false) }
        return (nil, true)
    }

    /// A laid-out line can outlive a change to the link or its definition.
    /// Check the current token on command-click without moving the caret.
    func documentLink(at point: CGPoint, matching displayed: String) -> MarkdownDocumentLink? {
        let insertion = NSRange(location: characterIndexForInsertion(at: point), length: 0)
        guard let address = linkContext(at: insertion).0?.address,
              address.utf8.elementsEqual(displayed.utf8) else { return nil }
        return MarkdownDocumentLink(address)
    }

    /// The selected link, even while the text system reveals its source.
    public var selectedMarkdownLink: MarkdownLinkSelection? { linkContext(at: selectedRange()).0 }

    /// Editing must not wrap a code sample or an existing link.
    public var canInsertLinkReference: Bool { isEditable && linkContext(at: selectedRange()).1 }

    /// Lookup uses the current block offsets and the parser's first-definition rule.
    public func definitionAddress(for label: String) -> NSRange? {
        guard configuration.resolvesReferenceLinks, let coordinator = commandCoordinator else { return nil }
        let source = string, parsed = coordinator.parsedDocument(for: source)
        return ReferenceLinks.destinationRange(for: label, in: source as NSString, blocks: parsed.blocks)
    }

    /// Use exactly the same heading identifiers as link clicks and HTML export.
    public func locationOfHeading(fragment: String) -> Int? {
        guard configuration.resolvesReferenceLinks, let coordinator = commandCoordinator else { return nil }
        let source = string, parsed = coordinator.parsedDocument(for: source)
        return HeadingIdentifiers.target(fragment.removingPercentEncoding ?? fragment, in: source as NSString,
                                         tokens: parsed.tokens, registry: coordinator.cachedExtensionRegistry)
    }
}
