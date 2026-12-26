import AppKit

/// Only the editor host can choose the folder or open a second document.
/// TextKit never sees an external URL for a relative Markdown path.
public struct MarkdownDocumentLink: Equatable, Sendable {
    public let components: [String]
    /// Keep the encoded fragment for locationOfHeading, which decodes it once.
    public let fragment: String?

    private static let separators = CharacterSet(charactersIn: "/\\:")

    private static func isPrintable(_ text: String) -> Bool {
        !text.unicodeScalars.contains {
            $0.properties.generalCategory == .control || CharacterSet.newlines.contains($0)
        }
    }

    public init?(_ address: String) {
        let parts = address.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        guard let path = parts.first, !path.isEmpty, !path.contains("?"), !path.hasPrefix("/") else { return nil }
        let raw = path.split(separator: "/", omittingEmptySubsequences: false)
        guard let last = raw.last, let name = last.removingPercentEncoding,
              ["md", "markdown"].contains((name as NSString).pathExtension.lowercased()) else { return nil }
        var result: [String] = []
        for part in raw {
            guard !part.isEmpty, let item = part.removingPercentEncoding,
                  item.rangeOfCharacter(from: Self.separators) == nil,
                  item.unicodeScalars.first != "~", Self.isPrintable(item) else { return nil }
            if item != "." { result.append(item) }
        }
        components = result
        if parts.count == 2, !parts[1].isEmpty {
            guard let decoded = parts[1].removingPercentEncoding,
                  Self.isPrintable(decoded) else { return nil }
            fragment = String(parts[1])
        } else {
            fragment = nil
        }
    }
}

@MainActor public protocol MarkdownDocumentLinkHost: AnyObject {
    func openMarkdownDocument(_ link: MarkdownDocumentLink, from view: NSTextView) -> Bool
}

extension NSAttributedString.Key {
    static let markdownDocumentAddress = NSAttributedString.Key("MarkdownEngine.documentAddress")
}

enum EditorLinkDestination {
    case standard(URL)
    case document(String)

    init?(_ address: String) {
        if let url = ReferenceLinks.openableURL(address) {
            self = .standard(url)
        } else if MarkdownDocumentLink(address) != nil {
            self = .document(address)
        } else {
            return nil
        }
    }
}
