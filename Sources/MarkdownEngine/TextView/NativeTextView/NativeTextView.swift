//
//  NativeTextView.swift
//  MarkdownEngine
//
//  Created by Luca Chen on 18.02.26.
//
//  AppKit `NSTextView` subclass used by the markdown editor. Stored state
//  lives here; behavior is split across `NativeTextView+<Feature>.swift`
//  files in this folder (frame & overscroll, caret workarounds, click remap,
//  paste handling, drag-select boost, task checkbox, spelling policy).
//
//  Bottom-overscroll math lives in `BottomOverscrollPolicy.swift`.
//  Pasteboard image inspection lives in `PasteboardImageReader.swift`.
//

import AppKit
import UniformTypeIdentifiers

final class NativeTextView: NSTextView {
    // AppKit may still own this view after the SwiftUI editor has ended.
    var editorWasDismantled = false
    /// One synchronous didChangeText from a verified task command. Never
    /// infer this from replacement length or arbitrary pasted characters.
    var pendingTaskUpdate: (range: NSRange, selection: NSRange, count: Int)?

    // MARK: Frame & overscroll state
    var baseContentHeight: CGFloat = 0
    var activeBottomOverscroll: CGFloat = 0
    var isApplyingManagedFrameSize = false
    /// Set on switch/resize to force full-layout height measurement until the cascade settles.
    var pendingFullLayoutMeasure = false
    /// True while a staged open lays the document out in the background: the content
    /// height is an estimate, raised to `estimatedContentHeightFloor` (extrapolated
    /// from the part laid out so far) so the scroller and caret reveals can reach text
    /// the background layout has not got to yet. Cleared with the exact measurement.
    var contentHeightIsEstimated = false
    var estimatedContentHeightFloor: CGFloat = 0

    /// A large document can keep an estimated height after all styling is
    /// complete. This flag is independent of the staging lifecycle.
    var usesViewportLayout = false
    /// Offset requested before the tail had a stable height. Stop following
    /// it as soon as the reader moves the clip view or edits the document.
    var stagedRevealAnchor: (offset: Int, origin: CGFloat)?
    var viewportHeightUpdateScheduled = false
    var viewportLength = 0
    var viewportExitLength = NativeTextView.viewportThreshold / 2
    var isRevealingViewport = false
    var lastViewportOrigin: CGFloat = 0
    var pendingViewportSelection: NSRange?
    var tracksEstimatedHeight: Bool { contentHeightIsEstimated || usesViewportLayout }

    /// A scrolling editor uses a top-left origin with literal insets.
    /// Asking AppKit to derive this point when the host changes size calls
    /// ensureLayout for every unstyled paragraph on macOS 27. Use the same
    /// origin until the staged open hands measurement back to AppKit.
    override var textContainerOrigin: NSPoint {
        if tracksEstimatedHeight, configuration.heightBehavior == .scrolls, isFlipped {
            let insets = textContainerInset
            return NSPoint(x: insets.width, y: insets.height)
        }
        return super.textContainerOrigin
    }

    var suppressAutoRevealOnce: Bool = false
    // Set by clickedOnLink during a mouseDown: did the delegate fire (so
    // mouseDown can re-dispatch a click AppKit dropped), and did it navigate
    // (so the pre-click caret is restored — a link click isn't caret placement).
    var linkClickDidFire = false
    var linkClickDidNavigate = false

    // MARK: Configuration
    var configuration: MarkdownEditorConfiguration = .default {
        didSet {
            overscrollPercent = configuration.overscroll.percent
            maxOverscrollPoints = configuration.overscroll.maxPoints
            minOverscrollPoints = configuration.overscroll.minPoints
        }
    }
    var overscrollPercent: CGFloat = MarkdownEditorConfiguration.default.overscroll.percent
    var maxOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.maxPoints
    var minOverscrollPoints: CGFloat = MarkdownEditorConfiguration.default.overscroll.minPoints

    // MARK: Editor wiring
    var onPasteImage: ((NSPasteboard) -> String?)?
    var onImageContextMenu: (@MainActor (NSMenu, NSTextView, MarkdownImageSelection) -> Void)?
    weak var layoutBridge: LayoutBridge?
    var baseFont: NSFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)

    // MARK: Caret-workaround state
    var caretIndicatorObservation: NSKeyValueObservation?
    weak var observedCaretIndicator: NSView?
    var isApplyingCaretShift: Bool = false

    // MARK: Drag-select state
    var dragStartMouseScreenLoc: NSPoint?

    // MARK: Placeholder state
    /// Click-through ghost-text label shown while the document is empty;
    /// managed by `NativeTextView+Placeholder.swift`.
    weak var placeholderView: PlaceholderLabelView?

    // MARK: Cursor exclusion
    /// Embedder-supplied predicate that suppresses the I-beam cursor in edit mode.
    /// Called on every mouse-move with the event location in window coordinates.
    /// Return `true` to show the arrow cursor instead of the edit-mode I-beam.
    var isCursorExcluded: ((CGPoint) -> Bool)?

    var tableTextSelection: TableTextSelection?
    var tablePointer: TablePointer?
    var tableEdgeMove: TableEdgeMove?
    var tableDragTimer: Timer?
    var tableDragWindowPoint: CGPoint?
    /// The host's find matches in this view's string. Prose matches are painted
    /// by the layout fragment, table matches through the rendered cell text.
    var findRanges: [NSRange] = []
    var findCurrent: NSRange?
    var tableCellEditor: TableCellEditor?
    /// Coalesce the cell replacements of a single UndoManager group.
    var tablesRestoredByUndo: RestoredTables?
    /// The accessibility tree of each visible table, keyed by the table's
    /// location, owned here because VoiceOver refers to elements by identity
    /// (see `NativeTextView+TableAccessibility`).
    var tableAccessibilityTables: [Int: TableAccessibilityElement] = [:]

    // MARK: Wide-table scrolling
    /// Horizontal scroll offset per wide table, keyed by source-ID hash.
    ///
    /// The one piece of table state the text view owns: a restyle rebuilds the
    /// layout and its anchor, and the offset has to outlive that so a table the
    /// reader scrolled sideways does not jump back on the next keystroke.
    var tableHorizontalScrollOffsets: [Int: CGFloat] = [:]
    /// Coalesces the table re-measurement a reading-width change needs.
    var pendingTableWidthRestyle = false
    /// A reading-width change arrived during a live resize; the pass runs once
    /// the drag settles.
    var needsTableWidthRestyleAfterResize = false
    /// What the scroll gesture in flight is moving; see `scrollWheel`.
    var wideTableScrollGesture: WideTableScrollGesture?

    /// Appearance the document was last styled under. SwiftUI hosting re-applies the
    /// window's appearance to the view right after it was created, which fires this
    /// callback without any visible change; a full restyle of a large document there
    /// doubled the time to the first frame.
    var lastStyledAppearanceName: NSAppearance.Name?

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        guard effectiveAppearance.name != lastStyledAppearanceName else { return }
        // Forward appearance changes to the embedder's highlighter via its registered notification.
        if let name = configuration.services.syntaxHighlighter.appearanceDidChangeNotification {
            NotificationCenter.default.post(name: name, object: self)
        }
    }

    override func hasMarkedText() -> Bool {
        tableCellEditor?.hasMarkedText() == true || super.hasMarkedText()
    }

    // setMarkedText skips textDidChange, so restyle the marked paragraph to apply markdown attrs.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
        guard hasMarkedText(),
              let coord = delegate as? NativeTextViewCoordinator else { return }
        let marked = markedRange()
        guard marked.location != NSNotFound, marked.length > 0 else { return }
        // The composition mutated the storage without textDidChange, and
        // shouldChangeTextIn's own parse re-cached the PRE-edit string at the
        // current generation — bump so the restyle below reparses instead of
        // serving that stale document (same-length composition updates).
        coord.parseGeneration &+= 1
        // Census bookkeeping never saw this mutation → next census full-scans.
        coord.backtickCensusNeedsRescan = true
        let nsText = self.string as NSString
        let paragraph = nsText.paragraphRange(for: marked)
        coord.restyleParagraphs([paragraph], in: self)
    }

    deinit { caretIndicatorObservation?.invalidate(); tableDragTimer?.invalidate() }
}
