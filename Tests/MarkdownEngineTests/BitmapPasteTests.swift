import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Bitmap-only paste")
@MainActor
struct BitmapPasteTests {
    @Test func preferPNGWithoutRequestingAConversion() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        board.setData(Data([0]), forType: .tiff)
        #expect(NativeTextView.bitmapType(in: board) == .tiff)
        board.setData(Data([1]), forType: .png)
        #expect(NativeTextView.bitmapType(in: board) == .png)
    }

    @Test func aPreviewDoesNotOverrideTextLinksFilesOrPrivateSource() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        for kind in [NSPasteboard.PasteboardType.string, .html, .rtf, .rtfd, .pdf, .URL, .fileURL,
                     MarkdownPasteboardWriter.markdownType] {
            board.clearContents()
            board.setData(Data([1]), forType: .png)
            board.setData(Data([2]), forType: kind)
            #expect(NativeTextView.bitmapType(in: board) == nil)
        }
    }
}
