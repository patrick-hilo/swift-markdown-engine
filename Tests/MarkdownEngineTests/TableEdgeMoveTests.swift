import AppKit
import Testing
@testable import MarkdownEngine

@Suite("Moving a row or column at a rendered table edge", .serialized)
@MainActor
struct TableEdgeMoveTests {
    typealias Harness = TableCellEditorTests.Harness
    let events = TableTextInteractionTests()
    let text = "Before.\n\n|A|B|C|\n|---|---|---|\n|1|red|X|\n|2|green|Y|\n|3|blue|Z|\n\nAfter."

    final class Host: NSWindowController, MarkdownTableActions {
        var accepts = true
        var moves: [String] = []
        func tableMenu(for target: TableCommandTarget, in view: NSTextView) -> NSMenu? {
            guard accepts else { return nil }
            let menu = NSMenu(title: "Table")
            menu.addItem(withTitle: "Cell \(target.row) / \(target.column)", action: nil, keyEquivalent: "")
            return menu
        }

        func beginTableMove(from target: TableCommandTarget, axis: TableMoveAxis,
                            in view: NSTextView) -> (@MainActor (Int) -> Void)? {
            guard accepts else { return nil }
            let start = axis == .column ? "column \(target.column)" : "row \(target.row)"
            return { [weak self] index in self?.moves.append("\(start) to \(index)") }
        }
    }

    private func drag(_ h: Harness, _ start: CGPoint, _ end: CGPoint, beforeUp: () throws -> Void = {}) throws {
        h.view.mouseDown(with: try events.event(.leftMouseDown, point: start, h: h))
        h.view.mouseDragged(with: try events.event(.leftMouseDragged, point: end, h: h))
        try beforeUp()
        h.view.mouseUp(with: try events.event(.leftMouseUp, point: end, h: h))
    }

    @Test func onlyEdgesMoveAndTheHostOwnsTheEdit() throws {
        let h = try Harness(text)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let t = try #require(h.view.renderedTable(at: h.tableStart))
        let top = try #require(t.cell(row: 0, column: 0)).rect
        let first = try #require(t.cell(row: 1, column: 0)).rect
        let last = try #require(t.cell(row: 3, column: 2)).rect
        try drag(h, CGPoint(x: t.viewport.minX + 2, y: first.midY), CGPoint(x: first.minX + 2, y: last.midY)) {
            #expect(host.moves.isEmpty)
            #expect(h.view.string == text)
            #expect(h.view.tableDragTimer != nil)
        }
        #expect(host.moves == ["row 1 to 3"])
        try drag(h, CGPoint(x: last.midX, y: t.viewport.minY + 2), CGPoint(x: top.midX, y: top.midY))
        #expect(host.moves == ["row 1 to 3", "column 2 to 0"])
        #expect(h.view.tableDragTimer == nil)
        #expect(h.view.string == text)
        #expect(h.view.undoManager?.canUndo == false)
        let start = try events.point(t, row: 1, column: 0)
        let end = try events.point(t, row: 1, column: 1, end: true)
        try drag(h, start, end)
        #expect(h.view.validTableSelection() != nil)
        #expect(host.moves.count == 2)
    }

    @Test func escapeFocusAndRejectedTargetsNeverMoveData() throws {
        let h = try Harness(text)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let table = try #require(h.view.renderedTable(at: h.tableStart))
        let first = try #require(table.cell(row: 1, column: 0)).rect
        let last = try #require(table.cell(row: 3, column: 0)).rect
        let start = CGPoint(x: table.viewport.minX + 2, y: first.midY)
        let end = CGPoint(x: start.x, y: last.midY)
        try drag(h, start, end) {
            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: h.window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            h.view.keyDown(with: escape)
            #expect(h.view.tableDragTimer == nil)
        }
        try drag(h, start, end) {
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: h.window)
            #expect(h.view.tableDragTimer == nil)
        }
        try drag(h, start, CGPoint(x: start.x, y: first.midY + 6))
        try drag(h, start, CGPoint(x: table.viewport.maxX + 90, y: end.y))
        host.accepts = false
        try drag(h, start, end)
        #expect(host.moves.isEmpty)
        #expect(h.view.string == text)
        #expect(h.view.tableDragTimer == nil)
    }

    @Test func rightClickTargetsTheClickedCellWhilePlainClickStillEditsIt() throws {
        let h = try Harness(text)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let table = try #require(h.view.renderedTable(at: h.tableStart))
        let rect = try #require(table.cell(row: 2, column: 0)).rect
        let point = CGPoint(x: table.viewport.minX + 2, y: rect.midY)
        let menu = try #require(h.view.menu(for: events.event(.rightMouseDown, point: point, h: h)))
        #expect(menu.item(withTitle: "Cell 2 / 0") != nil)
        #expect(h.view.tableCellEditor == nil)
        h.view.mouseDown(with: try events.event(.leftMouseDown, point: point, h: h))
        h.view.mouseUp(with: try events.event(.leftMouseUp, point: point, h: h))
        let editor = try #require(h.view.tableCellEditor)
        #expect(editor.string == "2")
        #expect(host.moves.isEmpty)
    }

    @Test(arguments: [TableMoveAxis.row, .column])
    func autoScrollFollowsOnlyTheActiveAxisAndReleasesTheOverlay(_ axis: TableMoveAxis) throws {
        let header = (0..<20).map { "column\($0)" }.joined(separator: "|")
        let row = (0..<20).map { "value\($0)" }.joined(separator: "|")
        let source = "Intro\n\n|\(header)|\n|\(String(repeating: "---|", count: 20))\n" + String(repeating: "|\(row)|\n", count: 50) + "\nTail"
        let h = try Harness(source)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let t = try #require(h.view.renderedTable(at: h.tableStart))
        h.view.baseContentHeight = t.viewport.maxY + 100
        h.view.applyManagedFrameSize(width: 1000)
        let first = try #require(t.cell(row: 1, column: 0)).rect
        let start = axis == .row ? CGPoint(x: t.viewport.minX + 2, y: first.midY)
                                 : CGPoint(x: first.midX, y: t.viewport.minY + 2)
        let end = CGPoint(x: t.viewport.maxX + 2, y: h.view.visibleRect.maxY - 2)
        let back = CGPoint(x: t.viewport.minX + 2,
                           y: axis == .row ? h.view.visibleRect.minY + 2 : t.viewport.minY + 2)
        let initialY = h.view.visibleRect.minY
        h.view.mouseDown(with: try events.event(.leftMouseDown, point: start, h: h))
        let held = try events.event(.leftMouseDragged, point: end, h: h)
        let reverse = try events.event(.leftMouseDragged, point: back, h: h)
        h.view.mouseDragged(with: held)
        let preview = try #require(h.view.tableEdgeMove?.preview)
        #expect(preview.superview === h.view)
        #expect(preview.hitTest(start) == nil)
        #expect(preview.marker != nil)
        for _ in 0..<8 { h.view.performTableDragTick() }
        let firstScroll = try #require(h.view.renderedTable(at: h.tableStart))
        let afterY = h.view.visibleRect.minY
        #expect((firstScroll.offset > t.offset) == (axis == .column))
        #expect((afterY > initialY) == (axis == .row))
        #expect(preview.frame == firstScroll.viewport.intersection(h.view.visibleRect))
        let outside = CGPoint(x: t.viewport.minX - 100, y: h.view.visibleRect.maxY)
        h.view.mouseDragged(with: try events.event(.leftMouseDragged, point: outside, h: h))
        #expect(preview.marker == nil)
        for _ in 0..<4 { h.view.performTableDragTick() }
        #expect(h.view.visibleRect.minY == afterY)
        #expect(h.view.renderedTable(at: h.tableStart)?.offset == firstScroll.offset)
        h.view.mouseDragged(with: reverse)
        for _ in 0..<4 { h.view.performTableDragTick() }
        let backScroll = try #require(h.view.renderedTable(at: h.tableStart))
        #expect((backScroll.offset < firstScroll.offset) == (axis == .column))
        #expect((h.view.visibleRect.minY < afterY) == (axis == .row))
        h.view.mouseDragged(with: held)
        #expect(host.moves.isEmpty)
        h.view.mouseUp(with: held)
        #expect(host.moves.count == 1)
        #expect(preview.superview == nil)
        #expect(h.view.tableEdgeMove == nil)
        #expect(h.view.tableDragTimer == nil)
        #expect(h.view.string == source)
    }

    @Test func aChangedSourceOrReadOnlyStateInvalidatesTheDrop() throws {
        for changeSource in [true, false] {
            let h = try Harness(text)
            let host = Host(window: h.window)
            defer { h.close(); host.window = nil }
            let t = try #require(h.view.renderedTable(at: h.tableStart))
            let first = try #require(t.cell(row: 1, column: 0)).rect
            let last = try #require(t.cell(row: 3, column: 0)).rect
            try drag(h, CGPoint(x: t.viewport.minX + 2, y: first.midY), CGPoint(x: first.minX + 2, y: last.midY)) {
                if changeSource {
                    let range = (h.view.string as NSString).range(of: "red")
                    h.view.textStorage?.replaceCharacters(in: range, with: "RED")
                } else { h.view.isEditable = false }
            }
            #expect(host.moves.isEmpty)
            #expect(h.view.tableEdgeMove == nil)
            #expect(h.view.tableDragTimer == nil)
        }
    }

    @Test func hoverFollowsThePaddingWhileAnOpenCellKeepsItsTextCommands() throws {
        let h = try Harness(text)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let t = try #require(h.view.renderedTable(at: h.tableStart))
        let top = try #require(t.cell(row: 0, column: 0)).rect
        let first = try #require(t.cell(row: 1, column: 0)).rect
        let leftEdge = CGPoint(x: t.viewport.minX + 2, y: first.midY)
        let topEdge = CGPoint(x: top.midX, y: t.viewport.minY + 2)
        let center = CGPoint(x: top.midX, y: top.midY)
        let leftEvent = try events.event(.mouseMoved, point: leftEdge, h: h)
        #expect(h.view.isOverTableEdge(leftEvent))
        #expect(h.view.isOverTableEdge(try events.event(.mouseMoved, point: topEdge, h: h)))
        #expect(!h.view.isOverTableEdge(try events.event(.mouseMoved, point: center, h: h)))
        let editor = try h.begin(row: 0, column: 0)
        let frame = try #require(editor.enclosingScrollView?.frame)
        #expect(!frame.contains(topEdge))
        #expect(!frame.contains(leftEdge))
        let menu = try #require(editor.menu(for: events.event(.rightMouseDown, point: center, h: h)))
        #expect(menu.item(withTitle: "Table")?.submenu?.item(withTitle: "Cell 0 / 0") != nil)
        #expect(menu.items.contains { $0.action == #selector(NSText.copy(_:)) })
        editor.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0), replacementRange: editor.selectedRange())
        #expect(h.view.menuForTableCell(editor.cell) == nil)
        editor.unmarkText()
    }

    @Test func holdingAtBottomCannotScrollBeyondTheLastTableRow() throws {
        let source = "Start\n\n|A|B|\n|---|---|\n" + String(repeating: "| A | 17 |\n", count: 40)
            + "\n" + String(repeating: "Unrelated paragraph.\n\n", count: 120)
        let h = try Harness(source)
        let host = Host(window: h.window)
        defer { h.close(); host.window = nil }
        let table = try #require(h.view.renderedTable(at: h.tableStart))
        h.view.baseContentHeight = table.viewport.maxY + 3200
        h.view.applyManagedFrameSize(width: 1000)
        let first = try #require(table.cell(row: 1, column: 0)).rect
        let start = CGPoint(x: table.viewport.minX + 2, y: first.midY)
        let bottom = CGPoint(x: first.midX, y: h.view.visibleRect.maxY - 2)
        h.view.mouseDown(with: try events.event(.leftMouseDown, point: start, h: h))
        let drag = try events.event(.leftMouseDragged, point: bottom, h: h)
        let up = try events.event(.leftMouseUp, point: bottom, h: h)
        h.view.mouseDragged(with: drag)
        for _ in 0..<120 { h.view.performTableDragTick() }
        #expect(abs(table.viewport.maxY - h.view.visibleRect.maxY) < 1)
        h.view.mouseUp(with: up)
        #expect(host.moves == ["row 1 to 40"])
        #expect(h.view.tableDragTimer == nil)
    }
}
