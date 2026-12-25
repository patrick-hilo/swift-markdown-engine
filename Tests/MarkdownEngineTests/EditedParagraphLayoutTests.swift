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

    @Test func keepsAnchorWalkForDistantOrUnboundedChanges() {
        #expect(TextStylingService.localLayoutRange([]) == nil)
        #expect(TextStylingService.localLayoutRange([NSRange(location: 500, length: 12_000)]) == nil)
        let far = [NSRange(location: 0, length: 1), NSRange(location: 999_999, length: 1)]
        #expect(TextStylingService.localLayoutRange(far) == nil)
    }
}
