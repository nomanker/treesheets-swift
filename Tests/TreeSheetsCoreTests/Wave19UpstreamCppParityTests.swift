import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 19 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`
/// (`upstream/src/document.h`, `grid.h`, `cell.h`, `selection.h`, `text.h`, `encryption.h`, `system.h`).
final class Wave19UpstreamCppParityTests: XCTestCase {

    // MARK: - 1. Document::Key(), ThinExpand, Multi-Cell Wrap, Neighbor Size, ENTERCELL* & Delete/Backspace

    func testKeyTypingThinExpansionMultiCellWrapNeighborSizeEnterAndDeleteParity() throws {
        // 1a. Thin-line column expansion inherits owner cell's column width (`upstream/src/grid.h:733`, `cell.h:773-775`)
        var nestedSheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 80)
        nestedSheet.root.grid!.widths[0] = 135
        var childGrid = try Grid(cols: 1, rows: 1, defaultWidth: 60)
        childGrid.cells[0].text = "Inner"
        nestedSheet.root.grid!.cells[0] = Cell(text: "Outer", grid: childGrid)
        let dNested = SheetDocument(doc: nestedSheet)
        // Select vertical thin line to the right of column 0 inside child grid `[0]`
        dNested.choose(GridSelection(grid: [0], x: 1, y: 0, w: 0, h: 1))
        dNested.typeText("Added")
        XCTAssertEqual(dNested.doc.cell(at: [0])?.grid?.cols, 2)
        XCTAssertEqual(dNested.doc.cell(at: [0])?.grid?.widths, [60, 135],
                       "ThinExpand inserting a column in a subgrid must inherit owner cell's ColWidth() (`grid.h:733`, `cell.h:773-775`)")
        XCTAssertEqual(dNested.doc.cell(at: [0, 1])?.text, "Added")
        XCTAssertNotNil(dNested.editing)

        // 1b. Typing on a multi-cell selection wraps cells in a new parent cell and enters edit (`document.h:2387-2395`, `selection.h:387-411`)
        let dWrap = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        dWrap.doc.root.grid!.cells[0].text = "A"
        dWrap.doc.root.grid!.cells[1].text = "B"
        dWrap.doc.root.grid!.cells[2].text = "C"
        dWrap.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        dWrap.typeText("Group")
        XCTAssertNotNil(dWrap.editing)
        XCTAssertEqual(dWrap.doc.root.grid?.cols, 2)
        XCTAssertEqual(dWrap.doc.root.grid?.cells[0].text, "Group")
        XCTAssertEqual(dWrap.doc.root.grid?.cells[0].grid?.cells.map(\.text), ["A", "B"])
        XCTAssertEqual(dWrap.doc.root.grid?.cells[1].text, "C")

        // 1c. Typing into empty cell inherits neighbor `size` in exact C++ order: down (0,1), right (1,0), up (0,-1), left (-1,0)
        // (`upstream/src/text.h:1315-1327, 1347-1356`)
        let dNeighbor = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3))
        dNeighbor.doc.root.grid!.cells[2 * 3 + 1] = Cell(text: "Down")   // (1,2)
        dNeighbor.doc.root.grid!.cells[2 * 3 + 1].size = -4
        dNeighbor.doc.root.grid!.cells[1 * 3 + 2] = Cell(text: "Right")  // (2,1)
        dNeighbor.doc.root.grid!.cells[1 * 3 + 2].size = -3
        dNeighbor.doc.root.grid!.cells[0 * 3 + 1] = Cell(text: "Up")     // (1,0)
        dNeighbor.doc.root.grid!.cells[0 * 3 + 1].size = -2
        dNeighbor.doc.root.grid!.cells[1 * 3 + 0] = Cell(text: "Left")   // (0,1)
        dNeighbor.doc.root.grid!.cells[1 * 3 + 0].size = -1

        // Priority 1: Down wins over Right/Up/Left
        dNeighbor.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        dNeighbor.typeText("x")
        XCTAssertEqual(dNeighbor.one?.size, -4, "Down (0,1) must be checked first (`text.h:1317`)")
        dNeighbor.finish()

        // Priority 2: With Down empty, Right wins over Up/Left
        dNeighbor.doc.root.grid!.cells[2 * 3 + 1].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].size = 0
        dNeighbor.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        dNeighbor.typeText("y")
        XCTAssertEqual(dNeighbor.one?.size, -3, "Right (1,0) must be checked second (`text.h:1317`)")
        dNeighbor.finish()

        // Priority 3: With Down & Right empty, Up wins over Left
        dNeighbor.doc.root.grid!.cells[1 * 3 + 2].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].size = 0
        dNeighbor.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        dNeighbor.typeText("z")
        XCTAssertEqual(dNeighbor.one?.size, -2, "Up (0,-1) must be checked third (`text.h:1317`)")
        dNeighbor.finish()

        // Priority 4: Only Left non-empty -> inherits Left
        dNeighbor.doc.root.grid!.cells[0 * 3 + 1].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].text = ""
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].size = 0
        dNeighbor.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        dNeighbor.typeText("w")
        XCTAssertEqual(dNeighbor.one?.size, -1, "Left (-1,0) must be checked fourth (`text.h:1317`)")
        dNeighbor.finish()

        // Typing over a non-empty formula cell clears formula/runs/links (`text.h:1408-1417`) and preserves its own size (`prevl != 0`)
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].text = "=1+2"
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].type = 6
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].size = 2
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].runs = [TextRun(start: 0, length: 4, style: 1, color: 0xff0000)]
        dNeighbor.doc.root.grid!.cells[1 * 3 + 1].links = [TextLink(start: 0, length: 4, internalLink: false, target: "https://example.com")]
        dNeighbor.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        dNeighbor.typeText("plain")
        XCTAssertEqual(dNeighbor.one?.text, "plain")
        XCTAssertEqual(dNeighbor.one?.type, 0)
        XCTAssertEqual(dNeighbor.one?.size, 2)
        XCTAssertTrue(dNeighbor.one?.runs.isEmpty == true)
        XCTAssertTrue(dNeighbor.one?.links.isEmpty == true)
        dNeighbor.finish()

        // 1d. ENTERCELL / PROGRESSCELL / ENTERCELL_JUMPTOSTART / ENTERCELL_JUMPTOEND (`document.h:3427-3448`)
        let dEnter = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        dEnter.doc.root.grid!.cells[0].text = "Hello"
        dEnter.doc.root.grid!.cells[1].text = "World"
        // Multi-cell selection must throw `OneCell()` (`document.h:3431-3434`)
        dEnter.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        for cmd in ["ENTERCELL", "PROGRESSCELL", "ENTERCELL_JUMPTOSTART", "ENTERCELL_JUMPTOEND"] {
            XCTAssertThrowsError(try TreeSheetsEditCommands.execute(cmd, on: dEnter)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
            }
        }
        // F2 (`ENTERCELL_JUMPTOEND`) enters edit mode with caret at end `[5, 5]`
        dEnter.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("ENTERCELL_JUMPTOEND", on: dEnter)
        XCTAssertEqual(dEnter.editing?.caret.start, 5)
        XCTAssertEqual(dEnter.editing?.caret.end, 5)
        // `PROGRESSCELL` while editing commits and moves RIGHT (`document.h:3436`)
        try TreeSheetsEditCommands.execute("PROGRESSCELL", on: dEnter, options: EditCommandOptions(thin: false))
        XCTAssertNil(dEnter.editing)
        XCTAssertEqual(dEnter.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        // `ENTERCELL` enters edit selecting all `[0, 5]`, then `ENTERCELL` again commits and moves DOWN
        try TreeSheetsEditCommands.execute("ENTERCELL", on: dEnter)
        XCTAssertEqual(dEnter.editing?.caret.start, 0)
        XCTAssertEqual(dEnter.editing?.caret.end, 5)
        try TreeSheetsEditCommands.execute("ENTERCELL", on: dEnter, options: EditCommandOptions(thin: false))
        XCTAssertNil(dEnter.editing)
        XCTAssertEqual(dEnter.doc.selection, GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        // `ENTERCELL_JUMPTOSTART` on horizontal thin line at `(x: 1, y: 2, w: 1, h: 0)` inserts row and jumps to `x = 0` (`selection.h:419`)
        dEnter.choose(GridSelection(grid: [], x: 1, y: 2, w: 1, h: 0))
        try TreeSheetsEditCommands.execute("ENTERCELL_JUMPTOSTART", on: dEnter)
        XCTAssertEqual(dEnter.doc.root.grid?.rows, 3)
        XCTAssertEqual(dEnter.doc.selection, GridSelection(grid: [], x: 0, y: 2, w: 1, h: 1))
        XCTAssertNotNil(dEnter.editing)
        dEnter.finish()

        // 1e. DELETE / BACKSPACE on thin lines vs root 1x1 vs subgrid vs single cell (`document.h:3052-3092, 4347-4359`, `grid.h:638-704`)
        let dRoot1x1 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        dRoot1x1.markWritten(dRoot1x1.saveVersion)
        dRoot1x1.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0))
        try TreeSheetsEditCommands.execute("DELETE", on: dRoot1x1)
        XCTAssertFalse(dRoot1x1.dirty, "Deleting the sole row of root grid on a thin line must be a clean no-op (`grid.h:698-700`)")
        XCTAssertFalse(dRoot1x1.canUndo)

        // Thin-line DELETE on a 1-row subgrid detaches subgrid (`DelSelf`, `grid.h:688-704`)
        var subSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        subSheet.root.grid!.cells[0] = Cell(text: "Parent", grid: try Grid(cols: 2, rows: 1))
        subSheet.root.grid!.cells[0].grid!.cells[0].text = "Child0"
        subSheet.root.grid!.cells[1].text = "RightNeighbor"
        subSheet.root.grid!.cells[2].text = "BottomNeighbor"
        let dDel = SheetDocument(doc: subSheet)
        dDel.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 0))
        try TreeSheetsEditCommands.execute("DELETE", on: dDel)
        XCTAssertNil(dDel.doc.cell(at: [0])?.grid, "Deleting only row of subgrid must detach subgrid (`DelSelf`)")
        XCTAssertEqual(dDel.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Deleting a single cell whose row AND column both have non-empty neighbors clears it and enters edit (`grid.h:681`)
        try TreeSheetsEditCommands.execute("DELETE", on: dDel)
        XCTAssertEqual(dDel.doc.cell(at: [0])?.text, "")
        XCTAssertNotNil(dDel.editing, "Clearing single cell with occupied row & col must enter edit mode (`grid.h:681`)")
        dDel.finish()

        // Thin-line BACKSPACE deletes row above (`y - 1`) and decrements `y` (`document.h:3055, 4347-4359`)
        let dThinDel = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 3))
        dThinDel.doc.root.grid!.cells[0].text = "R0"
        dThinDel.doc.root.grid!.cells[1].text = "R1"
        dThinDel.doc.root.grid!.cells[2].text = "R2"
        dThinDel.choose(GridSelection(grid: [], x: 0, y: 2, w: 1, h: 0))
        try TreeSheetsEditCommands.execute("BACKSPACE", on: dThinDel)
        XCTAssertEqual(dThinDel.doc.root.grid?.cells.map(\.text), ["R0", "R2"])
        XCTAssertEqual(dThinDel.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        // Thin-line DELETE deletes row below (`y`) and keeps `y` (`document.h:3075`)
        try TreeSheetsEditCommands.execute("DELETE", on: dThinDel)
        XCTAssertEqual(dThinDel.doc.root.grid?.cells.map(\.text), ["R0"])
        XCTAssertEqual(dThinDel.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
    }

    // MARK: - 2. HIERARCHIFY, FLATTEN, HSWAP & WRAP (Errors, Selection, Undo Atomicity & Filter Tracking)

    func testHierarchyTransformsFilterTrackingErrorsAndAtomicUndoParity() throws {
        // 2a. WRAP: thin selection error (`selection.h:388`, `document.h:1321`) + filtered/filteredRaw tracking + undo
        let dWrap = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 2))
        dWrap.doc.root.grid!.cells[0] = Cell(text: "Keep")     // (0,0) -> [0]
        dWrap.doc.root.grid!.cells[0].background = 0xffeeaa
        dWrap.doc.root.grid!.cells[1] = Cell(text: "WrapA")    // (1,0) -> [1]
        dWrap.doc.root.grid!.cells[1].background = 0xffeeaa
        dWrap.doc.root.grid!.cells[2] = Cell(text: "WrapB")    // (2,0) -> [2]
        dWrap.doc.root.grid!.cells[3] = Cell(text: "Keep2")    // (0,1) -> [3]
        dWrap.doc.root.grid!.cells[4] = Cell(text: "WrapC")    // (1,1) -> [4]
        dWrap.doc.root.grid!.cells[5] = Cell(text: "WrapD")    // (2,1) -> [5]
        dWrap.doc.root.grid!.cells[5].background = 0xffeeaa
        dWrap.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try dWrap.applyFilter(.byCellBackground)
        XCTAssertEqual(dWrap.filtered, Set([[0], [1], [5]]))
        XCTAssertEqual(dWrap.filteredRaw, Set([[0], [1], [5]]))

        // Thin selection rejected with NoThin()
        dWrap.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("WRAP", on: dWrap)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation doesn't work on thin selections.")
        }

        // Wrap rectangle (x: 1, y: 0, w: 2, h: 2) -> becomes wrapper at (1, 0) in a 2x2 grid (col 2 removed because empty; row 1 kept for Keep2)
        dWrap.choose(GridSelection(grid: [], x: 1, y: 0, w: 2, h: 2))
        try TreeSheetsEditCommands.execute("WRAP", on: dWrap)
        XCTAssertNotNil(dWrap.editing)
        XCTAssertEqual(dWrap.doc.root.grid?.cols, 2)
        XCTAssertEqual(dWrap.doc.root.grid?.rows, 2)
        // Wrapper is at [1]; WrapA is [1, 0], WrapD is [1, 3]; Keep is still [0]!
        XCTAssertEqual(dWrap.doc.cell(at: [0])?.text, "Keep")
        XCTAssertEqual(dWrap.doc.cell(at: [1, 0])?.text, "WrapA")
        XCTAssertEqual(dWrap.doc.cell(at: [1, 3])?.text, "WrapD")
        XCTAssertEqual(dWrap.filtered, Set([[0], [1, 0], [1, 3]]),
                       "WRAP must remap filtered paths for wrapped and non-wrapped cells (`selection.h:387-411`)")
        XCTAssertEqual(dWrap.filteredRaw, Set([[0], [1, 0], [1, 3]]))
        dWrap.undo()
        XCTAssertEqual(dWrap.filtered, Set([[0], [1], [5]]))
        XCTAssertEqual(dWrap.filteredRaw, Set([[0], [1], [5]]))

        // 2b. HIFY & FLATTEN errors (`document.h:3806-3845`) + filtered/filteredRaw tracking + atomic undo
        let dHify = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 3))
        dHify.doc.root.grid!.cells[0] = Cell(text: "Fruit", note: "hit")    // (0,0) -> [0]
        dHify.doc.root.grid!.cells[1] = Cell(text: "Apple")                 // (1,0) -> [1]
        dHify.doc.root.grid!.cells[2] = Cell(text: "Fruit")                 // (0,1) -> [2]
        dHify.doc.root.grid!.cells[3] = Cell(text: "Pear", note: "hit")     // (1,1) -> [3]
        dHify.doc.root.grid!.cells[4] = Cell(text: "Veg")                   // (0,2) -> [4]
        dHify.doc.root.grid!.cells[5] = Cell(text: "Carrot")                // (1,2) -> [5]
        try dHify.applyFilter(.hasNote)
        XCTAssertEqual(dHify.filtered, Set([[0], [3]]))
        XCTAssertEqual(dHify.filteredRaw, Set([[0], [3]]))

        // Thin selection -> OneCell() (`document.h:3806, 3845`)
        dHify.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("HIFY", on: dHify)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
        }
        // Single cell without subgrid -> NoGrid() (`document.h:3810, 3825`)
        dHify.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("HIFY", on: dHify)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
        }
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("FLATTEN", on: dHify)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
        }

        // Select all -> HIFY succeeds, clears selection, and tracks filtered/filteredRaw to `[0]` ("Fruit") and `[0, 1]` ("Pear")!
        dHify.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 3))
        try TreeSheetsEditCommands.execute("HIFY", on: dHify)
        XCTAssertNil(dHify.doc.selection, "HIFY must clear selection (`document.h:3818`)")
        XCTAssertEqual(dHify.doc.cell(at: [0])?.text, "Fruit")
        XCTAssertEqual(dHify.doc.cell(at: [0, 1])?.text, "Pear")
        XCTAssertEqual(dHify.filtered, Set([[0], [0, 1]]),
                       "HIFY must preserve filtered paths even when leaf cells acquire subgrids")
        XCTAssertEqual(dHify.filteredRaw, Set([[0], [0, 1]]))

        // Now FLATTEN back! Parent `[0]` ("Fruit") flattens into BOTH row 0 col 0 (`[0]`) and row 1 col 0 (`[2]`),
        // and `[0, 1]` ("Pear") flattens into row 1 col 1 (`[3]`) (`grid.h:1496-1512`)!
        dHify.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        try TreeSheetsEditCommands.execute("FLATTEN", on: dHify)
        XCTAssertNil(dHify.doc.selection, "FLATTEN must clear selection (`document.h:3836`)")
        XCTAssertEqual(dHify.doc.root.grid?.cols, 2)
        XCTAssertEqual(dHify.doc.root.grid?.rows, 3)
        XCTAssertEqual(dHify.filtered, Set([[0], [2], [3]]),
                       "FLATTEN must propagate parent filter membership to flattened rows (`grid.h:1504`)")
        XCTAssertEqual(dHify.filteredRaw, Set([[0], [2], [3]]))

        // Undo FLATTEN -> restores HIFY tree & filter; undo HIFY -> restores original table & filter
        dHify.undo()
        XCTAssertEqual(dHify.filtered, Set([[0], [0, 1]]))
        dHify.undo()
        XCTAssertEqual(dHify.filtered, Set([[0], [3]]))

        // 2c. HSWAP (`document.h:3931-3950`, `grid.h:1307-1438`): selection restoration + filtered/filteredRaw tracking + undo
        var sSwap = Sheet.makeEmpty(cols: 1, rows: 2)
        var projA = Cell(text: "ProjectA", note: "hit", grid: try Grid(cols: 1, rows: 1))
        projA.grid!.cells[0] = Cell(text: "Urgent")
        var projB = Cell(text: "ProjectB", grid: try Grid(cols: 1, rows: 2))
        projB.grid!.cells[0] = Cell(text: "Urgent", note: "hit")
        projB.grid!.cells[1] = Cell(text: "Later")
        sSwap.root.grid!.cells = [projA, projB]
        let dSwap = SheetDocument(doc: sSwap)
        try dSwap.applyFilter(.hasNote)
        XCTAssertEqual(dSwap.filtered, Set([[0], [1, 0]]))
        XCTAssertEqual(dSwap.filteredRaw, Set([[0], [1, 0]]))

        dSwap.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)) // "Urgent" under ProjectA
        try TreeSheetsEditCommands.execute("HSWAP", on: dSwap)
        // Result root grid: [ProjectB -> [Later], Urgent -> [ProjectA, ProjectB]]
        let urgentPath = try XCTUnwrap(dSwap.onePath)
        XCTAssertEqual(dSwap.doc.cell(at: urgentPath)?.text, "Urgent")
        // Urgent (merged from [1, 0]) and ProjectA (wrapped inside Urgent at `urgentPath + [0]`) must BOTH stay tracked!
        XCTAssertEqual(dSwap.filtered, Set([urgentPath, urgentPath + [0]]),
                       "HSWAP must track filtered paths across cell promotion, ancestor wrapping, and merging")
        XCTAssertEqual(dSwap.filteredRaw, Set([urgentPath, urgentPath + [0]]))
        dSwap.undo()
        XCTAssertEqual(dSwap.filtered, Set([[0], [1, 0]]))
        XCTAssertEqual(dSwap.filteredRaw, Set([[0], [1, 0]]))
    }

    // MARK: - 3. Style, Color, Size, Selection & Tag Color Propagation (`document.h`, `cell.h`)

    func testStyleColorSizeSelectionAndTagColorPropagationParity() throws {
        // 3a. RESETSTYLE resets style bits AND textalign/vertalign recursively (`upstream/src/document.h:3533-3537`) while keeping run colors (`R050`)
        var s = Sheet.makeEmpty(cols: 2, rows: 2)
        var inner = try Grid(cols: 1, rows: 1)
        inner.cells[0] = Cell(text: "Nested")
        inner.cells[0].style = TextStyleFlags.bold.rawValue | TextStyleFlags.italic.rawValue
        inner.cells[0].align = 2
        inner.cells[0].valign = 3
        s.root.grid!.cells[0] = Cell(text: "Styled", grid: inner)
        s.root.grid!.cells[0].style = TextStyleFlags.underline.rawValue
        s.root.grid!.cells[0].align = 3
        s.root.grid!.cells[0].valign = 2
        s.root.grid!.cells[0].runs = [TextRun(start: 0, length: 3, style: TextStyleFlags.bold.rawValue, color: 0x0088ff)]
        let d = SheetDocument(doc: s)

        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("RESETSTYLE", on: d)
        XCTAssertEqual(d.doc.cell(at: [0])?.style, 0)
        XCTAssertEqual(d.doc.cell(at: [0])?.align, 0, "RESETSTYLE must reset textalign to TEXTALIGN_AUTO (`document.h:3535`)")
        XCTAssertEqual(d.doc.cell(at: [0])?.valign, 0, "RESETSTYLE must reset vertalign to VERTALIGN_AUTO (`document.h:3536`)")
        XCTAssertEqual(d.doc.cell(at: [0])?.runs, [TextRun(start: 0, length: 3, style: 0, color: 0x0088ff)],
                       "RESETSTYLE preserves independent run colors (R050)")
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.style, 0)
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.align, 0)
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.valign, 0)

        // 3b. Tag color propagation (`cell.h:728-753`) & RESETCOLOR resetting tag colors (`document.h:3538-3547`)
        d.doc.root.grid!.cells[0].text = "TODO"
        d.doc.root.grid!.cells[1].text = "TODO"
        d.doc.root.grid!.cells[2].text = "Regular"
        d.doc.root.grid!.cells[2].background = 0x112233
        d.doc.root.grid!.cells[2].color = 0x445566
        d.doc.root.grid!.cells[2].runs = [TextRun(start: 0, length: 3, style: 0, color: 0x778899)]
        d.doc.setTag("TODO", background: 0xffeeaa, foreground: 0x0044aa)

        // Coloring cell [0] ("TODO") updates the shared tag entry (propagating to [1]) and masks to 24-bit RGB
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.setColor(target: .cell, color: 0xff_123456)
        d.setColor(target: .text, color: 0xff_abcdef)
        XCTAssertEqual(d.doc.tagColors(for: "TODO")?.background, 0x123456)
        XCTAssertEqual(d.doc.tagColors(for: "TODO")?.foreground, 0xabcdef)

        // RESETCOLOR on [0] + [2] resets "TODO" tag colors back to {0xffffff, 0xff0000} AND resets Regular's cell/run colors!
        d.doc.root.grid!.cells[0].grid!.border = 0x111111
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        try TreeSheetsEditCommands.execute("RESETCOLOR", on: d)
        XCTAssertEqual(d.doc.tagColors(for: "TODO")?.background, 0xffffff,
                       "RESETCOLOR must reset tag background to g_cellcolor_default (`document.h:3540`)")
        XCTAssertEqual(d.doc.tagColors(for: "TODO")?.foreground, 0xff0000,
                       "RESETCOLOR must reset tag foreground to g_tagtextcolor_default (`document.h:3540`)")
        XCTAssertEqual(d.doc.cell(at: [0])?.grid?.border, TreeSheetsConstants.defaultGridBorder)
        XCTAssertEqual(d.doc.cell(at: [2])?.background, TreeSheetsConstants.defaultCellBackground)
        XCTAssertEqual(d.doc.cell(at: [2])?.color, 0)
        XCTAssertTrue(d.doc.cell(at: [2])?.runs.isEmpty == true)

        // 3c. MINISIZE (`document.h:3576-3594`), RESETSIZE (`document.h:3526`), RESETWIDTH (`document.h:3527-3532`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.doc.root.grid!.cells[0].size = -2
        try TreeSheetsEditCommands.execute("MINISIZE", on: d, options: EditCommandOptions(shrink: true))
        XCTAssertEqual(d.doc.cell(at: [0])?.size, -2, "MINISIZE must NOT modify the selected outer cell's own size (`document.h:3583`)")
        // Child `[0, 0]` has Depth() == 2 -> 8 - 2 == 6
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.size, 6, "MINISIZE with shrink=true must set relsize = 8 - depth (`document.h:3585`)")

        try TreeSheetsEditCommands.execute("MINISIZE", on: d, options: EditCommandOptions(shrink: false))
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.size, 8, "MINISIZE with shrink=false must set relsize = 8 (`document.h:3585`)")

        try TreeSheetsEditCommands.execute("RESETSIZE", on: d)
        XCTAssertEqual(d.doc.cell(at: [0])?.size, 0)
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.size, 0)

        // Thin selections rejected cleanly for RESETWIDTH and MINISIZE without dirtying
        d.markWritten(d.saveVersion)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("RESETWIDTH", on: d))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("MINISIZE", on: d))
        XCTAssertFalse(d.dirty)

        // 3d. SCOLS, SROWS, SELECTALL (`document.h:3188-3192, 3481-3491`, `selection.h:19-28`)
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.begin(.start)
        // SELECTALL while editing selects all text inside the cell (`selection.h:20-22`)
        try TreeSheetsEditCommands.execute("SELECTALL", on: d)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.editing?.caret.start, 0)
        XCTAssertEqual(d.editing?.caret.end, d.one?.text.utf16.count)
        // SCOLS while editing must commit & exit edit mode cleanly before expanding to full column
        try TreeSheetsEditCommands.execute("SCOLS", on: d)
        XCTAssertNil(d.editing)
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 2))
        // SROWS expands to full row
        d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        d.begin(.start)
        try TreeSheetsEditCommands.execute("SROWS", on: d)
        XCTAssertNil(d.editing)
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 2, h: 1))
        // SELECTALL outside editing selects the whole grid (`selection.h:23-27`)
        try TreeSheetsEditCommands.execute("SELECTALL", on: d)
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
    }

    // MARK: - 4. Encrypted .cts Lifecycle, Plaintext-Leak Hygiene, Corrupt File Resilience & App Color Commands

    func testEncryptedCTSHeaderValidationAndCorruptedFileResilience() throws {
        // Construct a valid encrypted `.cts` payload (`encryption.h:60-104`)
        var sheet = Sheet.makeEmpty(cols: 1, rows: 1)
        sheet.root.grid!.cells[0].text = "TopSecret"
        let rawCTS = try TreeSheetsCTS.writeCTS(sheet)
        let prot = try TreeSheetsEncryption.deriveProtection(password: "pw1", memory: 8, passes: 1)
        let encrypted = try TreeSheetsEncryption.protect(ctsData: rawCTS, protection: prot)

        // 4a. Truncated encrypted files fail cleanly at every truncation point < 70 (`encryption.h:78-83`)
        for cut in [0, 3, 5, 6, 14, 30, 54, 69] {
            let truncated = encrypted.prefix(cut)
            XCTAssertThrowsError(try TreeSheetsEncryption.validateEncryptedHeader(Data(truncated)),
                                 "Truncated encrypted .cts (\(cut) bytes) must fail cleanly")
            XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: Data(truncated), password: "pw1"))
        }

        // 4b. Out-of-bounds Argon2id parameters fail header validation immediately (`encryption.h:90`)
        var badMemLow = [UInt8](encrypted)
        badMemLow[6] = 4; badMemLow[7] = 0; badMemLow[8] = 0; badMemLow[9] = 0 // nbblocks = 4 < 8
        XCTAssertThrowsError(try TreeSheetsEncryption.validateEncryptedHeader(Data(badMemLow))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .invalidEncryptionHeader)
        }

        var badMemHigh = [UInt8](encrypted)
        badMemHigh[6] = 1; badMemHigh[7] = 0; badMemHigh[8] = 0x20; badMemHigh[9] = 0 // nbblocks = (1<<21)+1
        XCTAssertThrowsError(try TreeSheetsEncryption.validateEncryptedHeader(Data(badMemHigh))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .invalidEncryptionHeader)
        }

        var badPassesZero = [UInt8](encrypted)
        badPassesZero[10] = 0; badPassesZero[11] = 0; badPassesZero[12] = 0; badPassesZero[13] = 0
        XCTAssertThrowsError(try TreeSheetsEncryption.validateEncryptedHeader(Data(badPassesZero))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .invalidEncryptionHeader)
        }

        var badPassesHigh = [UInt8](encrypted)
        badPassesHigh[10] = 65; badPassesHigh[11] = 0; badPassesHigh[12] = 0; badPassesHigh[13] = 0
        XCTAssertThrowsError(try TreeSheetsEncryption.validateEncryptedHeader(Data(badPassesHigh))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .invalidEncryptionHeader)
        }

        // 4c. Tampered MAC or tampered AAD fails decryption cleanly (`encryption.h:100-104`)
        var badMAC = [UInt8](encrypted)
        badMAC[55] ^= 0x01
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: Data(badMAC), password: "pw1")) { err in
            XCTAssertEqual(err as? TreeSheetsError, .incorrectPasswordOrDamagedFile)
        }

        let truncatedBody = Data(encrypted.dropLast(5))
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: truncatedBody, password: "pw1")) { err in
            XCTAssertEqual(err as? TreeSheetsError, .incorrectPasswordOrDamagedFile)
        }
        // Truncated plaintext `.cts` fails cleanly (`system.h:340-390, 455-465`)
        for cut in [0, 4, 5, 6, 10, rawCTS.count - 3] where cut < rawCTS.count {
            XCTAssertThrowsError(try TreeSheetsCTS.readCTS(Data(rawCTS.prefix(cut))))
        }
    }

    // MARK: - 5. End-to-End Headless TreeSheetsApp: Encryption Lifecycle, Plaintext Hygiene, COLCELL & LAST*COLOR

    private final class AgentSession {
        let process: Process
        let socketPath: String
        let tokenPath: String
        let token: String
        private var nextID: Int = 1

        init(process: Process, socketPath: String, tokenPath: String, token: String) {
            self.process = process
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let idStr = "\(nextID)"
            nextID += 1
            var payload: [String: Any] = ["id": idStr, "token": token, "cmd": cmd]
            for (k, v) in extra { payload[k] = v }
            var framed = try JSONSerialization.data(withJSONObject: payload)
            framed.append(0x0a)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "Wave19Agent", code: Int(errno)) }
            defer { Darwin.close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8CString)
            let cap = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                    for (idx, b) in pathBytes.enumerated() where idx < cap {
                        dst[idx] = b
                    }
                }
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                    Darwin.connect(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw NSError(domain: "Wave19Agent", code: Int(errno)) }

            try framed.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < framed.count {
                    let n = Darwin.write(fd, base.advanced(by: written), framed.count - written)
                    if n > 0 { written += n } else if errno != EINTR { throw NSError(domain: "Wave19Agent", code: Int(errno)) }
                }
            }

            var responseBytes = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    responseBytes.append(chunk, count: n)
                    if responseBytes.contains(0x0a) { break }
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    throw NSError(domain: "Wave19Agent", code: Int(errno))
                }
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any])
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            XCTAssertEqual(reply["ok"] as? Bool, true, "Command \(name) failed: \(reply["error"] ?? "")")
            return try XCTUnwrap(reply["result"] as? [String: Any])
        }

        func terminateAndWait() {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            unlink(socketPath)
            unlink(tokenPath)
        }
    }

    private func appBinaryURL() throws -> URL {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            packageRoot.appendingPathComponent(".build/debug/TreeSheetsApp")
        ]
        for url in candidates where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp debug binary not built yet.")
    }

    private func launchHeadlessAgent(profileDir: URL) throws -> AgentSession {
        let binURL = try appBinaryURL()
        let proc = Process()
        proc.executableURL = binURL
        proc.arguments = ["--isolated", "--headless", "--agent", "--user-data-dir=\(profileDir.path)"]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let pid = proc.processIdentifier
        let socketPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let tokenPath = socketPath + ".token"
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: socketPath),
               let tok = try? String(contentsOfFile: tokenPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !tok.isEmpty {
                let session = AgentSession(process: proc, socketPath: socketPath, tokenPath: tokenPath, token: tok)
                _ = try session.request(cmd: "ping")
                return session
            }
            usleep(20_000)
        }
        proc.terminate()
        XCTFail("Timed out waiting for headless TreeSheetsApp agent socket at \(socketPath)")
        throw NSError(domain: "Wave19Agent", code: -1)
    }

    func testEncryptedCTSLifecycleLeakHygieneCorruptOpenAndLastColorNonRecursiveParity() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave19-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessAgent(profileDir: profileDir)
        defer { session.terminateAndWait() }

        let fileURL = tempDir.appendingPathComponent("vault.cts")
        let bakURL = tempDir.appendingPathComponent("vault.bak")
        let tmpURL = tempDir.appendingPathComponent("vault.tmp")

        // Force English locale so status message assertions are deterministic across macOS system locales.
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 1. Create and save plaintext `.cts` twice so a plaintext `.bak` exists on disk
        _ = try session.command("newSheet", args: ["cols": 2, "rows": 2])
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("setCellText", args: ["text": "PlainSecretV1"])
        _ = try session.command("save", args: ["path": fileURL.path])

        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("setCellText", args: ["text": "PlainSecretV2"])
        _ = try session.command("save")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bakURL.path), "Second plaintext save must create plaintext .bak")
        XCTAssertFalse(TreeSheetsEncryption.isEncryptedFile(at: bakURL))

        // 2. Clearing password on already-unencrypted CLEAN doc must be a clean no-op (`document.h:2254, 2522`)
        let cleanNoOp = try session.command("setPassword", args: ["password": ""])
        XCTAssertEqual(cleanNoOp["dirty"] as? Bool, false,
                       "Empty password on unencrypted clean doc must not dirty document (`document.h:2254`)")
        XCTAssertEqual(cleanNoOp["statusMessage"] as? String, "Password unchanged.")

        // Trigger a plaintext autosave `.tmp` first, then set password -> stale plaintext `.tmp` must be purged!
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("setCellText", args: ["text": "DraftBeforeLock"])
        _ = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpURL.path))
        XCTAssertFalse(TreeSheetsEncryption.isEncryptedFile(at: tmpURL))

        // 3. Set password -> marks dirty, purges pre-existing plaintext `.tmp` recovery file!
        let setPwState = try session.command("setPassword", args: ["password": "alpha-pass"])
        XCTAssertEqual(setPwState["dirty"] as? Bool, true)
        XCTAssertEqual(setPwState["statusMessage"] as? String, "The document will be encrypted when saved.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpURL.path),
                       "Enabling password must purge stale plaintext .tmp recovery file")

        // 4. Autosave recovery on encrypted doc writes ENCRYPTED `.tmp` (never plaintext!) (`document.h:402-416`)
        _ = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: tmpURL.path))
        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: tmpURL),
                      "Autosave recovery of encrypted document must write encrypted .tmp, never plaintext")

        // 5. Save encrypted `.cts` -> file is encrypted, stale plaintext `.bak` and `.tmp` are BOTH removed (`document.h:425-439`)!
        _ = try session.command("save")
        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: fileURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: bakURL.path),
                       "First encrypted save must remove stale plaintext .bak (`document.h:427-428`)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmpURL.path),
                       "Saving .cts must remove .tmp recovery file (`document.h:437-439`)")

        // 6. Change password -> save -> old password fails, new password succeeds
        _ = try session.command("setPassword", args: ["password": "beta-pass"])
        _ = try session.command("save")
        let encryptedBytes = try Data(contentsOf: fileURL)
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: encryptedBytes, password: "alpha-pass"))
        let unlocked = try TreeSheetsEncryption.unprotect(encryptedData: encryptedBytes, password: "beta-pass")
        let decodedSheet = try TreeSheetsCTS.readCTS(unlocked.data)
        XCTAssertEqual(decodedSheet.cell(at: [0])?.text, "PlainSecretV2")

        // 7. Remove password (empty password) -> marks dirty and saves plaintext `.cts` (`document.h:2253-2262`)
        let clearedState = try session.command("setPassword", args: ["password": ""])
        XCTAssertEqual(clearedState["dirty"] as? Bool, true)
        XCTAssertEqual(clearedState["statusMessage"] as? String, "The document will be saved unencrypted.")
        _ = try session.command("save")
        XCTAssertFalse(TreeSheetsEncryption.isEncryptedFile(at: fileURL))

        // 8. Opening a truncated encrypted `.cts` fails immediately with error (NO password prompt!) (`system.h:351-353`)
        let corruptURL = tempDir.appendingPathComponent("truncated-encrypted.cts")
        try Data(encryptedBytes.prefix(24)).write(to: corruptURL)
        let badReply = try session.request(cmd: "command", extra: [
            "name": "open",
            "args": ["path": corruptURL.path, "allowPasswordPrompt": true]
        ])
        XCTAssertEqual(badReply["ok"] as? Bool, false,
                       "Opening truncated encrypted .cts must fail cleanly without prompting for password (`system.h:351-353`)")
        let afterBad = try session.command("getState")
        XCTAssertTrue(afterBad["activeDialog"] is NSNull, "Must not show password dialog for corrupt encrypted header")

        // 9. COLCELL (`document.h:3845, 3929`) & LASTCELLCOLOR non-recursive parity (`document.h:3565-3574`)
        _ = try session.command("newSheet", args: ["cols": 2, "rows": 1])
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("ENTERGRID")
        _ = try session.command("selectCell", args: ["path": "0.0"])
        _ = try session.command("applyColor", args: ["target": "cell", "color": 0x11aa22, "recursive": false])
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("applyColor", args: ["target": "cell", "color": 0x3366ff, "recursive": false])
        // COLCELL on single cell succeeds; COLCELL on multi-cell reports OneCell() in statusMessage
        _ = try session.command("COLCELL")
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let colcellMultiState = try session.command("COLCELL")
        XCTAssertEqual(colcellMultiState["statusMessage"] as? String,
                       "This operation works on a single selected cell only.",
                       "COLCELL on multi-cell selection must report OneCell() (`document.h:3845, 3929`)")

        // LASTCELLCOLOR on outer cell [0] (with nested child [0, 0] colored 0x11aa22) must NOT overwrite child [0, 0]!
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("LASTCELLCOLOR", args: ["recursive": true])
        let outerInspect = try session.command("inspect", args: ["path": "0"])
        let innerInspect = try session.command("inspect", args: ["path": "0.0"])
        XCTAssertEqual(outerInspect["cellBackground"] as? Int, 0x3366ff)
        XCTAssertEqual(innerInspect["cellBackground"] as? Int, 0x11aa22,
                       "LASTCELLCOLOR must always be non-recursive (`upstream/src/document.h:3565-3574`)")
    }
}
