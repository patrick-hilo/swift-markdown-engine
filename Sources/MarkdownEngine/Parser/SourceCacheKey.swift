/// Swift String keys merge canonical equivalents, even if a cached UTF-16
/// offset would split the next character in the other spelling.
struct SourceCacheKey: Hashable {
    private let text: String

    init(_ text: String) {
        var native = text
        native.makeContiguousUTF8()
        self.text = native
    }

    static func == (left: Self, right: Self) -> Bool {
        left.text.utf8.elementsEqual(right.text.utf8)
    }

    func hash(into hasher: inout Hasher) {
        var value = text
        value.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }
}
