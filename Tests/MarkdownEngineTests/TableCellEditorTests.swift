import AppKit
import SwiftUI
import Testing
@testable import MarkdownEngine

@Suite("Native cell editing", .serialized)
@MainActor
struct TableCellEditorTests {
    @MainActor final class Harness {
        let stack = HeightBehaviorStack(viewport: NSSize(width: 1000, height: 700))
        let coordinator: NativeTextViewCoordinator
        let layoutDelegate = MarkdownLayoutManagerDelegate()
        let bridge: LayoutBridge
        let window: NSWindow
        let tableStart: Int
        var view: NativeTextView { stack.textView }

        init(_ source: String = "Intro.\n\n| A | B |\n|---|---|\n| old | other |\n\nTail.") throws {
            _ = NSApplication.shared
            tableStart = (source as NSString).range(of: "|").location
            coordinator = NativeTextViewCoordinator(text: .constant(source), fontName: "Helvetica", fontSize: 15,
                isWikiLinkActive: .constant(false), onLinkClick: nil, onInlineSelectionChange: nil)
            bridge = LayoutBridge(try #require(stack.textView.textLayoutManager))
            window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            view.configuration.tablesUseAvailableWidth = true
            view.configuration.editsTableCells = true
            view.configuration.textInsets = TextInsets(horizontal: 32, vertical: 0)
            view.textContainer?.lineFragmentPadding = 0
            view.applyReadingWidth(400)
            coordinator.layoutDelegate = layoutDelegate
            view.textLayoutManager?.delegate = layoutDelegate
            view.layoutBridge = bridge
            view.isEditable = true
            view.allowsUndo = true
            view.string = source
            view.setSelectedRange(NSRange(location: (source as NSString).length, length: 0))
            view.delegate = coordinator
            coordinator.textView = view
            coordinator.layoutBridge = bridge
            coordinator.configuration = view.configuration
            coordinator.lastSyncedText = source
            coordinator.lastComputedStorage = source
            coordinator.previousDisplayLength = (source as NSString).length
            coordinator.restyleParagraphs([NSRange(location: 0, length: (source as NSString).length)], in: view)
            view.textLayoutManager?.ensureLayout(for: try #require(view.textLayoutManager).documentRange)
            window.contentView = stack.scrollView
            window.setFrameOrigin(NSPoint(x: -3000, y: -3000))
            window.orderBack(nil)
            view.undoManager?.removeAllActions()
        }

        func begin(row: Int = 1, column: Int = 0) throws -> TableCellEditor {
            let table = try #require(view.renderedTable(at: tableStart))
            let cell = try #require(table.cell(row: row, column: column))
            #expect(view.beginTableCellEditing(at: CGPoint(x: cell.rect.midX, y: cell.rect.midY)))
            return try #require(view.tableCellEditor)
        }

        func close() { view.endTableCellEditing(); window.orderOut(nil) }
    }

    @Test func onlyAnInteractiveGridWithItsOwnDelegateHidesTheExtraParagraphs() throws {
        final class HostDelegate: NSObject, NSTextContentStorageDelegate {}
        let h = try Harness()
        defer { h.close() }
        let view = h.view
        let layout = try #require(view.textLayoutManager)
        let content = try #require(layout.textContentManager as? NSTextContentStorage)
        let storage = try #require(view.textStorage)
        let text = view.string as NSString
        let data = text.range(of: "| old |")
        let tail = text.range(of: "Tail.")
        let host = HostDelegate()

        func check(editable: Bool, hidesData: Bool) {
            view.configuration.editsTableCells = editable
            h.coordinator.configuration = view.configuration
            h.coordinator.rebuildTextStorageAndStyle(view, from: text as String, invalidateLayout: true)
            layout.ensureLayout(for: layout.documentRange)
            var starts = Set<Int>()
            let origin = layout.documentRange.location
            layout.enumerateTextLayoutFragments(from: origin, options: [.ensuresLayout]) { fragment in
                starts.insert(layout.offset(from: origin, to: fragment.rangeInElement.location))
                return true
            }
            #expect(starts.contains(h.tableStart))
            #expect(starts.contains(data.location) == !hidesData, "editor \(editable), host \(content.delegate === host)")
            #expect(starts.contains(tail.location))
            #expect(storage.string == text as String)
        }
        check(editable: true, hidesData: true)
        check(editable: false, hidesData: false)
        check(editable: true, hidesData: true)
        view.configuration.rawSourceMode = true
        check(editable: true, hidesData: false)
        #expect(view.renderedTable(at: h.tableStart) == nil)
        view.configuration.rawSourceMode = false
        check(editable: true, hidesData: true)
        content.delegate = host
        check(editable: true, hidesData: false)
        #expect(content.delegate === host)
        content.delegate = nil
        check(editable: true, hidesData: true)
    }

    @Test func windowResizeKeepsAnUnwrappedLayoutUntilTheTableStopsFitting() throws {
        let source = "Lead.\n\n| Head | Width |\n|---|---|\n| Some words to wrap when space runs out | right |\n\nEnd."
        let h = try Harness(source)
        defer { h.close() }
        func layout() throws -> TableLayout {
            try #require(h.view.textStorage?.attribute(.tableLayout, at: h.tableStart, effectiveRange: nil) as? TableLayout)
        }
        let initial = try layout()
        h.view.centerReadingColumn(forClipWidth: 700)
        h.view.restyleTableParagraphsForWidthChange()
        let settled = try layout()
        #expect(initial === settled)
        h.view.centerReadingColumn(forClipWidth: 240)
        h.view.restyleTableParagraphsForWidthChange()
        let narrow = try layout()
        #expect(narrow !== settled)
        #expect(narrow.size.height > settled.size.height)
        #expect(narrow.size.width < settled.size.width)
        #expect(h.view.string == source)
    }

    @Test func commandReadsSelectionWithoutOpeningFieldOrChangingText() throws {
        let h = try Harness()
        defer { h.close() }
        let source = h.view.string
        h.window.makeFirstResponder(h.view)
        #expect(h.view.tableCommandTarget == nil)
        let range = (source as NSString).range(of: "other")
        h.view.setSelectedRange(range)
        let target = try #require(h.view.tableCommandTarget)
        #expect(target.row == 1 && target.column == 1)
        #expect(target.rowCount == 2 && target.columnCount == 2)
        #expect(target.range.location == h.tableStart)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.selectedRange() == range)
        #expect(!h.view.openTableCell(at: -1, row: 0, column: 0))
        #expect(!h.view.openTableCell(at: target.range.location, row: 2, column: 0))
        #expect(h.view.openTableCell(at: target.range.location, row: 0, column: 0))
        let header = try #require(h.view.tableCommandTarget)
        #expect(header.row == 0 && header.column == 0)
        #expect(header.range == target.range)
        let field = try #require(h.view.tableCellEditor)
        field.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0), replacementRange: field.selectedRange())
        #expect(h.view.tableCommandTarget == nil)
        h.view.endTableCommandEditing()
        #expect(h.view.tableCellEditor === field)
        #expect(h.view.string == source)
        field.unmarkText()
        h.view.endTableCommandEditing()
        #expect(h.window.firstResponder === h.view)
        #expect(h.view.tableCellEditor == nil)
    }

    @Test func tabVisitsCellsWithoutChangingOtherValuesAndEscapeStaysLocal() throws {
        let h = try Harness("Intro.\n\n| A | B |\n|---|---|\n| `a|b` | 3 |\n| x | 4 |\n\nTail.")
        defer { h.close() }
        func tab(_ current: TableCellEditor, backward: Bool = false) throws -> TableCellEditor {
            let command = backward ? #selector(NSResponder.insertBacktab(_:)) : #selector(NSResponder.insertTab(_:))
            #expect(current.textView(current, doCommandBy: command))
            let next = try #require(h.view.tableCellEditor)
            #expect(h.window.firstResponder === next)
            return next
        }
        let first = try h.begin()
        #expect(first.string == "`a|b`")
        let value = try tab(first)
        #expect(value.string == "3")
        value.insertText("12", replacementRange: value.selectedRange())
        let lower = try tab(value)
        #expect(lower.string == "x")
        let back = try tab(lower, backward: true)
        #expect(back.string == "12")
        back.insertText("9", replacementRange: back.selectedRange())
        #expect(back.textView(back, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(h.view.string.contains("| `a|b` | 12 |\n| x | 4 |"))
    }

    @Test func typingOverASingleCellSelectionKeepsTabNavigation() throws {
        let h = try Harness()
        defer { h.close() }
        h.view.setSelectedRange((h.view.string as NSString).range(of: "old"))
        #expect(h.view.beginTableCellEditingForSelection())
        let field = try #require(h.view.tableCellEditor)
        #expect(field.selectedRange() == NSRange(location: 0, length: 3))
        field.insertText("7", replacementRange: field.selectedRange())
        #expect(field.textView(field, doCommandBy: #selector(NSResponder.insertTab(_:))))
        #expect(h.view.tableCellEditor?.string == "other")
        #expect(h.view.string.contains("| 7 | other |"))
        h.view.endTableCellEditing()
        h.view.setSelectedRange((h.view.string as NSString).range(of: "7 | other"))
        #expect(!h.view.beginTableCellEditingForSelection())
    }

    @Test func composingTheSameLettersDifferentlyUpdatesTheSourceAndCancelRestoresIt() throws {
        for (old, new) in [("Café", "Cafe\u{301}"), ("e\u{301}\u{327}", "e\u{327}\u{301}")] {
            let source = "Intro.\n\n| A | B |\n|---|---|\n| \(old) | other |\n\nTail."
            let changed = "Intro.\n\n| A | B |\n|---|---|\n| \(new) | other |\n\nTail."
            let h = try Harness(source)
            defer { h.close() }
            let field = try h.begin()
            field.insertText(new, replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
            #expect(h.view.tableCellEditor === field)
            #expect(field.string.utf8.elementsEqual(new.utf8))
            #expect(h.view.string.utf8.elementsEqual(changed.utf8))
            #expect(h.coordinator.lastComputedStorage.utf8.elementsEqual(changed.utf8))
            #expect(field.textView(field, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
            #expect(h.view.string.utf8.elementsEqual(source.utf8))
            #expect(h.coordinator.lastComputedStorage.utf8.elementsEqual(source.utf8))
        }
    }

    @Test func cachedTableTextAndTokenRangesFollowTheActualSource() throws {
        for value in ["Café", "Cafe\u{301}", "e\u{301}\u{327}", "e\u{327}\u{301}"] {
            let table = "| Name | Number |\n|---|---|\n| \(value) | 2 |"
            let parsed = try #require(MarkdownStyler.tableMeta(for: table).parsed)
            #expect(parsed.rows[0][0].utf8.elementsEqual(value.utf8))
            let tokens = MarkdownTokenizer.cachedBlockTokens(kind: .table, sub: table)
            let token = try #require(tokens.first { $0.kind == .table })
            #expect(token.range == NSRange(location: 0, length: table.utf16.count))
        }
    }

    @Test func typingPublishesOnlyTheCellAndKeepsTableRendered() throws {
        let h = try Harness()
        defer { h.close() }
        let field = try h.begin()
        field.insertText("😀 | `code | pipe`", replacementRange: field.selectedRange())
        #expect(h.view.string.contains("| 😀 \\| `code \\| pipe` | other |"))
        #expect(h.coordinator.lastComputedStorage == h.view.string)
        #expect(h.view.renderedTable(at: h.tableStart) != nil)
        #expect(h.view.tableCellEditor === field)
        #expect(h.window.firstResponder === field)
    }

    /// Reopen without an active cell to compare text, attributes and hit areas
    /// with the normal layout of exactly the same Markdown.
    private func checkFreshTable(_ h: Harness) throws {
        // Header padding changes the cache key without changing the displayed table.
        // The control must measure independently even when the edited layout is cached.
        let original = h.view.string as NSString
        let separate = original.replacingCharacters(in: NSRange(location: h.tableStart + 1, length: 0), with: "      ")
        let control = try Harness(separate)
        defer { control.close() }
        func read(_ host: Harness) throws -> TableLayout {
            try #require(host.view.renderedTable(at: host.tableStart)?.layout)
        }
        let current = try read(h)
        let full = try read(control)
        #expect(current !== full)
        #expect(current.approximateByteCount == full.approximateByteCount)
        #expect(current.size == full.size)
        #expect(current.columnWidths == full.columnWidths)
        #expect(current.columnLeft == full.columnLeft)
        #expect(current.rowTop == full.rowTop)
        #expect(current.rowContentHeights == full.rowContentHeights)
        #expect(current.usesNaturalWidths == full.usesNaturalWidths)
        #expect(current.alignments == full.alignments)
        #expect(current.headerCells == full.headerCells)
        #expect(current.bodyCells == full.bodyCells)
    }

    @Test func editingABodyRowPreservesTheHiddenRowsAndTheFollowingParagraphs() throws {
        for (index, tail) in [(1, ""), (160, "\n\nAfter."), (320, "\n\n## Next\n\n[link](https://example.org) and **strong**.")] {
            let prefix = "# Start\n\n[before](https://example.com)\n\n| Key | Value | Link |\n| --- | :---: | ---: |\n"
            let lines = (1...320).map { "| \($0) |  | [[Page\($0)]] |" }
            let source = prefix + lines.joined(separator: "\n") + tail
            let h = try Harness(source)
            defer { h.close() }
            let undo = try #require(h.view.undoManager)
            undo.groupsByEvent = false
            let field = try h.begin(row: index, column: 1)
            func verify() throws {
                try checkFreshTable(h)
                let table = try #require(h.view.renderedTable(at: h.tableStart))
                let text = h.view.string as NSString
                let storage = try #require(h.view.textStorage)
                let range = try #require((storage.attribute(.scrollableBlockFullRange, at: h.tableStart, effectiveRange: nil) as? NSValue)?.rangeValue)
                #expect(table.cell(row: index, column: 1)?.tableRange == range)
                let full = try Harness(h.view.string)
                defer { full.close() }
                let other = try #require(full.view.textStorage)
                let header = text.paragraphRange(for: NSRange(location: h.tableStart, length: 0))
                let rest = NSRange(location: header.upperBound, length: storage.length - header.upperBound)
                #expect(storage.attributedSubstring(from: rest).isEqual(to: other.attributedSubstring(from: rest)))
                let start = NSRange(location: 0, length: header.location)
                #expect(storage.attributedSubstring(from: start).isEqual(to: other.attributedSubstring(from: start)))
                for pos in [header.upperBound, text.range(of: "| \(index) |").location, range.upperBound - 1] {
                    #expect(storage.attribute(.collapsedGridLine, at: pos, effectiveRange: nil) as? Bool == true)
                }
            }
            undo.beginUndoGrouping()
            for word in ["a", "📍e\u{301}", "p | q", "x<br>y", "**bold**", ""] {
                field.insertText(word, replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
                try verify()
            }
            field.insertText("Final", replacementRange: field.selectedRange())
            undo.endUndoGrouping()
            let final = source.replacingOccurrences(of: "| \(index) |  |", with: "| \(index) | Final |")
            #expect(h.view.string == final)
            try verify()
            field.undo(nil)
            #expect(h.view.string == source)
            try verify()
            undo.redo()
            #expect(h.view.string == final)
            try verify()
        }
    }

    @Test func aGridResizeReplacesItsStoredCostAndEvictsOlderKeysFirst() throws {
        let h = try Harness("| A | B |\n| --- | --- |\n| one | two |")
        defer { h.close() }
        let grid = try #require(h.view.renderedTable(at: h.tableStart)?.layout)
        let cache = MarkdownStyler.TableLayouts(limit: 30)
        let a = NSData(data: Data([1]))
        let b = NSData(data: Data([2]))
        let c = NSData(data: Data([3]))
        let d = NSData(data: Data([4]))
        func measured(_ width: CGFloat, _ bytes: Int) -> MarkdownStyler.CachedTableLayout {
            MarkdownStyler.CachedTableLayout(width: width, layout: grid, bytes: bytes)
        }
        let first = measured(320, 9)
        let resized = measured(480, 19)
        // The budget includes the keys. A repeat at the same width must
        // neither evict another table nor add a second charge.
        cache.store(first, for: a)
        cache.store(first, for: b)
        cache.store(measured(320, 9), for: a)
        cache.store(first, for: c)
        #expect(cache.object(forKey: a) === first)
        #expect(cache.object(forKey: b) === first)
        #expect(cache.object(forKey: c) === first)
        cache.store(resized, for: a)
        #expect(cache.object(forKey: a) === resized)
        #expect(cache.object(forKey: b) == nil)
        #expect(cache.object(forKey: c) === first)
        cache.store(first, for: d)
        #expect(cache.object(forKey: a) === resized)
        #expect(cache.object(forKey: c) == nil)
        #expect(cache.object(forKey: d) === first)
        cache.store(measured(600, 30), for: b)
        #expect(cache.object(forKey: b) == nil)
        #expect(cache.object(forKey: a) === resized)
        #expect(cache.object(forKey: d) === first)
        cache.store(first, for: a)
        cache.store(first, for: b)
        #expect(cache.object(forKey: a) === first)
        #expect(cache.object(forKey: b) === first)
        #expect(cache.object(forKey: d) === first)
    }

    @Test func storingManySmallGridsKeepsTheNewestAtTheEntryLimit() throws {
        let h = try Harness("| A | B |\n| --- | --- |\n| one | two |")
        defer { h.close() }
        let grid = try #require(h.view.renderedTable(at: h.tableStart)?.layout)
        let entry = MarkdownStyler.CachedTableLayout(width: 300, layout: grid, bytes: 10)
        let cache = MarkdownStyler.TableLayouts()
        func key(_ n: Int) -> NSData { NSData(data: Data(String(n).utf8)) }
        for i in 0..<2048 { cache.store(entry, for: key(i)) }
        #expect(cache.object(forKey: key(0)) === entry)
        cache.store(entry, for: key(2048))
        #expect(cache.object(forKey: key(0)) == nil)
        #expect(cache.object(forKey: key(1)) === entry)
        #expect(cache.object(forKey: key(2048)) === entry)
    }

    @Test func appendingBlankRowsMatchesRebuildingTheGridAndItsTail() throws {
        for label in ["short", String(repeating: "long column ", count: 15)] {
            for size in [0, 1, 63, 64, 320] {
                let header = "Intro 📌\n\n| Title \(size) | \(label) | Value |\n| :--- | :---: | ---: |"
                let values = (0..<size).map { "\n| row \($0) | Text<br>more | **é** |" }.joined()
                let tail = size.isMultiple(of: 2) ? "\n\n# After\n\n[link](#after)" : ""
                var original = header + values
                let h = try Harness(original + tail)
                defer { h.close() }
                for addition in ["\n|  |  |  |", "\n|  |  |  |", "\n| a |  |  |", "\n|  |  |  |"] {
                    let end = original.utf16.count
                    h.view.insertText(addition, replacementRange: NSRange(location: end, length: 0))
                    original += addition
                    #expect(h.view.string == original + tail)
                    try checkFreshTable(h)
                    let layout = try #require(h.view.renderedTable(at: h.tableStart)?.layout)
                    #expect(layout.rowTop.last == layout.size.height)
                    #expect(layout.bodyCells.last?.first?.string == (addition.contains("a") ? "a" : ""))
                    let control = try Harness(original + tail)
                    defer { control.close() }
                    let current = try #require(h.view.textStorage)
                    let other = try #require(control.view.textStorage)
                    let source = h.view.string as NSString
                    let headerLine = source.paragraphRange(for: NSRange(location: h.tableStart, length: 0))
                    let body = NSRange(location: headerLine.upperBound, length: source.length - headerLine.upperBound)
                    #expect(current.attributedSubstring(from: body).isEqual(to: other.attributedSubstring(from: body)))
                    let anchor = try #require(current.attribute(.scrollableBlockFullRange, at: h.tableStart, effectiveRange: nil) as? NSValue)
                    let fresh = try #require(other.attribute(.scrollableBlockFullRange, at: h.tableStart, effectiveRange: nil) as? NSValue)
                    #expect(anchor.rangeValue == fresh.rangeValue)
                }
            }
        }
    }

    @Test func fillingAnEmptyColumnMatchesAFreshMeasurement() throws {
        for tail in ["", "\n\nAfter."] {
            let text = "Intro 📌\n\n| A | B | C |\n|:---|:---:|---:|\n| `old` | **bold** | e\u{301} |\n| 左 |  | last |\n| end | other | ok |" + tail
            let h = try Harness(text)
            defer { h.close() }
            let field = try h.begin(row: 2, column: 1)
            for value in ["a", "Longer than the previous maximum", "é", "e\u{301}", "🔑 | pipe", "`code | text`", "\\| + |", "~~marked~~",
                          "x<br>y", String(repeating: "wide words ", count: 40), "small", ""] {
                field.insertText(value, replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
                try checkFreshTable(h)
                #expect(h.view.tableCellEditor === field)
            }
        }
    }

    @Test func editsToAnEmptyLastRowMatchTheSavedTextAlsoAfterUndo() throws {
        let text = "Before.\n\n| Name | Type | Place |\n| --- | --- | --- |\n| May | Pear | Bern |\n|  |  |  |\n\nAfter."
        let h = try Harness(text)
        defer { h.close() }
        let manager = try #require(h.view.undoManager)
        manager.groupsByEvent = false
        let field = try h.begin(row: 2, column: 0)
        manager.beginUndoGrouping()
        for word in ["June", " and July", " 📌"] {
            field.insertText(word, replacementRange: field.selectedRange())
            try checkFreshTable(h)
        }
        manager.endUndoGrouping()
        let final = text.replacingOccurrences(of: "|  |  |  |", with: "| June and July 📌 |  |  |")
        #expect(h.view.string == final)
        field.undo(nil)
        #expect(h.view.string == text)
        try checkFreshTable(h)
        manager.redo()
        #expect(h.view.string == final)
        try checkFreshTable(h)
    }

    @Test func groupedEditsToTwoTablesRestoreBothLayoutsAfterTheFirstTableMovesTheSecond() throws {
        let start = "| A | B |\n|---|---|\n|  |  |\n\nMiddle.\n\n| C | D |\n|---|---|\n|  |  |\n\nEnd."
        let h = try Harness(start)
        defer { h.close() }
        func second() throws -> RenderedTable {
            let at = (h.view.string as NSString).range(of: "| C |").location
            return try #require(h.view.renderedTable(at: at))
        }
        let manager = try #require(h.view.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        let field = try h.begin()
        field.insertText("First", replacementRange: field.selectedRange())
        h.view.endTableCellEditing()
        let next = try #require(second().cell(row: 1, column: 0))
        #expect(h.view.beginTableCellEditing(at: CGPoint(x: next.rect.midX, y: next.rect.midY)))
        let other = try #require(h.view.tableCellEditor)
        other.insertText("Other table", replacementRange: other.selectedRange())
        manager.endUndoGrouping()
        #expect(try second().layout.bodyCells[0][0].string == "Other table")
        let final = h.view.string
        other.undo(nil)
        #expect(h.view.string == start)
        try checkFreshTable(h)
        #expect(try second().layout.bodyCells[0][0].string.isEmpty)
        manager.redo()
        #expect(h.view.string == final)
        try checkFreshTable(h)
        #expect(try second().layout.bodyCells[0][0].string == "Other table")
    }

    @Test func aTextInsertionBeforeAGroupedCellEditCannotLeaveAnOldLayout() throws {
        let start = "Intro.\n\n| A | B |\n|---|---|\n|  |  |\n\nEnd."
        let h = try Harness(start)
        defer { h.close() }
        func table() throws -> RenderedTable {
            let at = (h.view.string as NSString).range(of: "| A |").location
            return try #require(h.view.renderedTable(at: at))
        }
        let manager = try #require(h.view.undoManager)
        manager.groupsByEvent = false
        manager.beginUndoGrouping()
        h.view.insertText("📌 ", replacementRange: NSRange(location: 0, length: 0))
        let cell = try #require(table().cell(row: 1, column: 0))
        #expect(h.view.beginTableCellEditing(at: CGPoint(x: cell.rect.midX, y: cell.rect.midY)))
        let field = try #require(h.view.tableCellEditor)
        field.insertText("June", replacementRange: field.selectedRange())
        manager.endUndoGrouping()
        let final = h.view.string
        #expect(try table().layout.bodyCells[0][0].string == "June")
        field.undo(nil)
        #expect(h.view.string == start)
        #expect(try table().layout.bodyCells[0][0].string.isEmpty)
        manager.redo()
        #expect(h.view.string == final)
        #expect(try table().layout.bodyCells[0][0].string == "June")
    }

    @Test func aReplacedMaximumCanStillShrinkWhenTypingInAFilledCell() throws {
        let h = try Harness("| Left | Right |\n|---|---|\n| first | A rather long value |\n| other | x |\n\nEnd.")
        defer { h.close() }
        let old = try #require(h.view.renderedTable(at: h.tableStart)?.layout.size.width)
        let field = try h.begin(column: 1)
        field.insertText("a", replacementRange: field.selectedRange())
        try checkFreshTable(h)
        let next = try #require(h.view.renderedTable(at: h.tableStart)?.layout.size.width)
        #expect(next < old)
    }

    @Test func whitespaceDoesNotAccumulateBetweenKeystrokes() throws {
        let h = try Harness()
        defer { h.close() }
        let field = try h.begin()
        field.insertText(" x ", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
        field.insertText(" xy ", replacementRange: NSRange(location: 0, length: (field.string as NSString).length))
        #expect(h.view.string.contains("|  xy  | other |"))
    }

    @Test func escapeRestoresTheExactInitialTable() throws {
        let h = try Harness()
        defer { h.close() }
        let original = h.view.string
        let field = try h.begin()
        field.insertText("changed", replacementRange: field.selectedRange())
        #expect(field.textView(field, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(h.view.string == original)
        #expect(h.view.tableCellEditor == nil)
    }

    @Test func documentUndoRedoRetainsSourceAndFieldUndoUsesTheSameManager() throws {
        let h = try Harness()
        defer { h.close() }
        let original = h.view.string
        let manager = try #require(h.view.undoManager)
        manager.groupsByEvent = false
        let field = try h.begin()
        manager.beginUndoGrouping()
        field.insertText("new", replacementRange: field.selectedRange())
        manager.endUndoGrouping()
        let edited = h.view.string
        #expect(edited != original)
        #expect(manager.canUndo)
        field.undo(nil)
        #expect(h.view.string == original)
        #expect(manager.canRedo)
        manager.redo()
        #expect(h.view.string == edited)
    }

    @Test func markedCellInputIsVisibleToTheDocumentSaveGate() throws {
        let h = try Harness()
        defer { h.close() }
        let field = try h.begin()
        let before = h.view.string
        field.setMarkedText("あ", selectedRange: NSRange(location: 1, length: 0), replacementRange: field.selectedRange())
        #expect(field.hasMarkedText())
        #expect(h.view.hasMarkedText())
        #expect(h.view.string == before)
        field.unmarkText()
        #expect(!h.view.hasMarkedText())
        #expect(h.view.string.contains("| あ | other |"))
    }

    @Test func editingATableAtTheEndOfTheDocumentKeepsItRendered() throws {
        let h = try Harness("| A | B |\n|---|---|\n| old | other |")
        defer { h.close() }
        let field = try h.begin()
        field.insertText("last", replacementRange: field.selectedRange())
        #expect(h.view.tableCellEditor === field)
        #expect(h.view.renderedTable(at: h.tableStart) != nil)
        #expect(field.textView(field, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        #expect(h.view.renderedTable(at: h.tableStart) != nil)
    }

    private func key(_ characters: String, code: UInt16, in h: Harness) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: h.window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        let responder = try #require(h.window.firstResponder as? NSTextView)
        responder.keyDown(with: event)
    }

    @Test func returnAfterCellEditingCreatesAParagraphAfterAnEOFTable() throws {
        let h = try Harness("| A | B |\n|---|---|\n| old | other |")
        defer { h.close() }
        let field = try h.begin()
        field.insertText("last", replacementRange: field.selectedRange())
        try key("\r", code: 36, in: h)
        #expect(h.view.tableCellEditor == nil)
        let tableSource = h.view.string
        try key("\r", code: 36, in: h)
        try key("\r", code: 36, in: h)
        try key("x", code: 7, in: h)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string == tableSource + "\n\nx")
    }

    @Test func arrowKeysAtTableBoundaryDoNotOpenACell() throws {
        let h = try Harness("| A | B |\n|---|---|\n| old | other |")
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let source = h.view.string
        try key("\u{f702}", code: 123, in: h)
        #expect(h.view.tableCellEditor == nil)
        try key("\u{f703}", code: 124, in: h)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string == source)
    }

    @Test func backspaceAfterFinishingAnEOFCellPreservesTableDelimiters() throws {
        let h = try Harness("|A|\n|-|\n|xy|")
        defer { h.close() }
        let field = try h.begin()
        field.insertText("xyz", replacementRange: field.selectedRange())
        try key("\r", code: 36, in: h)
        try key("\u{7f}", code: 51, in: h)
        #expect(h.view.string == "|A|\n|-|\n|xy|")
        #expect(h.view.tableCellEditor != nil)
    }

    @Test func arrowKeysReachTheLastCellWithoutMovingToTheHeaderOrSplittingEmoji() throws {
        for rows in [1, 50, 64, 1_000] {
            let prefix = "| A | B |\n|---|---|\n" + String(repeating: "| 1 | 2 |\n", count: rows - 1)
            let label = "Cafe\u{301}👩🏽‍💻"
            let table = prefix + "|3|" + label + "|"
            let h = try Harness(table)
            defer { h.close() }
            h.window.makeFirstResponder(h.view)
            let edge = (table as NSString).length - 1
            let emoji = (table as NSString).range(of: "👩🏽‍💻")
            try key("\u{f702}", code: 123, in: h)
            #expect(h.view.selectedRange() == NSRange(location: edge, length: 0))
            try key("\u{f702}", code: 123, in: h)
            #expect(h.view.selectedRange() == NSRange(location: emoji.location, length: 0))
            try key("\u{f703}", code: 124, in: h)
            #expect(h.view.selectedRange() == NSRange(location: edge, length: 0))
            #expect(h.view.tableCellEditor == nil)
            h.view.doCommand(by: #selector(NSResponder.moveLeftAndModifySelection(_:)))
            #expect(h.view.selectedRange() == emoji)
            try key("\u{7f}", code: 51, in: h)
            #expect(h.view.string.utf8.elementsEqual((prefix + "|3|Cafe\u{301}|").utf8))
            let field = try #require(h.view.tableCellEditor)
            #expect(field.cell.row == rows)
            #expect(field.cell.column == 1)
            field.undo(nil)
            #expect(h.view.string.utf8.elementsEqual(table.utf8))
        }
    }

    @Test func anUnbrokenHeadingAndComposedCharactersStayInTheContainerDuringNavigation() throws {
        let header = String(repeating: "W", count: 16_000)
        let data = String(repeating: "z\u{304}", count: 700)
        let h = try Harness("|\(header)|\n|-|\n|\(data)|\n\nTail.")
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let layout = try #require(h.view.textLayoutManager)
        let container = try #require(h.view.textContainer)
        let position = (h.view.string as NSString).range(of: data)
        h.view.setSelectedRange(NSRange(location: NSMaxRange(position), length: 0))
        try key("\u{f702}", code: 123, in: h)
        #expect(h.view.selectedRange().location == NSMaxRange(position) - 2)
        layout.ensureLayout(for: layout.documentRange)
        let used = layout.usageBoundsForTextContainer
        #expect(used.minX >= -0.5)
        #expect(used.width <= container.size.width + 0.5)
        #expect(h.view.renderedTable(at: h.tableStart) != nil)
    }

    @Test func arrowDownAndUpNavigateInTheGridBesideOrdinaryText() throws {
        let source = "Lead\n\n|A|B|\n|-|-|\n|a|b|\n|x|y|\n\nTail"
        let h = try Harness(source)
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let a = (source as NSString).range(of: "|a|")
        let x = (source as NSString).range(of: "|x|")
        h.view.setSelectedRange(NSRange(location: a.location, length: 0))
        try key("\u{f701}", code: 125, in: h)
        #expect(h.view.selectedRange().location == x.location)
        try key("\u{f700}", code: 126, in: h)
        #expect(h.view.selectedRange().location == a.location)
        #expect(h.view.string == source)
        #expect(h.view.tableCellEditor == nil)
    }

    @Test func deletionAfterArrowNavigationEditsCellContent() throws {
        let h = try Harness("|A|\n|-|\n|xy|")
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        try key("\u{f702}", code: 123, in: h)
        try key("\u{7f}", code: 51, in: h)
        #expect(h.view.string == "|A|\n|-|\n|x|")
        #expect(h.view.tableCellEditor != nil)
    }

    @Test func forwardDeleteInCellAndBackspaceOutsideTableKeepTheirNormalTargets() throws {
        let h = try Harness()
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let original = h.view.string
        try key("\u{7f}", code: 51, in: h)
        #expect(h.view.string == String(original.dropLast()))
        #expect(h.view.tableCellEditor == nil)
        let cell = (h.view.string as NSString).range(of: "old")
        h.view.setSelectedRange(NSRange(location: cell.location, length: 0))
        try key("\u{f728}", code: 117, in: h)
        #expect(h.view.string.contains("| ld | other |"))
        #expect(h.view.tableCellEditor != nil)
    }

    @Test func ordinaryTypingAfterATableStaysInTheDocument() throws {
        let h = try Harness()
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let source = h.view.string
        try key("x", code: 7, in: h)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string == source + "x")
    }

    @Test(arguments: [0, 1]) func deletingACompactSingleCellKeepsEditingAndEscape(row: Int) throws {
        let original = "|A|\n|-|\n|x|"
        let h = try Harness(original)
        defer { h.close() }
        let field = try h.begin(row: row)
        field.selectAll(nil)
        try key("\u{7f}", code: 51, in: h)
        #expect(h.view.tableCellEditor === field)
        #expect(field.string.isEmpty)
        #expect(h.view.renderedTable(at: h.tableStart)?.cell(row: row, column: 0) != nil)
        try key("z", code: 6, in: h)
        #expect(field.string == "z")
        #expect(h.view.string == original.replacingOccurrences(of: row == 0 ? "|A|" : "|x|", with: "|z|"))
        try key("\u{1b}", code: 53, in: h)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string == original)
    }

    @Test func openingAndClosingACellDoesNotNormalizeItsExistingSource() throws {
        let original = "Intro.\n\n| A | B |\n|---|---|\n|  `a \\| b`  |   |\n\nTail."
        let h = try Harness(original)
        defer { h.close() }
        let field = try h.begin()
        field.unmarkText()
        h.view.endTableCellEditing()
        #expect(h.view.string == original)
        #expect(h.view.undoManager?.canUndo == false)
    }

    @Test func keyboardEntryTargetsTheCellAtTheCaret() throws {
        let h = try Harness()
        defer { h.close() }
        let range = (h.view.string as NSString).range(of: "other")
        h.view.setSelectedRange(NSRange(location: range.location + 2, length: 0))
        #expect(h.view.beginTableCellEditingForSelection())
        let field = try #require(h.view.tableCellEditor)
        #expect(field.string == "other")
        #expect(field.selectedRange() == NSRange(location: 2, length: 0))
        field.insertText("X", replacementRange: field.selectedRange())
        #expect(h.view.string.contains("otXher"))
    }

    @Test func aTrailingBackslashCannotConsumeTheCellDelimiter() throws {
        let h = try Harness("Intro.\n\n|A|B|\n|-|-|\n|old|other|")
        defer { h.close() }
        let field = try h.begin()
        field.insertText("x\\", replacementRange: field.selectedRange())
        #expect(h.view.string.hasSuffix("|x\\\\|other|"))
        #expect(h.view.renderedTable(at: h.tableStart)?.layout.columnCount == 2)
    }

    @Test func escapeRestoresAnOmittedCellWithoutLeavingNewSeparators() throws {
        let initial = "Intro.\n\n|A|B|\n|-|-|\n|old|"
        let h = try Harness(initial)
        defer { h.close() }
        let field = try h.begin(row: 1, column: 1)
        field.insertText("filled", replacementRange: field.selectedRange())
        #expect(h.view.string.hasSuffix("|old| filled |"))
        #expect(field.textView(field, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        #expect(h.view.string == initial)
    }

    @Test func focusChangeKeepsAlreadyPublishedText() throws {
        let h = try Harness()
        defer { h.close() }
        let field = try h.begin()
        field.insertText("saved", replacementRange: field.selectedRange())
        h.window.makeFirstResponder(h.view)
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string.contains("| saved | other |"))
    }

    @Test func tabAtOuterEdgesDoesNotInsertSourceAndWideNavigationRevealsTarget() throws {
        let header = (0..<24).map { "column\($0)" }.joined(separator: " | ")
        let body = (0..<24).map { "value\($0)" }.joined(separator: " | ")
        let initial = "Intro.\n\n| \(header) |\n|\(String(repeating: "---|", count: 24))\n| \(body) |\n\nTail."
        let h = try Harness(initial)
        defer { h.close() }
        let top = try h.begin(row: 0, column: 0)
        #expect(top.textView(top, doCommandBy: #selector(NSResponder.insertBacktab(_:))))
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.selectedRange().location == h.tableStart)
        _ = try h.begin()
        for column in 0..<24 {
            let field = try #require(h.view.tableCellEditor)
            #expect(field.string == "value\(column)")
            #expect(field.cell.rect.intersects(field.cell.viewport))
            try key("\t", code: 48, in: h)
        }
        #expect(h.view.tableCellEditor == nil)
        #expect(h.view.string == initial)
    }

    @Test func tabFromCaretInRenderedCellVisitsNeighbour() throws {
        let h = try Harness()
        defer { h.close() }
        h.window.makeFirstResponder(h.view)
        let location = (h.view.string as NSString).range(of: "old").location
        h.view.setSelectedRange(NSRange(location: location, length: 0))
        let original = h.view.string
        try key("\t", code: 48, in: h)
        #expect(h.view.tableCellEditor?.string == "other")
        #expect(h.view.string == original)
    }

    @Test func undoAfterTabPreservesThePreviousCell() throws {
        let h = try Harness()
        defer { h.close() }
        let manager = try #require(h.view.undoManager)
        manager.groupsByEvent = false
        let first = try h.begin()
        manager.beginUndoGrouping()
        first.insertText("one", replacementRange: first.selectedRange())
        manager.endUndoGrouping()
        try key("\t", code: 48, in: h)
        let second = try #require(h.view.tableCellEditor)
        #expect(second.string == "other")
        manager.beginUndoGrouping()
        second.insertText("two", replacementRange: second.selectedRange())
        manager.endUndoGrouping()
        second.undo(nil)
        #expect(h.view.string.contains("| one | other |"))
        manager.redo()
        #expect(h.view.string.contains("| one | two |"))
    }

    @Test func editingOutsideReadingColumnAfterHorizontalScrollPreservesOffset() throws {
        let header = (0..<24).map { "column\($0)" }.joined(separator: " | ")
        let body = (0..<24).map { "value\($0)" }.joined(separator: " | ")
        let h = try Harness("Intro.\n\n| \(header) |\n|\(String(repeating: "---|", count: 24))\n| \(body) |\n\nTail.")
        defer { h.close() }
        let table = try #require(h.view.renderedTable(at: h.tableStart))
        let id = try #require(table.sourceID)
        let offset = table.layout.columnLeft[12]
        h.view.tableHorizontalScrollOffsets[id] = offset
        let moved = try #require(h.view.renderedTable(at: h.tableStart))
        let cell = try #require(moved.cell(row: 1, column: 12))
        #expect(cell.rect.midX < h.view.textContainerOrigin.x)
        let field = try h.begin(row: 1, column: 12)
        #expect(field.string == "value12")
        field.insertText("edited12", replacementRange: field.selectedRange())
        let after = try #require(h.view.renderedTable(at: h.tableStart))
        let newID = try #require(after.sourceID)
        #expect(h.view.tableHorizontalScrollOffsets[newID] == offset)
        #expect(h.view.string.contains("value11 | edited12 | value13"))
    }
}
