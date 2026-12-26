import AppKit

/// Only the editor host can choose the folder or open a second document.
/// TextKit never sees an external URL for a relative Markdown path.
public struct MarkdownDocumentLink: Equatable, Sendable {
    public let components: [String]
    /// Keep the encoded fragment for locationOfHeading, which decodes it once.
    public let fragment: String?

    private static func decoded(_ part: Substring) -> String? {
        let needsDecoding = part.utf8.contains(UInt8(ascii: "%"))
        guard let value = needsDecoding ? part.removingPercentEncoding : String(part) else { return nil }
        // C0 and C1 control codes and Unicode line/paragraph separators.
        guard !value.unicodeScalars.contains(where: {
            switch $0.value {
            case 0...31, 127...159, 0x2028, 0x2029: return true
            default: return false
            }
        }) else { return nil }
        return value
    }

    public init?(_ address: String) {
        // Use ASCII delimiters in UTF-8. A following combining mark can
        // change a Character boundary but cannot change a URI delimiter.
        let split = address.utf8.firstIndex(of: UInt8(ascii: "#")) ?? address.endIndex
        let path = address[..<split]
        guard !path.isEmpty, !path.utf8.contains(UInt8(ascii: "?")) else { return nil }
        var result: [String] = []
        var start = path.startIndex
        while start < path.endIndex {
            let end = path.utf8[start...].firstIndex(of: UInt8(ascii: "/")) ?? path.endIndex
            let part = path[start..<end]
            guard !part.isEmpty, let item = Self.decoded(part), item.utf8.first != UInt8(ascii: "~"),
                  !item.utf8.contains(where: {
                      $0 == UInt8(ascii: "/") || $0 == UInt8(ascii: "\\") || $0 == UInt8(ascii: ":")
                  }) else { return nil }
            if item != "." { result.append(item) }
            if end == path.endIndex {
                guard item != "." else { return nil }
                break
            }
            start = path.utf8.index(after: end)
            guard start < path.endIndex else { return nil }
        }
        guard let name = result.last, let dot = name.lastIndex(of: ".") else { return nil }
        // Keep Foundation's treatment of hidden names such as ".md" and "..md".
        let ext = name.first == "." ? (name as NSString).pathExtension : String(name[dot...].dropFirst())
        switch ext.lowercased() {
        case "md", "markdown": break
        default: return nil
        }
        components = result
        if split < address.endIndex {
            let tail = address[address.utf8.index(after: split)...]
            guard Self.decoded(tail) != nil else { return nil }
            fragment = tail.isEmpty ? nil : String(tail)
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
