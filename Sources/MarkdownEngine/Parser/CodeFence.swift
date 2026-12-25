import Foundation

/// A fence starts after zero to three spaces. Only a matching marker run
/// with no info string can close it. Indentation remains part of the source.
struct CodeFence {
    let marker: UInt8
    let count: Int
    let width: Int
    let info: String

    init?(_ line: String) {
        let bytes = line.utf8
        var position = bytes.startIndex
        var indent = 0
        while position != bytes.endIndex, bytes[position] == 32 {
            indent += 1
            if indent > 3 { return nil }
            position = bytes.index(after: position)
        }
        guard position != bytes.endIndex else { return nil }
        let marker = bytes[position]
        guard marker == 96 || marker == 126 else { return nil }
        var count = 0
        while position != bytes.endIndex, bytes[position] == marker {
            count += 1
            position = bytes.index(after: position)
        }
        guard count >= 3 else { return nil }
        let tail = bytes[position...]
        guard marker != 96 || !tail.contains(96) else { return nil }
        self.marker = marker
        self.count = count
        self.width = indent + count
        self.info = String(decoding: tail, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func closes(_ opener: CodeFence) -> Bool {
        marker == opener.marker && count >= opener.count && info.isEmpty
    }
}
