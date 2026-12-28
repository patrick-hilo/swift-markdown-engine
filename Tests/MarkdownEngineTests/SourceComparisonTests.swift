import AppKit
import Testing
@testable import MarkdownEngine

@MainActor
struct SourceComparisonTests {
    private func verify(_ a: String, _ b: String) {
        let sameBytes = a.utf8.elementsEqual(b.utf8)
        let forward = NativeTextViewCoordinator.sameSource(a, b)
        let reverse = NativeTextViewCoordinator.sameSource(b, a)
        #expect(forward == sameBytes)
        #expect(reverse == sameBytes)
    }

    @Test func changesAtEitherSideOfTheLastChunk() throws {
        for modern in [false, true] {
            let view = NSTextView(usingTextLayoutManager: modern)
            let storage = try #require(view.textStorage)
            let chunk = 4096
            for n in [chunk - 1, chunk, chunk + 1, 2 * chunk - 1, 2 * chunk, 2 * chunk + 1, 4 * chunk + 23] {
                let text = String(repeating: "a", count: n)
                storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
                let before = view.string
                verify(before, before)
                verify(before, text)
                verify(before, text + "b")
                let spots = [0, chunk - 1, chunk, n - chunk - 1, n - chunk, n - 1]
                for i in Set(spots).sorted() where i >= 0 && i < n {
                    let range = NSRange(location: i, length: 1)
                    storage.replaceCharacters(in: range, with: "z")
                    let after = view.string
                    #expect(!after.utf8.elementsEqual(before.utf8))
                    verify(before, after)
                    verify(text, after)
                    storage.replaceCharacters(in: range, with: "a")
                    verify(before, view.string)
                }
            }
        }
    }

    @Test func inaccurateAndOutOfBoundsEditLocationsOnlyChangeTheReadOrder() throws {
        for modern in [false, true] {
            let view = NSTextView(usingTextLayoutManager: modern)
            let storage = try #require(view.textStorage)
            let text = String(repeating: "a", count: 12_321)
            storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
            let before = view.string
            for i in [0, 4096, 4097, 6145, 8192, 8193, 12_320] {
                let range = NSRange(location: i, length: 1)
                storage.replaceCharacters(in: range, with: "z")
                let after = view.string
                #expect(!after.utf8.elementsEqual(before.utf8))
                storage.replaceCharacters(in: range, with: "a")
                let same = view.string
                for hint in [Int.min, -1, 0, i, 6145, 12_320, 12_321, NSNotFound] {
                    let forward = NativeTextViewCoordinator.sameSource(before, after, near: hint)
                    let reverse = NativeTextViewCoordinator.sameSource(after, text, near: hint)
                    let restored = NativeTextViewCoordinator.sameSource(before, same, near: hint)
                    #expect(!forward)
                    #expect(!reverse)
                    #expect(restored)
                }
            }
        }
    }

    @Test func compareLiteralSpellingAndSurrogatePairsAcrossChunks() throws {
        for modern in [false, true] {
            let view = NSTextView(usingTextLayoutManager: modern)
            let storage = try #require(view.textStorage)
            func snapshot(_ text: String) -> String {
                storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
                return view.string
            }
            let start = String(repeating: "x", count: 8191)
            let end = String(repeating: "ä", count: 4095)
            for (a, b) in [("🙂", "🙃"), ("🙂", "🙂"), ("K", "\u{212A}"),
                           ("a\u{315}\u{300}", "a\u{300}\u{315}"), ("a\u{0}c", "a\u{0}z")] {
                let before = snapshot(start + a + end)
                let after = snapshot(start + b + end)
                verify(before, after)
                verify(start + a + end, after)
            }
        }
    }
}
