import Foundation

/// Only a preflight: the parser still decides whether the occurrence is
/// escaped or in code. Matching two ASCII units needs no normalization.
enum BracketMarker: UInt8 {
    case wiki = 91       // [[
    case footnote = 94   // [^

    func occurs(in text: String) -> Bool {
        if let result = text.utf8.withContiguousStorageIfAvailable({ bytes -> Bool in
            guard var cursor = bytes.baseAddress else { return false }
            let end = cursor.advanced(by: bytes.count)
            while end - cursor > 1 {
                guard let hit = memchr(cursor, 91, end - cursor - 1) else { break }
                cursor = UnsafePointer(hit.assumingMemoryBound(to: UInt8.self)).advanced(by: 1)
                if cursor.pointee == rawValue { return true }
            }
            return false
        }) { return result }

        // TextKit's backing NSString is often non-contiguous. Keep the
        // previous opening bracket across buffers, even inside "[[[".
        let source = text as NSString
        let length = source.length
        guard length > 1 else { return false }
        let size = min(length, 4096)
        return withUnsafeTemporaryAllocation(of: unichar.self, capacity: size) { buffer in
            var previousWasBracket = false, offset = 0
            let second = unichar(rawValue)
            while offset < length {
                let count = min(size, length - offset)
                source.getCharacters(buffer.baseAddress!, range: NSRange(location: offset, length: count))
                for i in 0..<count {
                    if previousWasBracket, buffer[i] == second { return true }
                    previousWasBracket = buffer[i] == 91
                }
                offset += count
            }
            return false
        }
    }
}
