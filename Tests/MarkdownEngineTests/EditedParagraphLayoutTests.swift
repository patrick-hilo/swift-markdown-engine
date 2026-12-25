import Foundation
import Testing
@testable import MarkdownEngine

@MainActor
@Suite("Layout after a local edit")
struct EditedParagraphLayoutTests {
    @Test func coversTheFullAffectedSpanAtAnyOffset() {
        let local = [NSRange(location: 400_015, length: 10), NSRange(location: 400_000, length: 15)]
        #expect(TextStylingService.localLayoutRange(local) == NSRange(location: 400_000, length: 25))
        #expect(TextStylingService.localLayoutRange([NSRange(location: 300, length: 11_999)]) ==
            NSRange(location: 300, length: 11_999))
    }

    @Test func distantCaretRegionsPreserveOverlapsAndNeverSplitABlock() {
        let start = NSRange(location: 12, length: 10)
        let tail = NSRange(location: 80_014, length: 10)
        let tailBlock = NSRange(location: 80_000, length: 80)
        let cluster = [tail, start, tailBlock, tail]
        #expect(TextStylingService.selectionStyleRegions(cluster) == [[start], [tail, tailBlock, tail]])
        let span = [start, tail, NSRange(location: 12, length: 80_010)]
        #expect(TextStylingService.selectionStyleRegions(span) == [span])
        let near = [tailBlock, tail]
        #expect(TextStylingService.selectionStyleRegions(near) == [near])
    }

    @Test func keepsAnchorWalkForDistantOrUnboundedChanges() {
        #expect(TextStylingService.localLayoutRange([]) == nil)
        #expect(TextStylingService.localLayoutRange([NSRange(location: 500, length: 12_000)]) == nil)
        let far = [NSRange(location: 0, length: 1), NSRange(location: 999_999, length: 1)]
        #expect(TextStylingService.localLayoutRange(far) == nil)
    }
}
