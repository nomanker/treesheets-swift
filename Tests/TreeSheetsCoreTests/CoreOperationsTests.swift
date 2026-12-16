import XCTest
@testable import TreeSheetsCore

final class CoreOperationsTests: XCTestCase {
    // MARK: - Helpers

    /// Builds a minimal valid PNG header with explicit pixel dimensions `(width, height)`.
    private func makeMockPNG(width: UInt32, height: UInt32, seed: UInt8 = 1) -> TreeSheetsCore.Picture {
        var bytes: [UInt8] = [
            0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, // PNG signature
            0x00, 0x00, 0x00, 0x0d,                         // IHDR length 13
            0x49, 0x48, 0x44, 0x52                          // "IHDR"
        ]
        bytes.append(UInt8((width >> 24) & 0xff))
        bytes.append(UInt8((width >> 16) & 0xff))
        bytes.append(UInt8((width >> 8) & 0xff))
        bytes.append(UInt8(width & 0xff))
        bytes.append(UInt8((height >> 24) & 0xff))
        bytes.append(UInt8((height >> 16) & 0xff))
        bytes.append(UInt8((height >> 8) & 0xff))
        bytes.append(UInt8(height & 0xff))
        bytes.append(contentsOf: [0x08, 0x02, 0x00, 0x00, 0x00, seed])
        return TreeSheetsCore.Picture(format: .png, scale: 1.0, bytes: Data(bytes))
    }

    @discardableResult
    private func runCommand(_ id: String, on d: SheetDocument, recursive: Bool = false, thin: Bool = false, width: Int = 80) throws -> Bool {
        var opts = EditCommandOptions(recursive: recursive, thin: thin, width: width)
        return try TreeSheetsEditCommands.execute(id, on: d, options: &opts)
    }

    // MARK: - 1. RichText & Reliability R005, R050, R067

    func testRichTextFormattingAndSpanSplicing() {
        var c = Cell(text: "Hello world")
        TreeSheetsRichText.setStyle(&c, flag: .bold, on: true, range: (0, 5))
        XCTAssertTrue(TreeSheetsRichText.hasStyle(c, flag: .bold, range: (0, 5)))
        XCTAssertFalse(TreeSheetsRichText.hasStyle(c, flag: .bold))
        XCTAssertEqual(c.runs, [TextRun(start: 0, length: 5, style: 1, color: nil)])

        // Typing inside/edge of styled run continues style
        TreeSheetsRichText.replaceText(&c, start: 5, length: 0, inserted: "!", typing: true)
        XCTAssertEqual(c.text, "Hello! world")
        XCTAssertEqual(c.runs, [TextRun(start: 0, length: 6, style: 1, color: nil)])

        // Hyperlink splitting and merging
        TreeSheetsRichText.setLink(&c, start: 0, end: 12, target: "https://example.com", internalLink: false)
        TreeSheetsRichText.setLink(&c, start: 5, end: 7, target: "", internalLink: false)
        XCTAssertEqual(c.links.count, 2)
        XCTAssertEqual(c.links[0], TextLink(start: 0, length: 5, internalLink: false, target: "https://example.com"))
        XCTAssertEqual(c.links[1], TextLink(start: 7, length: 5, internalLink: false, target: "https://example.com"))

        // Astral emoji Unicode scalar offsets via UTF-16 caret updateText
        var emojiCell = Cell(text: "A🚀B")
        TreeSheetsRichText.setStyle(&emojiCell, flag: .italic, on: true, range: (2, 3)) // 'B' is at scalar 2, UTF-16 3
        // Insert 'X' after '🚀' (UTF-16 index 3)
        TreeSheetsRichText.updateText(&emojiCell, next: "A🚀XB", caret: Caret(start: 3, end: 3))
        XCTAssertEqual(emojiCell.text, "A🚀XB")
        XCTAssertEqual(emojiCell.runs, [TextRun(start: 3, length: 1, style: 2, color: nil)])
    }

    func testR005MarkingTextCellAsFormulaShiftsLinkSpans() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.modifyOne { c in
            c.text = "N+10"
            c.links = [TextLink(start: 2, length: 2, internalLink: true, target: "Budget")]
        }
        try runCommand("MARKFORMULA", on: d)
        let c = try XCTUnwrap(d.one)
        XCTAssertEqual(c.type, 6)
        XCTAssertEqual(c.text, "=N+10")
        let link = try XCTUnwrap(c.links.first)
        let scalars = Array(c.text.unicodeScalars)
        let linkedSlice = TreeSheetsTextNavigation.string(from: scalars[link.start..<(link.start + link.length)])
        XCTAssertEqual(linkedSlice, "10")
    }

    func testR050ResetStylePreservesRunColors() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.modifyOne { c in
            c.text = "blue"
            c.runs = [TextRun(start: 0, length: 2, style: 1, color: 0xff0000)]
        }
        try runCommand("RESETSTYLE", on: d)
        XCTAssertEqual(d.one?.runs, [TextRun(start: 0, length: 2, style: 0, color: 0xff0000)])
    }

    func testR067EditingHyperlinkAtCaretUpdatesOnlyThatSpan() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.modifyOne { c in
            c.text = "one and two"
            c.links = [
                TextLink(start: 0, length: 3, internalLink: true, target: "first"),
                TextLink(start: 8, length: 3, internalLink: true, target: "second")
            ]
        }
        d.begin(.offset(9))
        try d.applyHyperlink(target: "last", internalLink: true)
        XCTAssertEqual(d.one?.links, [
            TextLink(start: 0, length: 3, internalLink: true, target: "first"),
            TextLink(start: 8, length: 3, internalLink: true, target: "last")
        ])
    }

    // MARK: - 2. TextNavigation & Reliability R003, R031–R035

    func testEastAsianWidthAndUTF16Conversions() {
        XCTAssertEqual(TreeSheetsTextNavigation.eastAsianWidth("A"), 1)
        XCTAssertEqual(TreeSheetsTextNavigation.eastAsianWidth("中"), 2)
        XCTAssertEqual(TreeSheetsTextNavigation.eastAsianWidth("Ａ"), 2) // Fullwidth A
        XCTAssertEqual(TreeSheetsTextNavigation.eastAsianWidth("α", ambiguousAsWide: false), 1)
        XCTAssertEqual(TreeSheetsTextNavigation.eastAsianWidth("α", ambiguousAsWide: true), 2)

        let sample = "Hi👩‍💻!"
        let scalarCount = sample.unicodeScalars.count
        let utf16Count = sample.utf16.count
        XCTAssertEqual(TreeSheetsTextNavigation.scalarOffset(in: sample, fromUTF16: utf16Count), scalarCount)
        XCTAssertEqual(TreeSheetsTextNavigation.utf16Offset(in: sample, fromScalar: scalarCount), utf16Count)
    }

    func testR035WrappingNarrowColumnPreservesZWJEmojiAndCombiningMarks() {
        for symbol in ["👩‍💻", "a\u{0301}"] {
            let wrapped = TreeSheetsTextNavigation.wrapLines("x" + symbol + "y", limit: 1)
            XCTAssertEqual(wrapped.map(\.text), ["x", symbol, "y"])
        }
    }

    func testR003AndR031WordDeletion() {
        // R003: highlighted cross-word selection deletes only the selection in both directions
        for before in [true, false] {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            d.modifyOne { $0.text = "one two three" }
            d.begin(.offset(1))
            d.editing?.caret.end = 9
            d.eraseText(before: before, word: true)
            XCTAssertEqual(d.one?.text, "ohree")
            XCTAssertEqual(d.editing?.caret.start, 1)
        }

        // R031: mid-word deletion deletes only characters in the requested direction
        for before in [true, false] {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            d.modifyOne { $0.text = "sunflower" }
            d.begin(.offset(3))
            d.eraseText(before: before, word: true)
            XCTAssertEqual(d.one?.text, before ? "flower" : "sun")
        }
    }

    func testR032R033R034VisualLineAndSelectionCaretMovement() throws {
        // R032: Up at start of soft-wrapped line stays inside cell editor
        let d1 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 5))
        d1.modifyOne { $0.text = "abcdefghij" }
        d1.begin(.offset(5))
        try runCommand("UP", on: d1, width: 5)
        XCTAssertEqual(d1.editing?.caret.start, 0)

        // R033: Shift+Down selects to same column on next visual line
        let d2 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 5))
        d2.modifyOne { $0.text = "Alpha Bravo" }
        d2.begin(.offset(2))
        try runCommand("SDOWN", on: d2, width: 5)
        XCTAssertEqual(d2.editing?.caret.start, 2)
        XCTAssertEqual(d2.editing?.caret.end, 8)

        // R034: backward selection followed by Shift+End preserves fixed anchor
        let d3 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 5))
        d3.modifyOne { $0.text = "abcdefghi" }
        d3.begin(.offset(5))
        try runCommand("SLEFT", on: d3, width: 5)
        try runCommand("SLEFT", on: d3, width: 5)
        try runCommand("SEND", on: d3, width: 5)
        XCTAssertEqual(d3.editing?.caret.start, 5)
        XCTAssertEqual(d3.editing?.caret.end, 9)
    }

    // MARK: - 3. Formulas & Program (R009, R010, R011, R044, R045, R046, R091, R095)

    func testFormulasExpressionsSubsetsAndTextFunctions() throws {
        var s = Sheet.makeEmpty(cols: 3, rows: 2)
        // Table at [0] named "Sales" with 2x2 subgrid
        var sales = Cell(text: "Sales")
        var salesGrid = try Grid(cols: 2, rows: 2)
        salesGrid[0, 0].text = "10"
        salesGrid[1, 0].text = "20"
        salesGrid[0, 1].text = "30"
        salesGrid[1, 1].text = "=TITLE() & ' OK'"
        salesGrid[1, 1].type = 6
        sales.grid = salesGrid
        s.root.grid!.cells[0] = sales

        s.root.grid!.cells[1] = Cell(text: "=SUM(SUBSET(Sales, 0-1, 0)) + MID('abcdef', 2, 3) & ''", type: 6)
        // Wait: MID('abcdef', 2, 3) is 'bcd' -> non-numeric in '+' -> #VALUE!; test valid arithmetic & text separately
        s.root.grid!.cells[1] = Cell(text: "=SUM(SUBSET(Sales, 0-1, 0)) + 5", type: 6)
        s.root.grid!.cells[2] = Cell(text: "=SUBSTITUTE(UPPER(TRIM('  hi_world  ')), '_', '-') & '-' & MID('abcdef', 2, 3)", type: 6)
        s.root.grid!.cells[3] = Cell(text: "=1/0", type: 6)
        // Mutual cycle between [4] and [5]
        var cycA = Cell(text: "A", grid: try Grid(cols: 1, rows: 1))
        cycA.grid!.cells[0] = Cell(text: "=B", type: 6)
        var cycB = Cell(text: "B", grid: try Grid(cols: 1, rows: 1))
        cycB.grid!.cells[0] = Cell(text: "=A", type: 6)
        s.root.grid!.cells[4] = cycA
        s.root.grid!.cells[5] = cycB

        let evaluated = TreeSheetsFormulas.evaluateAll(in: s)
        XCTAssertEqual(evaluated[[0, 3]], "Sales OK")
        XCTAssertEqual(evaluated[[1]], "35")
        XCTAssertEqual(evaluated[[2]], "HI-WORLD-bcd")
        XCTAssertEqual(evaluated[[3]], "#DIV/0!")
        XCTAssertEqual(evaluated[[4, 0]], "#CYCLE!")
        XCTAssertEqual(evaluated[[5, 0]], "#CYCLE!")
    }

    func testR009ScientificExponentFormatting() {
        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        doc.root.grid!.cells[0] = Cell(text: "=1e30", type: 6)
        let evaluated = TreeSheetsFormulas.evaluateAll(in: doc)
        XCTAssertEqual(Double(evaluated[[0]] ?? ""), 1e30)
    }

    func testR010PendingChildVariableVsUnknownName() throws {
        var doc = Sheet.makeEmpty(cols: 3, rows: 1)
        var assignment = Cell(text: "Totals", type: 2, grid: try Grid(cols: 1, rows: 1))
        assignment.grid!.cells[0].text = "Rent"
        doc.root.grid!.cells[0] = assignment
        doc.root.grid!.cells[1] = Cell(text: "=Rent", type: 6)
        doc.root.grid!.cells[2] = Cell(text: "=Misspelled", type: 6)

        let evaluated = TreeSheetsFormulas.evaluateAll(in: doc)
        XCTAssertEqual(evaluated[[1]], "#N/A")
        XCTAssertEqual(evaluated[[2]], "#NAME?")
    }

    func testR011OverflowSafeAverageAndMedian() {
        for op in ["AVG", "MEDIAN"] {
            XCTAssertEqual(TreeSheetsFormulas.aggregate(op, [1e308, 1e308]), 1e308)
            XCTAssertEqual(TreeSheetsFormulas.aggregate(op, [-1e308, 1e308]), 0)
        }
    }

    func testR044ForwardReferenceToComputedNamedGrid() throws {
        var doc = Sheet.makeEmpty(cols: 2, rows: 1)
        doc.root.grid!.cells[0] = Cell(text: "=SUM(Budget)", type: 6)
        var namedGrid = Cell(text: "='Budget'", type: 6, grid: try Grid(cols: 1, rows: 1))
        namedGrid.grid!.cells[0].text = "12"
        doc.root.grid!.cells[1] = namedGrid

        let evaluated = TreeSheetsFormulas.evaluateAll(in: doc)
        XCTAssertEqual(evaluated[[0]], "12")
    }

    func testR045IntermediateFormulaOverflowDetected() {
        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        doc.root.grid!.cells[0] = Cell(text: "=1/(1e308*1e308)", type: 6)
        let evaluated = TreeSheetsFormulas.evaluateAll(in: doc)
        XCTAssertEqual(evaluated[[0]], "#NUM!")
    }

    func testProgramExecutionAndR046AndR091() throws {
        // Horizontal pipeline: 10 -> * 3 -> X (vardef) -> viewH
        var doc = Sheet.makeEmpty(cols: 5, rows: 1)
        doc.root.grid!.cells[0] = Cell(text: "10", type: 0)
        doc.root.grid!.cells[1] = Cell(text: "*", type: 1)
        doc.root.grid!.cells[2] = Cell(text: "3", type: 0)
        doc.root.grid!.cells[3] = Cell(text: "X", type: 2)
        doc.root.grid!.cells[4] = Cell(text: "", type: 3)
        let res = TreeSheetsProgram.evaluate(in: &doc)
        XCTAssertEqual(res.error, "")
        XCTAssertEqual(res.vars["X"]?.text, "30")
        XCTAssertEqual(doc.root.grid!.cells[4].text, "30")

        // R046: non-numeric operand in `inc` produces `nan`, not `1`
        var nonNumericDoc = Sheet.makeEmpty(cols: 3, rows: 1)
        nonNumericDoc.root.grid!.cells[0] = Cell(text: "absent", type: 0)
        nonNumericDoc.root.grid!.cells[1] = Cell(text: "inc", type: 1)
        nonNumericDoc.root.grid!.cells[2] = Cell(text: "", type: 3)
        let r046 = TreeSheetsProgram.evaluate(in: &nonNumericDoc)
        XCTAssertTrue(!r046.error.isEmpty || nonNumericDoc.root.grid!.cells[2].text == "nan")

        // R091: EXECUTE selects the first failing operation cell
        let errDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        errDoc.doc.root.grid!.cells[0].text = "5"
        errDoc.doc.root.grid!.cells[1] = Cell(text: "unknown", type: 1)
        var opts = EditCommandOptions()
        var reportedError = ""
        opts.message = { reportedError = $0 }
        try TreeSheetsEditCommands.execute("EXECUTE", on: errDoc, options: &opts)
        XCTAssertFalse(reportedError.isEmpty)
        XCTAssertEqual(errDoc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
    }

    func testR095SinglePassFormulaEvaluationCache() {
        var sheet = Sheet.makeEmpty(cols: 8, rows: 1)
        for i in 0..<8 {
            sheet.root.grid!.cells[i] = Cell(text: "=\(i)", type: 6)
        }
        let d = SheetDocument(doc: sheet)
        XCTAssertEqual(d.formulaEvaluationCount, 0)
        let nums = d.gridNumbers(at: [])
        for i in 0..<8 {
            XCTAssertEqual(d.cellDisplayText(at: [i]), "\(i)")
        }
        XCTAssertEqual(nums.count, 8)
        XCTAssertEqual(d.formulaEvaluationCount, 1)
    }

    // MARK: - 4. Grids & Hierarchy (R004, R037, R064, R071, R090, R098, F8 Swap)

    func testR004AndR071FlattenPreservesIndependentRunsAndWidths() throws {
        var s = Sheet.makeEmpty(cols: 1, rows: 1)
        var parent = Cell(text: "Title")
        parent.runs = [TextRun(start: 0, length: 2, style: 2, color: nil)]
        parent.grid = try Grid(cols: 1, rows: 2, defaultWidth: 220)
        s.root.grid!.widths = [140]
        s.root.grid!.cells[0] = parent

        try TreeSheetsGrids.flatten(&s.root)
        let flattened = try XCTUnwrap(s.root.grid)
        XCTAssertEqual(flattened.widths, [140, 220]) // R071
        TreeSheetsRichText.setStyle(&s.root.grid!.cells[0], bit: 1, on: true)
        XCTAssertEqual(s.root.grid!.cells[2].runs.first?.style, 2) // R004
    }

    func testR037NotePreventsAutomaticRowDeletion() {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 2))
        d.doc.root.grid!.cells[0].text = "Title"
        d.doc.root.grid!.cells[0].note = "Still needed"
        d.doc.root.grid!.cells[1].text = "Other"
        d.eraseCells()
        XCTAssertEqual(d.doc.root.grid!.cells.map(\.note), ["Still needed", ""])
    }

    func testHierarchifyAndR090SingleColumnRejection() throws {
        // Valid 2-column table hierarchify
        var owner = Cell()
        var g = try Grid(cols: 2, rows: 3)
        g[0, 0].text = "Fruit"; g[1, 0].text = "Apple"
        g[0, 1].text = "Fruit"; g[1, 1].text = "Pear"
        g[0, 2].text = "Veg";   g[1, 2].text = "Carrot"
        owner.grid = g
        try TreeSheetsGrids.hierarchify(&owner)
        XCTAssertEqual(owner.grid?.cells.map(\.text), ["Fruit", "Veg"])
        XCTAssertEqual(owner.grid?.cells[0].grid?.cells.map(\.text), ["Apple", "Pear"])

        // R090: 1-column list keeps duplicate records with different notes
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 2))
        d.doc.root.grid!.cells[0].text = "Same"
        d.doc.root.grid!.cells[0].note = "0"
        d.doc.root.grid!.cells[1].text = "Same"
        d.doc.root.grid!.cells[1].note = "1"
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        XCTAssertThrowsError(try runCommand("HIFY", on: d))
        XCTAssertEqual(d.doc.root.grid!.cells.map(\.note), ["0", "1"])
    }

    func testR064AndR098SortCalculatedLabelsAndTrackFilteredCells() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 2))
        d.doc.root.grid!.cells[0] = Cell(text: "='Z'", type: 6, note: "remember")
        d.doc.root.grid!.cells[1] = Cell(text: "=UPPER('a')", type: 6)
        try d.applyFilter(.hasNote)
        XCTAssertEqual(d.filtered, Set([[0]]))

        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        try runCommand("SORT", on: d)
        // R098: ordered ['A', 'Z']
        XCTAssertEqual([d.cellDisplayText(at: [0]), d.cellDisplayText(at: [1])], ["A", "Z"])
        // R064: filter followed 'Z' from [0] to [1], and undo restores both
        XCTAssertEqual(d.filtered, Set([[1]]))
        d.undo()
        XCTAssertEqual(d.filtered, Set([[0]]))
        XCTAssertEqual([d.cellDisplayText(at: [0]), d.cellDisplayText(at: [1])], ["Z", "A"])
    }

    func testHierarchySwapF8() throws {
        // Parent list: [ProjectA -> [Urgent], ProjectB -> [Urgent, Later]]
        // Swapping "Urgent" promotes "Urgent" with children [ProjectA, ProjectB]
        var s = Sheet.makeEmpty(cols: 1, rows: 2)
        var projA = Cell(text: "ProjectA", grid: try Grid(cols: 1, rows: 1))
        projA.grid!.cells[0].text = "Urgent"
        var projB = Cell(text: "ProjectB", grid: try Grid(cols: 1, rows: 2))
        projB.grid!.cells[0].text = "Urgent"
        projB.grid!.cells[1].text = "Later"
        s.root.grid!.cells = [projA, projB]
        s.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)

        let nextSel = try TreeSheetsHierarchy.hierarchySwap(in: &s)
        let topTexts = s.root.grid!.cells.map(\.text)
        XCTAssertTrue(topTexts.contains("Urgent"))
        XCTAssertTrue(topTexts.contains("ProjectB"))
        let urgentCell = try XCTUnwrap(s.root.grid!.cells.first(where: { $0.text == "Urgent" }))
        XCTAssertEqual(urgentCell.grid?.cells.map(\.text), ["ProjectA", "ProjectB"])
        XCTAssertEqual(nextSel.w, 1)
    }

    // MARK: - 5. SheetDocument, Transactions, Multi-Selection, Clipboard, Drag, Search & Filter

    func testR001EscapeInFreshlyReopenedCellPreservesPriorEdit() {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.begin(.end)
        d.edit("Accepted")
        d.finish()
        d.begin(.end)
        d.finish(cancel: true)
        XCTAssertEqual(d.one?.text, "Accepted")
        d.undo()
        XCTAssertEqual(d.one?.text, "")
    }

    func testR002FailedTransactionRollsBackWhilePreservingUndoHistory() {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.change {
            d.modifyOne { $0.text = "First operation" }
        }
        let version = d.saveVersion
        XCTAssertThrowsError(
            try d.change({
                d.modifyOne { $0.text = "Intermediate" }
                throw TreeSheetsError.scriptError("Second operation failed")
            }, extendUndo: true)
        )
        XCTAssertEqual(d.one?.text, "First operation")
        XCTAssertEqual(d.saveVersion, version)
        d.undo()
        XCTAssertEqual(d.one?.text, "")
    }

    func testModifiedMarkAndRecoveryDue() {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        XCTAssertFalse(d.dirty)
        XCTAssertEqual(d.modifiedMark, "")
        d.change { d.modifyOne { $0.text = "Changed" } }
        XCTAssertTrue(d.dirty)
        XCTAssertEqual(d.modifiedMark, "*")
        XCTAssertTrue(d.recoveryDue(inactive: true))
        d.markWritten(d.saveVersion, recovery: true)
        XCTAssertEqual(d.modifiedMark, "+")
        XCTAssertFalse(d.recoveryDue(inactive: true))
        d.markWritten(d.saveVersion, recovery: false)
        XCTAssertFalse(d.dirty)
        XCTAssertEqual(d.modifiedMark, "")
    }

    func testMultiSelectionAndR096MixedFormattingState() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.doc.root.grid!.cells[0].style = TextStyleFlags.bold.rawValue
        d.extraSelections = [GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1)]
        XCTAssertEqual(d.styleState(for: .bold), .mixed)
        XCTAssertFalse(d.isCommandChecked("BOLD")) // R096

        // Toggling BOLD when mixed turns BOLD on for all selected cells while preserving multi-selection
        try runCommand("BOLD", on: d)
        XCTAssertEqual(d.styleState(for: .bold), .on)
        XCTAssertTrue(d.isCommandChecked("BOLD"))
        XCTAssertEqual(d.extraSelections.count, 1)
    }

    func testThinSelectionTypingInsertsAndBackspaceDeletesLine() {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        d.doc.root.grid!.cells[0].text = "R0C0"
        d.doc.root.grid!.cells[2].text = "R1C0"
        // Place thin horizontal selection between row 0 and row 1
        d.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        d.typeText("Inserted")
        d.finish()
        XCTAssertEqual(d.doc.root.grid?.rows, 3)
        XCTAssertEqual(d.doc.root.grid?[0, 1].text, "Inserted")

        // Place thin selection after row 1 and Backspace to delete row 1
        d.choose(GridSelection(grid: [], x: 0, y: 2, w: 1, h: 0))
        d.eraseCells(before: true)
        XCTAssertEqual(d.doc.root.grid?.rows, 2)
        XCTAssertEqual(d.doc.root.grid?[0, 0].text, "R0C0")
        XCTAssertEqual(d.doc.root.grid?[0, 1].text, "R1C0")
    }

    func testClipboardTilingAndR006R007R026R070() throws {
        // R006: leading tab in clipboard TSV preserves empty first column
        let tsvDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        try TreeSheetsGrids.pasteText(in: tsvDoc, input: "\tTotal")
        XCTAssertEqual(tsvDoc.doc.root.grid?.cells.map(\.text), ["", "Total"])

        // R007: photo heading with caption subgrid survives structured pasteBlock
        var photoTarget = Sheet.makeEmpty(cols: 1, rows: 1)
        var sourceGrid = try Grid(cols: 1, rows: 1)
        sourceGrid.cells[0].image = 0
        sourceGrid.cells[0].grid = try Grid(cols: 1, rows: 1)
        sourceGrid.cells[0].grid!.cells[0].text = "Caption"
        try TreeSheetsGrids.pasteBlock(in: &photoTarget, source: sourceGrid)
        XCTAssertEqual(photoTarget.root.grid?.cells[0].image, 0)
        XCTAssertEqual(photoTarget.root.grid?.cells[0].grid?.cells[0].text, "Caption")

        // R026 & R070: repeated structured paste deduplicates referenced images, skips unused images & unused tags
        let srcDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        let img1 = makeMockPNG(width: 10, height: 10, seed: 1)
        let img2 = makeMockPNG(width: 10, height: 10, seed: 2)
        srcDoc.doc.images = [img1, img2]
        srcDoc.doc.root.grid!.cells[0].image = 0
        srcDoc.doc.root.grid!.cells[0].text = "Used"
        srcDoc.doc.setTag("Used", background: 0x112233, foreground: 0x445566)
        srcDoc.doc.setTag("Unrelated", background: 0x999999, foreground: 0x888888)

        let destDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        destDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2)) // Also tests 2x2 integer-multiple tiling!
        try destDoc.pasteSheet(srcDoc.doc)
        try destDoc.pasteSheet(srcDoc.doc)
        XCTAssertEqual(destDoc.doc.images.count, 1) // R026
        XCTAssertEqual(destDoc.doc.tags.map(\.name), ["Used"]) // R070
        XCTAssertEqual(destDoc.doc.root.grid?.cells.map(\.text), ["Used", "Used", "Used", "Used"])
    }

    func testR036SeparateColumnResizeUndoAndR038DragOperationCell() throws {
        // R036: resizing two different columns can be undone separately, while repeated steps on same column coalesce
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.resize(.width, steps: 1, recursive: false)
        d.resize(.width, steps: 1, recursive: false) // Coalesced on col 0 -> 90
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.resize(.width, steps: 1, recursive: false) // Separate step on col 1 -> 85
        d.undo()
        XCTAssertEqual(d.doc.root.grid?.widths, [90, 80])

        // R038: dragging an operation cell keeps its executable cell type
        let dragDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        dragDoc.doc.root.grid!.cells[0] = Cell(text: "inc", type: 1)
        dragDoc.doc.root.grid!.cells[1].text = "9"
        let moved = try TreeSheetsGrids.dragCell(
            in: dragDoc,
            from: GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1),
            to: GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1),
            copy: false
        )
        XCTAssertTrue(moved)
        XCTAssertEqual(dragDoc.doc.root.grid?.cells.first(where: { $0.text == "inc" })?.type, 1)
    }

    func testR039R047R048R066EditCommandsAndNotes() throws {
        // R039: MARKDATA freezes displayed formula result
        let d1 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d1.modifyOne { $0.text = "=2+3"; $0.type = 6 }
        try runCommand("MARKDATA", on: d1)
        XCTAssertEqual(d1.one?.type, 0)
        XCTAssertEqual(d1.one?.text, "5")

        // R047: collapsing blank cells throws without deleting rows or dirtying document
        let d2 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 3))
        d2.doc.root.grid!.cells[2].text = "outside"
        d2.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        let cleanVer = d2.saveVersion
        d2.markWritten(cleanVer)
        XCTAssertThrowsError(try runCommand("COLLAPSE", on: d2))
        XCTAssertEqual(d2.doc.root.grid?.rows, 3)
        XCTAssertFalse(d2.dirty)

        // R048: typing in a blank cell keeps its deliberately assigned relative text size
        let d3 = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d3.doc.root.grid!.cells[1].text = "neighbor"
        d3.resize(.text, steps: 1, recursive: false)
        let assignedSize = d3.one?.size
        d3.begin(.start)
        d3.edit("First entry")
        XCTAssertEqual(d3.one?.size, assignedSize)

        // R066: confirming an unchanged note keeps clean state
        let d4 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d4.doc.root.grid!.cells[0].note = "Reminder"
        d4.markWritten(d4.saveVersion)
        try d4.setNote("Reminder")
        XCTAssertFalse(d4.dirty)
    }

    func testR049R084R092ImageMatchingViewScaleAndCaretLinks() throws {
        // R049: LINKIMG matches independently scaled copy of the same photo
        let d1 = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        let picA = makeMockPNG(width: 40, height: 30)
        var picB = picA
        picB.scale = 2.0
        d1.doc.images = [picA, picB]
        d1.doc.root.grid!.cells[0].image = 0
        d1.doc.root.grid!.cells[1].image = 1
        try runCommand("LINKIMG", on: d1)
        XCTAssertEqual(d1.doc.selection?.x, 1)

        // R084: resizing display scale inside zoomed child grid leaves overview thumbnail scale unchanged
        var s2 = Sheet.makeEmpty(cols: 1, rows: 1)
        s2.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
        s2.images = [makeMockPNG(width: 480, height: 320)]
        s2.root.grid!.cells[0].grid!.cells[0].image = 0
        s2.view = [0]
        let d2 = SheetDocument(doc: s2)
        let overviewBefore = TreeSheetsPictures.pictureViewScale(d2.doc.images[0], pathDepth: 2, viewDepth: 0)
        let detailBefore = TreeSheetsPictures.pictureViewScale(d2.doc.images[0], pathDepth: 2, viewDepth: 1)
        d2.setPictureDisplayScale(at: [0, 0], percent: 50)
        let updatedImgIdx = try XCTUnwrap(d2.doc.cell(at: [0, 0])?.image)
        let updatedPic = d2.doc.images[updatedImgIdx]
        XCTAssertEqual(TreeSheetsPictures.pictureViewScale(updatedPic, pathDepth: 2, viewDepth: 0), overviewBefore)
        XCTAssertEqual(TreeSheetsPictures.pictureViewScale(updatedPic, pathDepth: 2, viewDepth: 1), detailBefore * 2.0)

        // R092: linkAtCaret returns the link under the active caret when multiple links exist
        let d3 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d3.modifyOne { c in
            c.text = "one two"
            c.links = [
                TextLink(start: 0, length: 3, internalLink: true, target: "one"),
                TextLink(start: 4, length: 3, internalLink: true, target: "two")
            ]
        }
        d3.begin(.offset(5))
        XCTAssertEqual(d3.linkAtCaret().target, "two")
    }

    func testSearchReplaceFilterReliabilityR019ToR025R061ToR065R099() throws {
        // R019: restricted find & replace skip folded subgrids
        var s19 = Sheet.makeEmpty(cols: 2, rows: 1)
        var foldedGroup = Cell(grid: try Grid(cols: 1, rows: 1))
        foldedGroup.grid!.folded = true
        foldedGroup.grid!.cells[0].text = "ticket"
        s19.root.grid!.cells[0] = foldedGroup
        s19.root.grid!.cells[1].text = "ticket"
        let d19 = SheetDocument(doc: s19)
        let hit19 = d19.findNext(term: "ticket", restrictToView: true)
        XCTAssertEqual(hit19, [1])
        d19.replace(mode: .all, term: "ticket", replacement: "done", restrictToView: true)
        XCTAssertEqual(d19.doc.cell(at: [0, 0])?.text, "ticket")
        XCTAssertEqual(d19.doc.cell(at: [1])?.text, "done")

        // R020: find locates displayed formula result
        let d20 = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d20.doc.root.grid!.cells[1] = Cell(text: "=21*2", type: 6)
        XCTAssertEqual(d20.findNext(term: "42"), [1])

        // R021: Unicode case-folding replacement keeps exact offsets ('İ X!')
        let d21 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d21.modifyOne { $0.text = "İ X!" }
        d21.replace(mode: .all, term: "x", replacement: "Y", caseSensitive: false)
        XCTAssertEqual(d21.one?.text, "İ Y!")

        // R022: replace all with no changes preserves clean state and redo history
        let d22 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d22.change { d22.modifyOne { $0.text = "Draft" } }
        d22.undo()
        d22.replace(mode: .all, term: "not present", replacement: "X")
        XCTAssertFalse(d22.dirty)
        XCTAssertFalse(d22.canUndo)
        XCTAssertTrue(d22.canRedo)

        // R023: replacement toggling '=' updates cell type immediately
        let d23 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d23.modifyOne { $0.text = "cost" }
        d23.replace(mode: .all, term: "cost", replacement: "=2+2")
        XCTAssertEqual(d23.cellDisplayText(at: [0]), "4")
        XCTAssertEqual(d23.one?.type, 6)
        d23.replace(mode: .all, term: "=", replacement: "")
        XCTAssertEqual(d23.one?.type, 0)

        // R025 & R062: local calendar day date filter around midnight + reversed date error handling
        let shanghai = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
        let dec3Midnight30 = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 0, minute: 30)))
        let dec4Midnight30 = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 0, minute: 30)))
        let d25 = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d25.doc.root.grid!.cells[0].edited = Int64(dec3Midnight30.timeIntervalSince1970 * 1000)
        d25.doc.root.grid!.cells[1].edited = Int64(dec4Midnight30.timeIntervalSince1970 * 1000)
        try d25.applyFilter(.dateRange(from: "2026-12-03", to: "2026-12-03", timeZone: shanghai))
        XCTAssertEqual(d25.filtered, Set([[0]]))
        XCTAssertThrowsError(try d25.applyFilter(.dateRange(from: "2026-12-15", to: "2026-12-01", timeZone: shanghai)))
        XCTAssertEqual(d25.filtered, Set([[0]])) // R062 preserved prior filter

        // R061: single-cell filter preserves prior filter when no single cell is selected
        d25.choose(nil)
        XCTAssertThrowsError(try d25.applyFilter(.byCellText))
        XCTAssertEqual(d25.filtered, Set([[0]]))

        // R063: tag filter matches formulas displaying the tag
        let d63 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d63.doc.setTag("Approved", background: 100, foreground: 50)
        d63.doc.root.grid!.cells[0] = Cell(text: "='Approved'", type: 6)
        try d63.applyFilter(.tag("Approved"))
        XCTAssertEqual(d63.filtered, Set([[0]]))

        // R065: internal link navigation targets calculated formula title
        let d65 = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d65.doc.root.grid!.cells[1] = Cell(text: "='Report'", type: 6)
        XCTAssertTrue(d65.openInternalLink(target: "Report"))
        XCTAssertEqual(try d65.doc.selectedPath(), [1])

        // R099: finding deeply nested leaf zooms view until text is no longer tiny
        var s99 = Sheet.makeEmpty(cols: 1, rows: 1)
        var deepPath: CellPath = [0]
        for _ in 0..<14 {
            s99.root.modifyCell(at: deepPath) { $0.grid = try! Grid(cols: 1, rows: 1) }
            deepPath.append(0)
        }
        s99.root.modifyCell(at: deepPath) { $0.text = "needle" }
        let d99 = SheetDocument(doc: s99)
        let found99 = d99.findNext(term: "needle")
        XCTAssertEqual(found99, deepPath)
        XCTAssertEqual(d99.visibleTinyMap()[deepPath], false)
    }

    // MARK: - 6. Exchange, HTMLExport & TabLayout

    func testXMLAndOPMLAndDelimitedAndIndentedExchange() throws {
        // R008: classic Mac '\r' indented outline import
        let outlineGrid = try TreeSheetsExchange.indented("Parent\r  Child\rSibling\r")
        XCTAssertEqual(outlineGrid.cells.map(\.text), ["Parent", "Sibling"])
        XCTAssertEqual(outlineGrid.cells[0].grid?.cells[0].text, "Child")

        // R012: wider subsequent XML rows
        let wideXML = try TreeSheetsExchange.fromXML("<grid><row><cell>A</cell></row><row><cell>B</cell><cell>C</cell></row></grid>")
        XCTAssertEqual(wideXML.root.grid?.cells.map(\.text), ["A", "", "B", "C"])

        // R013 & C++ v2.24.14 DTD parity (`upstream/src/document.h:2197-2206`):
        // significant spaces round-trip in plain & rich XML cells + exact C++ XML declaration & internal DTD header
        let spaced = "  North   office  "
        var richSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        richSheet.root.grid!.cells[0].text = spaced
        richSheet.root.grid!.cells[0].color = 0x123456
        richSheet.root.grid!.cells[1].text = spaced
        richSheet.root.grid!.cells[1].runs = [TextRun(start: 2, length: 5, style: 1, color: 0x00ff00)]
        let exportedXML = TreeSheetsExchange.xml(richSheet.root, includeHeader: true)
        XCTAssertTrue(exportedXML.contains("<run stylebits=\"1\" colorfg=\"0x00FF00\">North</run>"))
        XCTAssertTrue(exportedXML.hasPrefix(TreeSheetsExchange.xmlDocumentHeader))
        let roundTrippedXML = try TreeSheetsExchange.fromXML(exportedXML)
        XCTAssertEqual(roundTrippedXML.root.grid?.cells.map(\.text), [spaced, spaced])
        XCTAssertEqual(roundTrippedXML.root.grid?.cells[0].color, 0x123456)
        XCTAssertEqual(roundTrippedXML.root.grid?.cells[1].runs.first?.color, 0x00ff00)

        // R014: XML comment inside rich text excluded from title and run offsets
        let commentXML = try TreeSheetsExchange.fromXML("<cell>A<!--editor note--><run stylebits=\"1\">B</run>C</cell>")
        let c14 = try XCTUnwrap(commentXML.root.grid?.cells[0])
        XCTAssertEqual(c14.text, "ABC")
        XCTAssertEqual(c14.runs.first?.start, 1)

        // R015: regular XML element named `parsererror` is importable
        let peXML = try TreeSheetsExchange.fromXML("<log><parsererror>Corrected</parsererror></log>")
        XCTAssertEqual(peXML.root.grid?.cells[0].text, "Corrected")

        // R051: OPML outline import skips <head>
        let opml = try TreeSheetsExchange.fromXML(
            "<opml version=\"2.0\"><head><title>Board</title></head><body><outline text=\"Budget\"><outline text=\"April\"/></outline><outline text=\"Staff\"/></body></opml>"
        )
        XCTAssertEqual(opml.root.grid?.cells.map(\.text), ["Budget", "Staff"])
        XCTAssertEqual(opml.root.grid?.cells[0].grid?.cells.map(\.text), ["April"])

        // R040: 1-column TSV trailing empty row round-trip
        var tsvGrid = try Grid(cols: 1, rows: 2)
        tsvGrid.cells[0].text = "north"
        let tsvEncoded = TreeSheetsExchange.csv(tsvGrid, separator: "\t")
        let tsvDecoded = try TreeSheetsExchange.delimited(tsvEncoded, separator: "\t")
        XCTAssertEqual(tsvDecoded.cells.map(\.text), ["north", ""])

        // R052: UTF-16 LE & BE BOM TSV decoding
        let sampleTSV = "北京\tB"
        var utf16LE = Data([0xff, 0xfe])
        utf16LE.append(sampleTSV.data(using: .utf16LittleEndian)!)
        let parsedLE = try TreeSheetsExchange.delimited(data: utf16LE, separator: "\t")
        XCTAssertEqual(parsedLE.cells.map(\.text), ["北京", "B"])

        var utf16BE = Data([0xfe, 0xff])
        utf16BE.append(sampleTSV.data(using: .utf16BigEndian)!)
        let parsedBE = try TreeSheetsExchange.delimited(data: utf16BE, separator: "\t")
        XCTAssertEqual(parsedBE.cells.map(\.text), ["北京", "B"])

        // JSON & Markdown outline export
        let jsonOut = try TreeSheetsExchange.exportJSON(opml)
        XCTAssertTrue(jsonOut.contains("\"Budget\""))
        let mdOut = TreeSheetsExchange.exportMarkdown(opml)
        XCTAssertTrue(mdOut.contains("# Budget"))
        XCTAssertTrue(mdOut.contains("## April"))
    }

    func testHTMLExportReliabilityR016R017R018R029R030R073ToR078R081() throws {
        // R016: zoomed outline export uses separate <h1> and <h2> headings
        var s16 = Sheet.makeEmpty(cols: 1, rows: 1)
        s16.root.grid!.cells[0].text = "Quarter"
        s16.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
        s16.root.grid!.cells[0].grid!.cells[0].text = "Revenue"
        let out16 = TreeSheetsHTML.exportHTML(doc: s16, view: [0], mode: .outline)
        XCTAssertTrue(out16.page.contains("<h1>Quarter</h1>"))
        XCTAssertTrue(out16.page.contains("<h2>Revenue</h2>"))

        // R017: HTML clipboard fragment retains alignment inherited from outside selection
        var s17 = Sheet.makeEmpty(cols: 1, rows: 1)
        s17.root.grid!.cells[0].align = 2
        s17.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
        s17.root.grid!.cells[0].grid!.cells[0].text = "Centered"
        s17.root.grid!.cells[0].grid!.cells[0].align = 2
        let out17 = TreeSheetsHTML.exportHTML(
            doc: s17,
            mode: .table,
            settings: HTMLSettings(selection: GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        )
        XCTAssertTrue(out17.fragment.contains("text-align: center;"))

        // R018: relative file link encodes '#' inside filename while preserving real URL fragments
        XCTAssertEqual(TreeSheetsHTML.linkURL("docs/Plan #2.pdf"), "docs/Plan%20%232.pdf")
        XCTAssertEqual(TreeSheetsHTML.linkURL("docs/Plan.pdf#page=2"), "docs/Plan.pdf#page=2")
        XCTAssertEqual(TreeSheetsHTML.linkURL("javascript:alert(1)"), "")

        // R029: tag fill colors on plain and formula cells (0x0000ff native = #FF0000 CSS)
        var s29 = Sheet.makeEmpty(cols: 2, rows: 1)
        s29.root.grid!.cells[0].text = "Ready"
        s29.root.grid!.cells[1] = Cell(text: "='Ready'", type: 6)
        s29.setTag("Ready", background: 0x0000ff, foreground: 0x000000)
        let out29 = TreeSheetsHTML.exportHTML(doc: s29, mode: .table)
        let bgMatches = out29.fragment.components(separatedBy: "background-color: #FF0000;").count - 1
        XCTAssertEqual(bgMatches, 2)

        // R030: zoomed root typography carried into HTML page body
        var s30 = Sheet.makeEmpty(cols: 1, rows: 1)
        s30.root.grid!.cells[0].text = "Heading"
        s30.root.grid!.cells[0].style = 1
        s30.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1, styleCell: s30.root.grid!.cells[0])
        s30.root.grid!.cells[0].grid!.cells[0].text = "Bold"
        let out30 = TreeSheetsHTML.exportHTML(doc: s30, view: [0], mode: .table)
        XCTAssertTrue(out30.page.contains("font-weight: bold"))

        // R073 & R081: resized top-level inline photo dimensions & external sidecar image deduplication
        var s73 = Sheet.makeEmpty(cols: 2, rows: 1)
        var resizedPhoto = makeMockPNG(width: 120, height: 80)
        resizedPhoto.scale = 2.0
        var fullPhoto = resizedPhoto
        fullPhoto.scale = 1.0
        s73.images = [resizedPhoto, fullPhoto]
        s73.root.grid!.cells[0].image = 0
        s73.root.grid!.cells[1].image = 1
        let out73 = TreeSheetsHTML.exportHTML(doc: s73, mode: .tableWithInlineImages)
        XCTAssertTrue(out73.fragment.contains("width=\"60\" height=\"40\""))
        let out81 = TreeSheetsHTML.exportHTML(doc: s73, mode: .tableWithExternalImages)
        XCTAssertEqual(out81.images.count, 1) // R081 deduplicated sidecar images

        // R074: calculated Arabic title automatically aligns right
        var s74 = Sheet.makeEmpty(cols: 1, rows: 1)
        s74.root.grid!.cells[0] = Cell(text: "=TRIM('مرحبا')", type: 6)
        let out74 = TreeSheetsHTML.exportHTML(doc: s74, mode: .table)
        XCTAssertTrue(out74.fragment.contains("text-align: right;"))

        // R075: internal hyperlinks inside copied HTML fragment emit matching #cell0 anchor and id
        var s75 = Sheet.makeEmpty(cols: 2, rows: 1)
        s75.root.grid!.cells[0].text = "go"
        s75.root.grid!.cells[0].links = [TextLink(start: 0, length: 2, internalLink: true, target: "Target")]
        s75.root.grid!.cells[1].text = "Target"
        let out75 = TreeSheetsHTML.exportHTML(
            doc: s75,
            mode: .table,
            settings: HTMLSettings(selection: GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        )
        XCTAssertTrue(out75.fragment.contains("href=\"#cell0\""))
        XCTAssertTrue(out75.fragment.contains("<a id=\"cell0\"></a>"))

        // R076 & R077 & R078: deep nesting font-size floor (>= 6pt), 0pt border spacing, formula ignores expression links
        var s76 = Sheet.makeEmpty(cols: 1, rows: 1)
        var path76: CellPath = [0]
        for depth in 0..<18 {
            s76.root.modifyCell(at: path76) { c in
                c.text = "\(depth)"
                var sub = try! Grid(cols: 1, rows: 1)
                if depth == 0 { sub.spacing = 0 } // R077
                c.grid = sub
            }
            path76.append(0)
        }
        s76.root.modifyCell(at: path76) { c in
            c.type = 6
            c.text = "='1234'"
            c.links = [TextLink(start: 1, length: 2, internalLink: true, target: "0")] // R078
        }
        let out76 = TreeSheetsHTML.exportHTML(doc: s76, mode: .table)
        XCTAssertTrue(out76.fragment.contains("border: 0pt solid")) // R077
        XCTAssertFalse(out76.fragment.contains("font-size: 5pt"))
        XCTAssertFalse(out76.fragment.contains("font-size: 0pt"))
        XCTAssertTrue(out76.fragment.contains("font-size: 6pt")) // R076
        XCTAssertFalse(out76.fragment.contains("<a href=")) // R078
    }

    func testTabLayoutTreeOperationsAndSerialization() throws {
        var layout = TabLayout.group(TabGroup(tabs: ["doc1", "doc2", "doc3"], selected: "doc1"))
        // Move doc3 into a right-hand horizontal split
        layout = layout.moveTab("doc3", to: "doc1", position: .right)
        XCTAssertEqual(layout.groups.count, 2)
        XCTAssertEqual(layout.groups[0].tabs, ["doc1", "doc2"])
        XCTAssertEqual(layout.groups[1].tabs, ["doc3"])

        // Resize split with clamping
        layout = layout.resizeSplit(at: [], fraction: 0.99)
        if case .split(let axis, let fraction, _, _) = layout {
            XCTAssertEqual(axis, .x)
            XCTAssertEqual(fraction, 0.92)
        } else {
            XCTFail("Expected split root")
        }

        // Split second pane vertically with a new tab
        layout = layout.split(targetTabId: "doc3", newTabId: "doc4", axis: .y, leading: true, fraction: 0.4)
        XCTAssertEqual(layout.groups.map(\.tabs), [["doc1", "doc2"], ["doc4"], ["doc3"]])

        // JSON serialize / deserialize round-trip + mapped deduplication
        let json = try layout.serializeString()
        let restored = try XCTUnwrap(TabLayout.deserialize(from: json))
        XCTAssertEqual(restored, layout)

        let mapped = restored.mapped { id in id == "doc2" ? nil : "path/\(id).cts" }
        XCTAssertEqual(mapped?.groups.map(\.tabs), [["path/doc1.cts"], ["path/doc4.cts"], ["path/doc3.cts"]])

        // Closing panes collapses splits cleanly
        let afterClose4 = try XCTUnwrap(restored.closeTab("doc4"))
        XCTAssertEqual(afterClose4.groups.count, 2)
        let afterClose3 = try XCTUnwrap(afterClose4.closeTab("doc3"))
        XCTAssertEqual(afterClose3, .group(TabGroup(tabs: ["doc1", "doc2"], selected: "doc1")))
    }

    // MARK: - 7. Extended Coverage: Tree Subsets, 2D Program Ops, SplitCell, ToggleCheck, Multi-Select & EXIF

    func testTreeSubsetsNestedSubsetsAndAllTextFormulaFunctions() throws {
        var s = Sheet.makeEmpty(cols: 3, rows: 2)
        var dept = Cell(text: "Dept", grid: try Grid(cols: 2, rows: 2))
        dept.grid![0, 0].text = "100"
        dept.grid![1, 0].text = "200"
        dept.grid![0, 1].text = "Team"
        dept.grid![0, 1].grid = try Grid(cols: 1, rows: 2)
        dept.grid![0, 1].grid!.cells[0].text = "50"
        dept.grid![0, 1].grid!.cells[1].text = "70"
        dept.grid![1, 1].text = "300"
        s.root.grid!.cells[0] = dept

        s.root.grid!.cells[1] = Cell(text: "=TREESUM(Dept)", type: 6)
        s.root.grid!.cells[2] = Cell(text: "=SUM(TREESUBSET(Dept, 0-1, 0-1, 1-1))", type: 6)
        s.root.grid!.cells[3] = Cell(text: "=LEN('A🚀B') + COUNT(Dept)", type: 6)
        s.root.grid!.cells[4] = Cell(text: "=LEFT('TreeSheets', 4) & '-' & LOWER(RIGHT('TreeSheets', 6))", type: 6)
        s.root.grid!.cells[5] = Cell(text: "=MIN(Dept) & '/' & MAX(Dept)", type: 6)

        let res = TreeSheetsFormulas.evaluateAll(in: s)
        XCTAssertEqual(res[[1]], "720")
        XCTAssertEqual(res[[2]], "120")
        XCTAssertEqual(res[[3]], "6") // LEN('A🚀B') == 3 scalars + COUNT(Dept) == 3 numeric direct cells
        XCTAssertEqual(res[[4]], "Tree-sheets")
        XCTAssertEqual(res[[5]], "100/300")
    }

    func testProgram2DAggregatesConditionalsGraphTransposeAndClrView() throws {
        var s = Sheet.makeEmpty(cols: 5, rows: 2)
        // Row 0: [2x2 matrix [[1,2],[3,4]]] -> [sum] -> [transpose] -> [M (vardef)] -> [viewH]
        var matCell = Cell(grid: try Grid(cols: 2, rows: 2))
        matCell.grid![0, 0].text = "1"
        matCell.grid![1, 0].text = "2"
        matCell.grid![0, 1].text = "3"
        matCell.grid![1, 1].text = "4"
        s.root.grid![0, 0] = matCell
        s.root.grid![1, 0] = Cell(text: "sum", type: 1)
        s.root.grid![2, 0] = Cell(text: "transpose", type: 1)
        s.root.grid![3, 0] = Cell(text: "RowSums", type: 2)
        s.root.grid![4, 0] = Cell(text: "", type: 3)

        // Row 1: [1] -> [if] -> [4] -> [9] -> [graph -> viewH]
        s.root.grid![0, 1] = Cell(text: "1", type: 0)
        s.root.grid![1, 1] = Cell(text: "if", type: 1)
        s.root.grid![2, 1] = Cell(text: "4", type: 0)
        s.root.grid![3, 1] = Cell(text: "9", type: 0)
        s.root.grid![4, 1] = Cell(text: "", type: 3)

        let d = SheetDocument(doc: s)
        try runCommand("EXECUTE", on: d)
        XCTAssertEqual(d.doc.root.grid?[4, 0].grid?.cols, 2)
        XCTAssertEqual(d.doc.root.grid?[4, 0].grid?.rows, 1)
        XCTAssertEqual(d.doc.root.grid?[4, 0].grid?.cells.map(\.text), ["3", "7"])
        XCTAssertEqual(d.doc.root.grid?[4, 1].text, "4")

        // CLRVIEW clears horizontal & vertical views while preserving their view type
        try runCommand("CLRVIEW", on: d)
        XCTAssertEqual(d.doc.root.grid?[4, 0].type, 3)
        XCTAssertNil(d.doc.root.grid?[4, 0].grid)
        XCTAssertEqual(d.doc.root.grid?[4, 1].text, "")
    }

    func testSplitCellWithSubgridMarkdownReferencesAndToggleCheck() throws {
        var s = Sheet.makeEmpty(cols: 2, rows: 1)
        var target = Cell(text: "HelloWorld", image: 0, grid: try Grid(cols: 1, rows: 1))
        let origId = TreeSheetsNodeContent.ensureNodeId(&target)
        target.grid!.cells[0].text = "Child"
        s.root.grid!.cells[0] = target
        s.root.grid!.cells[1].markdown = "[Sub](treesheets:grid/\(origId))\n![Pic](treesheets:image/\(origId))"

        let d = SheetDocument(doc: s)
        d.begin(.offset(5))
        try runCommand("SPLITCELL", on: d)
        d.finish()

        // Split cell with subgrid places ["Hello", "World"] in [0, 0] and old subgrid in [0, 1]
        XCTAssertEqual(d.doc.cell(at: [0, 0, 0])?.text, "Hello")
        XCTAssertEqual(d.doc.cell(at: [0, 0, 1])?.text, "World")
        XCTAssertEqual(d.doc.cell(at: [0, 1, 0])?.text, "Child")
        let remappedMD = try XCTUnwrap(d.doc.cell(at: [1])?.markdown)
        let holderId = try XCTUnwrap(d.doc.cell(at: [0, 1])?.nodeId)
        let imgHolderId = try XCTUnwrap(d.doc.cell(at: [0, 0, 0])?.nodeId)
        XCTAssertTrue(remappedMD.contains("treesheets:grid/\(holderId)"))
        XCTAssertTrue(remappedMD.contains("treesheets:image/\(imgHolderId)"))

        // TOGGLECHECK cycles: add unchecked -> check -> remove checkbox
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.modifyOne { $0.text = "Task" }
        try runCommand("TOGGLECHECK", on: d)
        XCTAssertEqual(d.one?.text, "☐ Task")
        try runCommand("TOGGLECHECK", on: d)
        XCTAssertEqual(d.one?.text, "☑ Task")
        XCTAssertTrue(d.isCommandChecked("TOGGLECHECK"))
        try runCommand("TOGGLECHECK", on: d)
        XCTAssertEqual(d.one?.text, "Task")
    }

    func testR041R069R072PresetStyleAsyncPictureTargetAndEXIFSwap() throws {
        // R041: preset style on an empty cell persists without requiring text
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        try runCommand("BOLD", on: d)
        try runCommand("UNDERLINE", on: d)
        XCTAssertEqual(d.one?.style, TextStyleFlags([.bold, .underline]).rawValue)

        // R069: asynchronous picture insertion targets the originating cell path even after selection changes
        let originatingPath = try XCTUnwrap(d.onePath)
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.putPicture(makeMockPNG(width: 16, height: 12), targetPath: originatingPath)
        XCTAssertEqual(d.doc.root.grid?.cells.map(\.image), [0, -1])

        // R072: JPEG with EXIF orientation 6 swaps displayed width & height
        let jpegWithExif6: [UInt8] = [
            0xff, 0xd8, // SOI
            // APP1 EXIF little-endian TIFF with tag 0x0112 = 6
            0xff, 0xe1, 0x00, 0x22,
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
            0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00,
            0x01, 0x00,
            0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, 0x06, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00,
            // SOF0 10x6 (height=6, width=10)
            0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x06, 0x00, 0x0a, 0x01, 0x01, 0x11, 0x00,
            0xff, 0xd9
        ]
        let rotatedPic = TreeSheetsCore.Picture(format: .jpeg, scale: 1.0, bytes: Data(jpegWithExif6))
        let dims = TreeSheetsPictures.pixels(rotatedPic)
        XCTAssertEqual(dims.width, 6)
        XCTAssertEqual(dims.height, 10)
    }

    func testMultiSelectionToggleMergeSwapMoveAndHTMLBullets() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 2))
        d.doc.root.grid![0, 0].text = "A"
        d.doc.root.grid![1, 0].text = "B"
        d.doc.root.grid![2, 0].text = "C"

        // Cmd-click toggleSelection adds and removes disjoint cells
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.toggleSelection(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        XCTAssertEqual(d.extraSelections, [GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)])
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))

        // Shift-click merge across two corners creates 3x2 selection
        d.merge(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), GridSelection(grid: [], x: 2, y: 1, w: 1, h: 1))
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 3, h: 2))

        // M+RIGHT swaps cell with right neighbor and moves filter along with it
        d.filtered = Set([[0]])
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCommand("MRIGHT", on: d)
        XCTAssertEqual(d.doc.root.grid?[0, 0].text, "B")
        XCTAssertEqual(d.doc.root.grid?[1, 0].text, "A")
        XCTAssertEqual(d.filtered, Set([[1]]))

        // HTML bullet export (`EXPHTMLB`) & deduplicated selected pictures (`R081`)
        let pic = makeMockPNG(width: 20, height: 10)
        var scaledPic = pic
        scaledPic.scale = 2.0
        d.doc.images = [pic, scaledPic]
        d.doc.root.grid![0, 0].image = 0
        d.doc.root.grid![1, 0].image = 1
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertEqual(d.deduplicatedSelectedPictures().count, 1)

        let bullets = TreeSheetsHTML.exportHTML(doc: d.doc, mode: .bullets)
        XCTAssertTrue(bullets.fragment.contains("<ul"))
        XCTAssertTrue(bullets.fragment.contains("<li>B"))
    }

    // MARK: - Wave 15: Original C++ Filter/Search, Grid Transforms & BiDi/Clipboard Parity

    func testWave15FiltersExactMathLiveExpansionMultiTagAndSearchParity() throws {
        // 1. `ApplyEditFilter` exact index count & tie-breaking (`upstream/src/document.h:4941-4952`)
        var s = Sheet.makeEmpty(cols: 5, rows: 2)
        // All 10 cells share the SAME timestamp -> C++ keeps `i <= 10 * pct / 100`, NOT all 10 cells!
        for i in 0..<10 {
            s.root.grid!.cells[i].text = "C\(i)"
            s.root.grid!.cells[i].edited = 1_700_000_000_000
        }
        let d = SheetDocument(doc: s)
        try d.applyFilter(.recentPercent(10)) // 10 * 10 / 100 = 1 -> indices 0, 1 (2 cells)
        XCTAssertEqual(d.filtered?.count, 2, "FILTER10 on 10 tied cells must keep indices 0..1 (upstream/src/document.h:4949-4950)")
        XCTAssertEqual(d.filtered, Set([[0], [1]]))

        // Distinct timestamps: top 20% of 10 cells -> 10 * 20 / 100 = 2 -> top 3 newest cells (`C9`, `C8`, `C7`)
        for i in 0..<10 {
            d.doc.root.grid!.cells[i].edited = Int64(1_700_000_000_000 + i * 1_000)
        }
        try d.applyFilter(.recentPercent(20))
        XCTAssertEqual(d.filtered, Set([[9], [8], [7]]), "FILTER20 on 10 cells must keep top 3 newest (i <= 2)")

        // Clamp to 1..99 (`upstream/src/document.h:4942`): FILTER50 -> 50%, then FILTERM (+1%) -> 51%, FILTERL (-1%) -> 50%
        try d.applyFilter(.recentPercent(50))
        XCTAssertEqual(d.filtered?.count, 6, "FILTER50 on 10 cells keeps i <= 5 (6 cells)")
        try d.applyFilter(.recentPercent(150)) // clamps to 99 -> 10 * 99 / 100 = 9 -> 10 cells
        XCTAssertEqual(d.filtered?.count, 10)
        try d.applyFilter(.lessRecent) // 98 -> 10 * 98 / 100 = 9 -> 10 cells
        try d.applyFilter(.recentPercent(1)) // 10 * 1 / 100 = 0 -> 1 cell (newest `C9`)
        XCTAssertEqual(d.filtered, Set([[9]]))
        try d.applyFilter(.lessRecent) // clamped at 1 -> still 1 cell
        XCTAssertEqual(d.filtered, Set([[9]]))

        // 2. `RecomputeFilteredDisplay` (`upstream/src/document.h:2962-2979, 4887-4915`):
        //    Raw matches stay separate from expanded display so toggling `showRows` / `showSubgrids` is idempotent,
        //    AND row-expanded sibling subgrids also expand when both `showRows` and `showSubgrids` are on!
        var expSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        expSheet.root.grid!.cells[0].text = "MatchMe"
        expSheet.root.grid!.cells[1].text = "RowSibling"
        var siblingSub = try Grid(cols: 1, rows: 1)
        siblingSub.cells[0].text = "SiblingChild"
        expSheet.root.grid!.cells[1].grid = siblingSub
        expSheet.root.grid!.cells[2].text = "OtherRowA"
        expSheet.root.grid!.cells[3].text = "OtherRowB"
        let expDoc = SheetDocument(doc: expSheet)

        try expDoc.applyFilter(.search(term: "MatchMe", caseSensitive: true))
        XCTAssertEqual(expDoc.filteredRaw, Set([[0]]))
        XCTAssertEqual(expDoc.filtered, Set([[0]]))

        // Toggle `showRows = true` live without re-running filter
        expDoc.recomputeFilteredDisplay(options: FilterOptions(showSubgrids: false, showRows: true))
        XCTAssertEqual(expDoc.filtered, Set([[0], [1]]), "showRows must reveal entire matching row")
        XCTAssertEqual(expDoc.filteredRaw, Set([[0]]), "filteredRaw must stay untouched by display expansion")

        // Toggle BOTH `showRows = true` AND `showSubgrids = true`: row sibling `[1]`'s subgrid `[1, 0]` must expand too!
        expDoc.recomputeFilteredDisplay(options: FilterOptions(showSubgrids: true, showRows: true))
        XCTAssertEqual(expDoc.filtered, Set([[0], [1], [1, 0]]), "upstream/src/document.h:4906-4907: subgrid of row-shown sibling must expand")

        // Toggle both back off -> collapses cleanly back to raw match `[0]`!
        expDoc.recomputeFilteredDisplay(options: FilterOptions(showSubgrids: false, showRows: false))
        XCTAssertEqual(expDoc.filtered, Set([[0]]))

        // 3. `FILTERUNION` (`upstream/src/document.h:4927-4933`) unions `filteredRaw` across filters
        try expDoc.applyFilter(
            .search(term: "OtherRowB", caseSensitive: true),
            options: FilterOptions(union: true, showSubgrids: false, showRows: false)
        )
        XCTAssertEqual(expDoc.filteredRaw, Set([[0], [3]]))
        XCTAssertEqual(expDoc.filtered, Set([[0], [3]]))

        // 4. `FILTERS` respects `caseSensitive` AND `restrictToView` (`upstream/src/document.h:4960-4962`)
        var scopedSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        scopedSheet.root.grid!.cells[0].text = "Alpha"
        var sub = try Grid(cols: 2, rows: 1)
        sub.cells[0].text = "alpha"
        sub.cells[1].text = "Beta"
        scopedSheet.root.grid!.cells[1].text = "Container"
        scopedSheet.root.grid!.cells[1].grid = sub
        let scopedDoc = SheetDocument(doc: scopedSheet)
        scopedDoc.doc.view = [1] // zoomed into `Container`

        try scopedDoc.applyFilter(.search(term: "ALPHA", caseSensitive: false), restrictToView: true)
        XCTAssertEqual(scopedDoc.filtered, Set([[1, 0]]), "FILTERS with restrictToView must exclude [0] outside current view")
        try scopedDoc.applyFilter(.search(term: "ALPHA", caseSensitive: true), restrictToView: true)
        XCTAssertEqual(scopedDoc.filtered, Set([]), "Case-sensitive FILTERS must not match lowercase 'alpha'")

        // 5. Multi-tag filter (`A_FILTERBYTAGS`, `upstream/src/document.h:2940-2957`)
        var tagSheet = Sheet.makeEmpty(cols: 3, rows: 1)
        tagSheet.setTag("Bug", background: 0xffe0e0, foreground: 0xcc0000)
        tagSheet.setTag("Urgent", background: 0xfff3cc, foreground: 0x996600)
        tagSheet.setTag("Done", background: 0xe0ffe0, foreground: 0x008800)
        tagSheet.root.grid!.cells[0].text = "Bug"
        tagSheet.root.grid!.cells[1].text = "Done"
        tagSheet.root.grid!.cells[2].text = "Urgent"
        let tagDoc = SheetDocument(doc: tagSheet)
        try tagDoc.applyFilter(.tags(["Bug", "Urgent"]))
        XCTAssertEqual(tagDoc.filtered, Set([[0], [2]]), "Multi-tag filter must match cells with ANY selected tag")

        // 6. `FILTERMATCHNEXT` unfolds folded ancestors & zooms tiny matches (`upstream/src/document.h:3974-3982`)
        var deepSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        var innerSub = try Grid(cols: 1, rows: 1)
        innerSub.cells[0].text = "HiddenMatch"
        innerSub.cells[0].size = 8
        innerSub.folded = true
        deepSheet.root.grid!.cells[0].text = "Folder"
        deepSheet.root.grid!.cells[0].grid = innerSub
        let deepDoc = SheetDocument(doc: deepSheet)
        var tinyOpts = ViewOptions()
        tinyOpts.baseSize = 12.0
        try deepDoc.applyFilter(.search(term: "HiddenMatch", caseSensitive: true), viewOptions: tinyOpts)
        deepDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let jumped = try deepDoc.applyFilter(.nextMatch, viewOptions: tinyOpts)
        XCTAssertEqual(jumped, [0, 0])
        XCTAssertEqual(deepDoc.onePath, [0, 0])
        XCTAssertEqual(deepDoc.doc.cell(at: [0])?.grid?.folded, false, "FILTERMATCHNEXT must unfold folded parent")
        XCTAssertEqual(deepDoc.doc.view, [0], "FILTERMATCHNEXT must zoom tiny filtered match into legible view")
    }

    func testWave15GridTransformsBiDiNavigationAndPasteStyleParity() throws {
        // 1. `DELGRID` rejects selection without subgrids (`upstream/src/document.h:3611-3624`)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        d.doc.root.grid!.cells[0].text = "Plain"
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runCommand("DELGRID", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
        }
        d.doc.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
        try runCommand("DELGRID", on: d)
        XCTAssertNil(d.doc.root.grid!.cells[0].grid)

        // 2. `SORT` / `SORTD` rejects `s.w != 1 && s.h <= 1` (`upstream/src/document.h:4335-4345`)
        //    and preserves stable order on equal keys (`upstream/src/grid.h:1276`)
        let sortDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 3))
        sortDoc.doc.root.grid![0, 0].text = "Same"
        sortDoc.doc.root.grid![1, 0].text = "Same"
        sortDoc.doc.root.grid![0, 1].text = "Alpha"
        sortDoc.doc.root.grid![1, 1].text = "First"
        sortDoc.doc.root.grid![0, 2].text = "Same"
        sortDoc.doc.root.grid![1, 2].text = "Same"
        sortDoc.doc.root.grid![0, 0].note = "row0"
        sortDoc.doc.root.grid![0, 2].note = "row2"
        sortDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try runCommand("SORT", on: sortDoc))
        sortDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 3))
        try runCommand("SORT", on: sortDoc)
        XCTAssertEqual(sortDoc.doc.root.grid![0, 0].text, "Alpha")
        XCTAssertEqual(sortDoc.doc.root.grid![0, 1].note, "row0", "Stable sort must preserve relative order of equal rows")
        XCTAssertEqual(sortDoc.doc.root.grid![0, 2].note, "row2")

        // 3. `LEFT` on `(0,0)` horizontal thin line & `UP` on `(0,0)` vertical thin line in subgrid exit to parent (`upstream/src/document.h:3198-3204`)
        var subSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        subSheet.root.grid!.cells[0].grid = try Grid(cols: 2, rows: 2)
        let subDoc = SheetDocument(doc: subSheet)
        subDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 0)) // top thin line at (0,0)
        try runCommand("LEFT", on: subDoc)
        XCTAssertEqual(subDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "LEFT on top (0,0) thin line must exit to parent cell")
        subDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 0, h: 1)) // leftmost thin line at (0,0)
        try runCommand("UP", on: subDoc)
        XCTAssertEqual(subDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), "UP on leftmost (0,0) thin line must exit to parent cell")

        // 4. `ENTERGRID` on a thin line expands + creates subgrid in ONE atomic undo step (`upstream/src/document.h:3311-3336`)
        let egDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        egDoc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0)) // bottom thin line
        try runCommand("ENTERGRID", on: egDoc)
        XCTAssertEqual(egDoc.doc.root.grid?.rows, 2)
        XCTAssertEqual(egDoc.doc.selection, GridSelection(grid: [2], x: 0, y: 0, w: 1, h: 1))
        egDoc.undo()
        XCTAssertEqual(egDoc.doc.root.grid?.rows, 1, "Single undo must revert thin-line ENTERGRID atomically")

        // 5. `COLLAPSE` preserves rich-text runs on the first cell (`upstream/src/document.h:3158-3186`)
        let colDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        colDoc.doc.root.grid![0, 0].text = "Lead"
        colDoc.doc.root.grid![0, 0].runs = [TextRun(start: 0, length: 4, style: TextStyleFlags.bold.rawValue)]
        colDoc.doc.root.grid![1, 0].text = "Tail"
        colDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runCommand("COLLAPSE", on: colDoc)
        XCTAssertEqual(colDoc.doc.root.grid?.cols, 1)
        XCTAssertEqual(colDoc.doc.root.grid?[0, 0].text, "Lead Tail")
        XCTAssertEqual(colDoc.doc.root.grid?[0, 0].runs.first?.style, TextStyleFlags.bold.rawValue)

        // 6. `TRANSPOSE` remaps `filtered` and `filteredRaw` inside selected subgrid (`upstream/src/document.h:3789-3803`)
        var trSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        var trSub = try Grid(cols: 2, rows: 3)
        trSub.cells[1].text = "Target" // (x: 1, y: 0) -> after transpose (x: 0, y: 1) -> index 1 * 3 + 0 = 3
        trSheet.root.grid!.cells[0].grid = trSub
        let trDoc = SheetDocument(doc: trSheet)
        try trDoc.applyFilter(.search(term: "Target", caseSensitive: true))
        XCTAssertEqual(trDoc.filtered, Set([[0, 1]]))
        trDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCommand("TRANSPOSE", on: trDoc)
        XCTAssertEqual(trDoc.doc.cell(at: [0, 3])?.text, "Target")
        XCTAssertEqual(trDoc.filtered, Set([[0, 3]]))
        XCTAssertEqual(trDoc.filteredRaw, Set([[0, 3]]))

        // 7. BiDi visual caret navigation (`upstream/src/bidi.h`, `text.h:791-830`, `selection.h:281-297`)
        //    Pure Hebrew RTL "שלום" (4 scalars: logical 0..4, visually right-to-left):
        //    At logical 0 (visual rightmost), pressing LEFT moves visually left -> logical 1!
        //    At logical 2, pressing RIGHT moves visually right -> logical 1!
        let hebrew = "שלום"
        let hebrewScalars = Array(hebrew.unicodeScalars)
        let para = TreeSheetsBidi.analyze(hebrewScalars)
        XCTAssertFalse(para.isEmpty)
        XCTAssertEqual(para.base, 1, "Hebrew paragraph must resolve to RTL base level 1 (upstream/src/bidi.h:206-212)")
        XCTAssertEqual(TreeSheetsBidi.mirror(0x28), 0x29, "bidi::Mirror('(') == ')'")

        var rtlCaret = Caret(start: 0, end: 0)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: hebrew, caret: &rtlCaret, command: "LEFT", width: 80))
        XCTAssertEqual(rtlCaret.start, 1, "LEFT in RTL text must step visually left (logical +1)")
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: hebrew, caret: &rtlCaret, command: "LEFT", width: 80))
        XCTAssertEqual(rtlCaret.start, 2)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: hebrew, caret: &rtlCaret, command: "RIGHT", width: 80))
        XCTAssertEqual(rtlCaret.start, 1, "RIGHT in RTL text must step visually right (logical -1)")

        // ArrowKeyCollapse on RTL selection [1, 3): visually `1` is to the RIGHT of `3`, so LEFT collapses to `3` and RIGHT collapses to `1`!
        var collapseLeft = Caret(start: 1, end: 3)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: hebrew, caret: &collapseLeft, command: "LEFT", width: 80))
        XCTAssertEqual(collapseLeft.start, 3, "LEFT on RTL selection [1, 3) collapses to visual-left end (logical 3)")
        var collapseRight = Caret(start: 1, end: 3)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: hebrew, caret: &collapseRight, command: "RIGHT", width: 80))
        XCTAssertEqual(collapseRight.start, 1, "RIGHT on RTL selection [1, 3) collapses to visual-right end (logical 1)")

        // `SCUP` / `SCDOWN` in text edit mode are no-ops (`upstream/src/document.h:3248-3250`)
        var scCaret = Caret(start: 2, end: 2)
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: "Line1 Line2", caret: &scCaret, command: "SCUP", width: 6))
        XCTAssertEqual(scCaret, Caret(start: 2, end: 2))
        XCTAssertTrue(TreeSheetsTextNavigation.moveCaret(in: "Line1 Line2", caret: &scCaret, command: "SCDOWN", width: 6))
        XCTAssertEqual(scCaret, Caret(start: 2, end: 2))

        // 8. `PASTESTYLE` copies `note` and remaps `image` (`upstream/src/grid.h:1547-1557`)
        let srcDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        let pic = makeMockPNG(width: 12, height: 12)
        srcDoc.doc.images = [pic]
        srcDoc.doc.root.grid![0, 0].background = 0xffeeaa
        srcDoc.doc.root.grid![0, 0].color = 0x112233
        srcDoc.doc.root.grid![0, 0].style = TextStyleFlags.italic.rawValue
        srcDoc.doc.root.grid![0, 0].note = "CopiedStyleNote"
        srcDoc.doc.root.grid![0, 0].image = 0
        srcDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let copied = try srcDoc.copySelection()

        let dstDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        dstDoc.doc.root.grid![0, 0].text = "KeepMyText"
        dstDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try dstDoc.pasteStyle(from: copied.sheet)
        XCTAssertEqual(dstDoc.doc.root.grid?[0, 0].text, "KeepMyText")
        XCTAssertEqual(dstDoc.doc.root.grid?[0, 0].background, 0xffeeaa)
        XCTAssertEqual(dstDoc.doc.root.grid?[0, 0].style, TextStyleFlags.italic.rawValue)
        XCTAssertEqual(dstDoc.doc.root.grid?[0, 0].note, "CopiedStyleNote", "PASTESTYLE must copy note (upstream/src/grid.h:1555)")
        XCTAssertEqual(dstDoc.doc.root.grid?[0, 0].image, 0, "PASTESTYLE must remap and copy image (upstream/src/grid.h:1554)")
        XCTAssertEqual(dstDoc.doc.images.count, 1)

        // 9. `COPYCT` continuous text copy with and without `FLATCOPY` (`upstream/src/document.h:1181-1196`)
        var ctSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        ctSheet.root.grid![0, 0].text = "One"
        var ctSub = try Grid(cols: 1, rows: 1)
        ctSub.cells[0].text = "Nested"
        ctSheet.root.grid![0, 0].grid = ctSub
        ctSheet.root.grid![1, 0].text = "Two"
        let ctDoc = SheetDocument(doc: ctSheet)
        ctDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        let ctFull = try ctDoc.copySelection(mode: .continuousText)
        XCTAssertEqual(ctFull.text, "One Nested Two ")
        let ctFlat = try ctDoc.copySelection(mode: .continuousText, flatHidden: { _, _ in false })
        XCTAssertEqual(ctFlat.text, "One Two ", "COPYCT with FLATCOPY must skip nested subgrid cells")
    }

    func testWave16UpstreamCppCommandsUndoCapDirtyLifecycleAndLCAMerge() throws {
        // 1. Shift+Click LCA merge across arbitrary nesting depths & thin-endpoint safety (`upstream/src/selection.h:106-125`)
        var lcaSheet = Sheet.makeEmpty(cols: 3, rows: 1)
        var sub0 = try Grid(cols: 2, rows: 1)
        var grand01 = try Grid(cols: 1, rows: 2)
        grand01.cells[0].text = "G0"
        grand01.cells[1].text = "G1"
        sub0.cells[0].text = "S00"
        sub0.cells[1].text = "S01"
        sub0.cells[1].grid = grand01
        lcaSheet.root.grid![0, 0].text = "Top0"
        lcaSheet.root.grid![0, 0].grid = sub0
        lcaSheet.root.grid![1, 0].text = "Top1"
        var sub2 = try Grid(cols: 1, rows: 1)
        sub2.cells[0].text = "S20"
        lcaSheet.root.grid![2, 0].text = "Top2"
        lcaSheet.root.grid![2, 0].grid = sub2

        let lcaDoc = SheetDocument(doc: lcaSheet)
        // Ancestor [0] merged with grandchild [0, 1, 1] -> resolves to [0] in root grid
        lcaDoc.merge(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), GridSelection(grid: [0, 1], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(lcaDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        // Reverse order: grandchild [0, 1, 1] merged with ancestor [0] -> resolves to [0]
        lcaDoc.merge(GridSelection(grid: [0, 1], x: 0, y: 1, w: 1, h: 1), GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(lcaDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        // Cousins across different depths: [0, 1, 0] (depth 3) and [2, 0] (depth 2) -> spans [0..2] in root grid
        lcaDoc.merge(GridSelection(grid: [0, 1], x: 0, y: 0, w: 1, h: 1), GridSelection(grid: [2], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(lcaDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 3, h: 1))
        // Same-subtree different depths: [0, 0] (depth 2) and [0, 1, 1] (depth 3) -> spans [0..1] inside grid [0]
        lcaDoc.merge(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1), GridSelection(grid: [0, 1], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(lcaDoc.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 2, h: 1))
        // Thin right-edge selection must NOT produce an out-of-bounds merge
        let prevSel = lcaDoc.doc.selection
        lcaDoc.merge(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1), GridSelection(grid: [], x: 3, y: 0, w: 0, h: 1))
        XCTAssertEqual(lcaDoc.doc.selection, prevSel, "Thin endpoint in merge must be ignored")

        // 2. `V_GS..H_LS` & `TEXTGRID` (`upstream/src/document.h:3505-3515, 4084-4096`)
        var laySheet = Sheet.makeEmpty(cols: 2, rows: 1)
        var laySub = try Grid(cols: 1, rows: 1)
        laySub.cells[0].text = "Nested"
        laySheet.root.grid![0, 0].text = "A"
        laySheet.root.grid![0, 0].grid = laySub
        laySheet.root.grid![1, 0].text = "B"
        let layDoc = SheetDocument(doc: laySheet)
        // Selecting all cells in root and running H_LS sets owner.draw = 2 (`document.h:4090`) and recurses into subgrid
        layDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runCommand("H_LS", on: layDoc)
        XCTAssertEqual(layDoc.doc.root.draw, 2, "selected.IsAll() must update owner drawstyle (upstream/src/document.h:4090)")
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].draw, 2)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].vertical, false)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].grid!.cells[0].draw, 2, "layrender defaults to recursive (upstream/src/document.h:4087)")
        // Shift (`options.recursive == true`) applies non-recursively to direct selection only (`document.h:4087`)
        layDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        var shiftOpts = EditCommandOptions(recursive: true)
        _ = try TreeSheetsEditCommands.execute("V_BS", on: layDoc, options: &shiftOpts)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].draw, 1)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].vertical, true)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].grid!.cells[0].draw, 2, "Shift+layrender must NOT recurse into nested subgrids")
        // TEXTGRID toggles vertical orientation cleanly and rejects thin selections (`document.h:4085`)
        try runCommand("TEXTGRID", on: layDoc)
        XCTAssertEqual(layDoc.doc.root.grid![0, 0].vertical, false)
        layDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        XCTAssertThrowsError(try runCommand("TEXTGRID", on: layDoc))

        // 3. `BORD0..BORD5` (`upstream/src/document.h:3493-3503`, `grid.h:859`)
        layDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCommand("BORD0", on: layDoc)
        XCTAssertEqual(layDoc.doc.root.grid?.spacing, 1)
        try runCommand("BORD5", on: layDoc)
        XCTAssertEqual(layDoc.doc.root.grid?.spacing, 6)
        layDoc.undo()
        XCTAssertEqual(layDoc.doc.root.grid?.spacing, 1)

        // 4. `TAGADD` / `TAGREMOVE` empty/duplicate/no-op undo hygiene (`upstream/src/document.h:3774-3787`)
        let tagDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        tagDoc.doc.root.grid![0, 0].text = ""
        tagDoc.doc.root.grid![1, 0].text = "Important"
        tagDoc.markWritten(tagDoc.saveVersion, recovery: false)
        XCTAssertFalse(tagDoc.dirty)
        tagDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCommand("TAGADD", on: tagDoc)
        XCTAssertFalse(tagDoc.dirty, "TAGADD on empty cell must not mark document dirty or push no-op undo")
        XCTAssertFalse(tagDoc.canUndo)
        tagDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        try runCommand("TAGADD", on: tagDoc)
        XCTAssertTrue(tagDoc.dirty)
        XCTAssertEqual(tagDoc.doc.tags.map(\.name), ["Important"])
        let revAfterAdd = tagDoc.revision
        try runCommand("TAGADD", on: tagDoc)
        XCTAssertEqual(tagDoc.revision, revAfterAdd, "Duplicate identical TAGADD must not push redundant undo snapshot")
        tagDoc.undo()
        XCTAssertTrue(tagDoc.doc.tags.isEmpty)
        XCTAssertFalse(tagDoc.dirty, "Undoing TAGADD back to saved state must clear dirty")
        try runCommand("TAGREMOVE", on: tagDoc)
        XCTAssertFalse(tagDoc.dirty, "TAGREMOVE when tag is absent must be a clean no-op")

        // 5. `IMAGER` clears direct selected images with undo (`upstream/src/document.h:3469-3476`, `grid.h:1559`)
        let imgDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        imgDoc.doc.images = [makeMockPNG(width: 8, height: 8)]
        var imgSub = try Grid(cols: 1, rows: 1)
        imgSub.cells[0].image = 0
        imgDoc.doc.root.grid![0, 0].image = 0
        imgDoc.doc.root.grid![0, 0].grid = imgSub
        imgDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCommand("IMAGER", on: imgDoc)
        XCTAssertEqual(imgDoc.doc.root.grid![0, 0].image, -1)
        XCTAssertEqual(imgDoc.doc.root.grid![0, 0].grid!.cells[0].image, 0, "IMAGER clears direct selection non-recursively (grid.h:1559)")
        imgDoc.undo()
        XCTAssertEqual(imgDoc.doc.root.grid![0, 0].image, 0)

        // 6. `HSWAP` edge cases: empty cell, 2D grid, same-name parent infinite-loop guard (`upstream/src/document.h:3931-3950`, `grid.h:1318`)
        var hswapSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        var loopChild = try Grid(cols: 1, rows: 1)
        loopChild.cells[0].text = "Echo"
        hswapSheet.root.grid![0, 0].text = "Echo"
        hswapSheet.root.grid![0, 0].grid = loopChild
        hswapSheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let swappedSel = try TreeSheetsHierarchy.hierarchySwap(in: &hswapSheet)
        XCTAssertEqual(swappedSel, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(hswapSheet.root.grid?[0, 0].text, "Echo", "Same-name ancestor HSWAP must terminate cleanly (grid.h:1318)")

        var emptyHswapSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        emptyHswapSheet.root.grid![0, 0].grid = try Grid(cols: 1, rows: 1)
        emptyHswapSheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        XCTAssertThrowsError(try TreeSheetsHierarchy.hierarchySwap(in: &emptyHswapSheet))

        // 7. Undo stack cap (100), saved-state dirty clearing, and redo clearing on new mutation (`upstream/src/document.h:4405, 4460-4471, 4637-4640`)
        let undoDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        undoDoc.markWritten(undoDoc.saveVersion, recovery: false)
        XCTAssertEqual(undoDoc.modifiedMark, "")

        // Edit 1, save, Edit 2 -> undo returns to Edit 1 (clean!), undo to 0 (dirty!), redo to Edit 1 (clean!)
        undoDoc.change { undoDoc.doc.root.grid![0, 0].text = "v1" }
        XCTAssertEqual(undoDoc.modifiedMark, "*")
        undoDoc.markWritten(undoDoc.saveVersion, recovery: false)
        XCTAssertFalse(undoDoc.dirty)
        XCTAssertEqual(undoDoc.modifiedMark, "")

        undoDoc.change { undoDoc.doc.root.grid![0, 0].text = "v2" }
        XCTAssertTrue(undoDoc.dirty)
        undoDoc.undo()
        XCTAssertEqual(undoDoc.doc.root.grid![0, 0].text, "v1")
        XCTAssertFalse(undoDoc.dirty, "Undoing back to exact saved revision must clear dirty")
        XCTAssertEqual(undoDoc.modifiedMark, "")
        XCTAssertTrue(undoDoc.canRedo)

        undoDoc.undo()
        XCTAssertEqual(undoDoc.doc.root.grid![0, 0].text, "")
        XCTAssertTrue(undoDoc.dirty, "Undoing past saved state must be dirty again")

        undoDoc.redo()
        XCTAssertEqual(undoDoc.doc.root.grid![0, 0].text, "v1")
        XCTAssertFalse(undoDoc.dirty, "Redoing back to exact saved revision must clear dirty")

        // New mutation clears redo stack (`document.h:4405`)
        XCTAssertTrue(undoDoc.canRedo)
        undoDoc.change { undoDoc.doc.root.grid![0, 0].text = "v2-branch" }
        XCTAssertFalse(undoDoc.canRedo, "New mutation must clear redo stack")

        // Undo cap at 100 entries (`SheetDocument.swift:389`)
        for i in 1...115 {
            undoDoc.change { undoDoc.doc.root.grid![0, 0].text = "step-\(i)" }
        }
        var undoSteps = 0
        while undoDoc.canUndo {
            undoDoc.undo()
            undoSteps += 1
        }
        XCTAssertEqual(undoSteps, 100, "Undo stack must cap at exactly 100 entries")
        XCTAssertTrue(undoDoc.dirty, "Once saved state is evicted past the 100-step undo cap, document remains dirty")
    }
}

