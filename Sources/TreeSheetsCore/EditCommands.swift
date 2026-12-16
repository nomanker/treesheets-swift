import Foundation

public struct EditCommandOptions {
    public var zoomTiny: (() -> Void)?
    public var zoomTinyThrough: (() -> Void)?
    public var visualLines: (() -> [WrappedLine]?)?
    public var isFullScreen: (() -> Bool)?
    public var exitFullScreen: (() -> Void)?
    public var shrink: Bool
    public var baseSize: Int
    public var minTextSize: Int?
    public var recursive: Bool
    public var thin: Bool
    public var width: Int
    public var variables: [String: Cell]
    public var message: (String) -> Void

    public init(
        zoomTiny: (() -> Void)? = nil,
        zoomTinyThrough: (() -> Void)? = nil,
        visualLines: (() -> [WrappedLine]?)? = nil,
        isFullScreen: (() -> Bool)? = nil,
        exitFullScreen: (() -> Void)? = nil,
        shrink: Bool = true,
        baseSize: Int = TreeSheetsConstants.defaultTextSize,
        minTextSize: Int? = nil,
        recursive: Bool = false,
        thin: Bool = false,
        width: Int = 80,
        variables: [String: Cell] = [:],
        message: @escaping (String) -> Void = { _ in }
    ) {
        self.zoomTiny = zoomTiny
        self.zoomTinyThrough = zoomTinyThrough
        self.visualLines = visualLines
        self.isFullScreen = isFullScreen
        self.exitFullScreen = exitFullScreen
        self.shrink = shrink
        self.baseSize = baseSize
        self.minTextSize = minTextSize
        self.recursive = recursive
        self.thin = thin
        self.width = width
        self.variables = variables
        self.message = message
    }
}

public enum TreeSheetsEditCommands {
    public static let styleBits: [String: UInt32] = [
        "BOLD": 1,
        "ITALIC": 2,
        "TT": 4,
        "UNDERLINE": 8,
        "STRIKETHROUGH": 16
    ]

    public static let horizontalAlignCommands = ["ALIGNAUTO", "ALIGNLEFT", "ALIGNCENTER", "ALIGNRIGHT"]
    public static let verticalAlignCommands = ["VALIGNAUTO", "ALIGNTOP", "ALIGNMIDDLE", "ALIGNBOTTOM"]
    public static let cellTypeCommands = [
        "MARKDATA", "MARKCODE", "MARKVARD", "MARKVIEWH", "MARKVARU", "MARKVIEWV", "MARKFORMULA"
    ]

    public static func keepsMultiSelection(_ id: String) -> Bool {
        styleBits[id] != nil
            || horizontalAlignCommands.contains(id)
            || verticalAlignCommands.contains(id)
            || id == "LASTCELLCOLOR"
            || id == "LASTTEXTCOLOR"
            || id == "LASTBORDCOLOR"
            || id == "TAGADD"
            || id == "TAGREMOVE"
            || id == "TOGGLECHECK"
            || id == "CHECKCLICK"
            || id.hasPrefix("tag:")
    }

    public static func textRange(in d: SheetDocument) -> (Int, Int)? {
        guard let one = d.one,
              let edit = d.editing,
              edit.caret.start != edit.caret.end else {
            return nil
        }
        let lo = min(edit.caret.start, edit.caret.end)
        let hi = max(edit.caret.start, edit.caret.end)
        return (
            TreeSheetsTextNavigation.scalarOffset(in: one.text, fromUTF16: lo),
            TreeSheetsTextNavigation.scalarOffset(in: one.text, fromUTF16: hi)
        )
    }

    private static func parseArrowCommand(_ id: String) -> (prefix: String, direction: String)? {
        for dir in ["LEFT", "RIGHT", "UP", "DOWN"] {
            if id.hasSuffix(dir) {
                let prefix = String(id.dropLast(dir.count))
                if prefix == "" || prefix == "S" || prefix == "M" || prefix == "SC" {
                    return (prefix, dir)
                }
            }
        }
        return nil
    }

    private static func isCaretHomeEndOrSelectAll(_ id: String) -> Bool {
        switch id {
        case "HOME", "END", "SHOME", "SEND", "CHOME", "CEND", "SELECTALL":
            return true
        default:
            return false
        }
    }

    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    @discardableResult
    public static func execute(
        _ id: String,
        on d: SheetDocument,
        options: inout EditCommandOptions
    ) throws -> Bool {
        switch id {
        case "UNDO":
            // `upstream/src/document.h:2495-2501, 4583-4589`
            if d.undo() {
                options.message("")
            } else {
                options.message("Nothing more to undo.")
            }
            return true
        case "REDO":
            // `upstream/src/document.h:2503-2509, 4583-4589`
            if d.redo() {
                options.message("")
            } else {
                options.message("Nothing more to redo.")
            }
            return true
        case "ZOOMIN", "ZOOMOUT":
            // `upstream/src/document.h:1417-1431, 2692-2697`
            let dir = (id == "ZOOMIN") ? 1 : -1
            _ = d.zoom(dir)
            options.message(dir > 0 ? "Zoomed in." : "Zoomed out.")
            return true
        case "VIEWBACK":
            if d.navigateViewBack() {
                options.message("Navigated back in view history.")
            }
            return true
        case "VIEWFORWARD":
            if d.navigateViewForward() {
                options.message("Navigated forward in view history.")
            }
            return true
        case "CLRVIEW":
            d.change {
                func clearViews(in cell: inout Cell) {
                    if cell.type == 3 || cell.type == 5 {
                        let savedType = cell.type
                        TreeSheetsGrids.clear(&cell)
                        cell.type = savedType
                    }
                    if cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            clearViews(in: &cell.grid!.cells[idx])
                        }
                    }
                }
                clearViews(in: &d.doc.root)
            }
            return true
        case "EXECUTE":
            var currentVars = options.variables
            let messageFn = options.message
            d.change {
                let evalResult = TreeSheetsProgram.evaluate(in: &d.doc, previous: currentVars)
                currentVars = evalResult.vars
                if !evalResult.error.isEmpty {
                    messageFn(evalResult.error)
                    if let failedPath = evalResult.failedPath, !failedPath.isEmpty {
                        d.reveal(failedPath)
                    }
                } else {
                    // `upstream/src/document.h:2480`: report completion on error-free evaluation.
                    messageFn("Evaluation finished.")
                }
            }
            options.variables = currentVars
            return true
        default:
            break
        }

        guard var s = d.doc.selection, let g = d.grid else {
            let requiresSelectionCommands: Set<String> = [
                "TOGGLECHECK", "CHECKCLICK", "TAGADD", "TAGREMOVE",
                "COLLAPSE", "DELGRID", "IMAGER",
                "LINK", "LINKREV", "LINKIMG", "LINKIMGREV",
                "HIFY", "FLATTEN", "HSWAP"
            ]
            if requiresSelectionCommands.contains(id) || id.hasPrefix("tag:") {
                throw TreeSheetsError.missingSelection
            }
            return false
        }
        let c = d.one

        if !keepsMultiSelection(id) && !d.extraSelections.isEmpty {
            d.extraSelections = []
        }

        // Quick Tag application (`tag:<name>`, `workbench.ts:839` & `upstream/src/document.h:4853-4868`)
        if id.hasPrefix("tag:") {
            let tagText = String(id.dropFirst(4))
            try d.applyTag(tagText)
            options.message("")
            return true
        }

        // Style toggles (`BOLD`, `ITALIC`, `TT`, `UNDERLINE`, `STRIKETHROUGH`)
        if let bit = styleBits[id] {
            let range = textRange(in: d)
            d.formatCells(recursive: options.recursive && range == nil) { sheet, targets in
                let allHaveStyle = targets.allSatisfy { entry in
                    guard let cell = sheet.cell(at: entry.path) else { return true }
                    return TreeSheetsRichText.hasStyle(cell, bit: bit, range: range)
                }
                let turnOn = !allHaveStyle
                for entry in targets {
                    sheet.root.modifyCell(at: entry.path) { cell in
                        TreeSheetsRichText.setStyle(&cell, bit: bit, on: turnOn, range: range)
                    }
                }
            }
            return true
        }

        // Alignment commands
        if horizontalAlignCommands.contains(id) || verticalAlignCommands.contains(id) {
            let hIdx = horizontalAlignCommands.firstIndex(of: id)
            let vIdx = verticalAlignCommands.firstIndex(of: id)
            let now = nowMillis()
            d.formatCells(recursive: options.recursive) { sheet, targets in
                for entry in targets {
                    sheet.root.modifyCell(at: entry.path) { cell in
                        if let hIdx {
                            cell.align = UInt8(hIdx)
                        } else if let vIdx {
                            cell.valign = UInt8(vIdx)
                        }
                        cell.edited = now
                    }
                }
            }
            return true
        }

        // Cell semantic type commands (`R005`, `R039`, `upstream/src/document.h:3278-3295`)
        if let typeIdx = cellTypeCommands.firstIndex(of: id) {
            // Commit any active inline text edit first so `evaluatedFormulas` and `inferCellType`
            // observe the final text and formula type (`cell.h:482-489`).
            d.finish()
            let results: [CellPath: String]? = (id == "MARKFORMULA")
                ? nil
                : d.evaluatedFormulas(variables: options.variables)
            try d.applyWithPath { k, path in
                if k.type == 6, let frozen = results?[path] {
                    TreeSheetsRichText.replaceText(
                        &k,
                        start: 0,
                        length: k.text.unicodeScalars.count,
                        inserted: frozen
                    )
                }
                if id == "MARKCODE" {
                    k.type = TreeSheetsProgram.inferCellType(k.text)
                } else {
                    k.type = UInt8(typeIdx)
                }
                if k.type == 6 && !k.text.hasPrefix("=") {
                    TreeSheetsRichText.replaceText(&k, start: 0, length: 0, inserted: "=")
                }
            }
            return true
        }

        // Border spacing (`BORD0`...`BORD9`, `upstream/src/document.h:3493-3503`, `grid.h:859`)
        if id.count == 5 && id.hasPrefix("BORD"), let digit = Int(id.suffix(1)) {
            let targetSpacing = digit + 1
            guard g.spacing != targetSpacing else {
                return true
            }
            d.change {
                d.doc.root.modifyCell(at: s.grid) { owner in
                    owner.grid?.spacing = targetSpacing
                }
            }
            return true
        }

        // Render style (`GS`, `BS`, `LS`, `V_GS`, `H_BS`, `TEXTGRID`, ...)
        // `upstream/src/document.h:3505-3515, 4084-4096` (`layrender`):
        // - Rejects thin selections.
        // - Recursive by default; Shift (`options.recursive == true`) applies only to directly selected cells.
        // - When selecting all cells of a grid (`selected.IsAll()`) and setting a draw style (`ds >= 0`),
        //   also updates the containing owner cell's `draw` style (`document.h:4090`).
        if id == "TEXTGRID" || ["GS", "BS", "LS", "V_GS", "V_BS", "V_LS", "H_GS", "H_BS", "H_LS"].contains(id) {
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            let firstSelected = c ?? d.doc.selectedCells().first
            let nextVertical = !(firstSelected?.vertical ?? true)
            let drawModes = ["GS", "BS", "LS"]
            let drawStyleIdx: UInt8? = (id == "TEXTGRID") ? nil : drawModes.firstIndex(of: String(id.suffix(2))).map { UInt8($0) }
            let setVertical: Bool? = (id == "TEXTGRID") ? nextVertical : (id.count > 2 ? id.hasPrefix("V") : nil)
            let applyRecursive = !options.recursive
            let isAll = (s.w == g.cols && s.h == g.rows)
            d.change {
                if let ds = drawStyleIdx, isAll {
                    d.doc.root.modifyCell(at: s.grid) { $0.draw = ds }
                }
                func visit(_ cell: inout Cell) {
                    if let ds = drawStyleIdx {
                        cell.draw = ds
                    }
                    if let v = setVertical {
                        cell.vertical = v
                    }
                    if applyRecursive, cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            visit(&cell.grid!.cells[idx])
                        }
                    }
                }
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    let maxY = min(owner.grid!.rows, s.y + s.h)
                    let maxX = min(cols, s.x + s.w)
                    for y in max(0, s.y)..<maxY {
                        for x in max(0, s.x)..<maxX {
                            visit(&owner.grid!.cells[y * cols + x])
                        }
                    }
                }
            }
            return true
        }

        // Caret movement when editing (`R032`, `R033`, `R034`) or grid arrow movement
        let parsedArrow = parseArrowCommand(id)
        if let c, var editState = d.editing, (parsedArrow != nil || isCaretHomeEndOrSelectAll(id)) {
            let colWidth = (s.x >= 0 && s.x < g.widths.count) ? g.widths[s.x] : options.width
            let stayedInCell = TreeSheetsTextNavigation.moveCaret(
                in: c.text,
                caret: &editState.caret,
                command: id,
                width: colWidth,
                visualLines: options.visualLines
            )
            d.editing = editState
            if !stayedInCell {
                d.arrow(dx: 0, dy: id.hasSuffix("UP") ? -1 : 1, shift: false, thin: options.thin)
            }
            return true
        }

        if let arrow = parsedArrow {
            let (dx, dy): (Int, Int)
            switch arrow.direction {
            case "LEFT": (dx, dy) = (-1, 0)
            case "RIGHT": (dx, dy) = (1, 0)
            case "UP": (dx, dy) = (0, -1)
            default: (dx, dy) = (0, 1)
            }

            if arrow.prefix == "M" {
                guard s.w > 0 && s.h > 0 else { return true }
                d.change {
                    guard var curGrid = d.doc.cell(at: s.grid)?.grid else { return }
                    var indices: [Int] = (0..<(s.w * s.h)).map { idx in
                        (s.y + (idx / s.w)) * curGrid.cols + s.x + (idx % s.w)
                    }
                    if dx + dy > 0 {
                        indices.reverse()
                    }
                    var perm: [Int: Int] = Dictionary(uniqueKeysWithValues: (0..<curGrid.cells.count).map { ($0, $0) })
                    var slotOwner = Array(0..<curGrid.cells.count)
                    for i in indices {
                        let j = (((i / curGrid.cols) + dy + curGrid.rows) % curGrid.rows) * curGrid.cols
                            + (((i % curGrid.cols) + dx + curGrid.cols) % curGrid.cols)
                        curGrid.cells.swapAt(i, j)
                        slotOwner.swapAt(i, j)
                    }
                    for (newSlot, origSlot) in slotOwner.enumerated() {
                        perm[origSlot] = newSlot
                    }
                    let nextX = (s.x + dx + curGrid.cols) % curGrid.cols
                    let nextY = (s.y + dy + curGrid.rows) % curGrid.rows
                    var nextSel = s
                    if nextX + s.w <= curGrid.cols && nextY + s.h <= curGrid.rows {
                        nextSel.x = nextX
                        nextSel.y = nextY
                    }
                    d.doc.root.modifyCell(at: s.grid) { $0.grid = curGrid }
                    d.doc.selection = nextSel
                    if d.filtered != nil || d.filteredRaw != nil {
                        var tracker = d.makeFilterPathTracker()
                        tracker.didPermuteIndices(in: s.grid, oldToNew: perm)
                        d.applyFilterPathTracker(tracker)
                    }
                }
            } else if arrow.prefix == "SC" {
                // `upstream/src/document.h:3222-3247`: extend selection to grid edge while keeping thin
                // selections at the min/max edges intact, and clear any stale multi-selection/anchor.
                if dx != 0 {
                    if dx < 0 {
                        if s.x + s.w > 0 {
                            s.w += s.x
                            s.x = 0
                        }
                    } else {
                        s.w = g.cols - s.x
                    }
                } else {
                    if dy < 0 {
                        if s.y + s.h > 0 {
                            s.h += s.y
                            s.y = 0
                        }
                    } else {
                        s.h = g.rows - s.y
                    }
                }
                d.choose(s)
            } else {
                // `upstream/src/document.h:3198-3204`: Left on the top thin line or Up on the leftmost
                // thin line at `(0, 0)` of a nested subgrid goes to the parent cell.
                if arrow.prefix.isEmpty && s.isThin && s.x == 0 && s.y == 0 && !s.grid.isEmpty &&
                    ((dx < 0 && s.h == 0) || (dy < 0 && s.w == 0)) {
                    d.parent()
                    return true
                }
                d.arrow(dx: dx, dy: dy, shift: arrow.prefix == "S", thin: options.thin)
            }
            return true
        }

        // Width & text size step commands (`upstream/src/document.h:1379-1417, 2698-2705`)
        if ["INCWIDTH", "DECWIDTH", "INCWIDTHNH", "DECWIDTHNH",
            "INCSIZE", "DECSIZE", "INCSIZENH", "DECSIZENH"].contains(id) {
            let isWidth = id.contains("WIDTH")
            let steps = id.hasPrefix("INC") ? 1 : -1
            let recursive = !id.hasSuffix("NH")
            if isWidth {
                if s.w == 0 {
                    options.message("nothing to resize")
                    return true
                }
                d.resize(.width, steps: steps, recursive: recursive)
                options.message(steps > 0 ? "Column width increased." : "Column width decreased.")
            } else {
                d.resize(.text, steps: steps, recursive: recursive)
                options.message(steps > 0 ? "Text size increased." : "Text size decreased.")
            }
            return true
        }

        switch id {
        case "RESETWIDTH":
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            let defaultWidth = max(5, options.width)
            d.change {
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let end = min(owner.grid!.widths.count, s.x + s.w)
                    for col in max(0, s.x)..<end {
                        owner.grid!.widths[col] = defaultWidth
                    }
                }
            }

        case "RESETSIZE":
            try d.apply(recursive: true) { $0.size = 0 }

        case "MINISIZE":
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            // `upstream/src/document.h:3585`:
            // `c->text.relsize = g_deftextsize - g_mintextsize() - (sys->shrinktext ? c->Depth() : 0);`
            let shrink = options.shrink
            let resolvedMinTextSize = options.minTextSize ?? (options.baseSize - TreeSheetsConstants.minTextSizeDelta)
            let minTextDelta = options.baseSize - resolvedMinTextSize
            d.change {
                func applyMinisize(_ cell: inout Cell, depthFromOwner: Int) {
                    if depthFromOwner > 0 {
                        let shrinkBias = shrink ? (s.grid.count + 1 + depthFromOwner) : 0
                        cell.size = Int32(minTextDelta - shrinkBias)
                    }
                    if cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            applyMinisize(&cell.grid!.cells[idx], depthFromOwner: depthFromOwner + 1)
                        }
                    }
                }
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    for y in max(0, s.y)..<min(owner.grid!.rows, s.y + s.h) {
                        for x in max(0, s.x)..<min(cols, s.x + s.w) {
                            applyMinisize(&owner.grid!.cells[y * cols + x], depthFromOwner: 0)
                        }
                    }
                }
            }

        case "ENTERGRID":
            let hadGrid = (c?.grid != nil)
            try d.enterGrid(width: options.width)
            if hadGrid {
                if let cb = options.zoomTiny {
                    cb()
                } else {
                    d.zoomTiny(options: ViewOptions(baseSize: Double(options.baseSize), shrink: options.shrink))
                }
            }

        case "CANCELEDIT":
            if d.editing != nil {
                d.finish(cancel: true)
            } else if !s.grid.isEmpty {
                d.parent()
            } else if s.w == g.cols && s.h == g.rows && (options.isFullScreen?() ?? false) {
                // `upstream/src/document.h:3301-3304`: Nothing left to escape from -> exit fullscreen.
                options.exitFullScreen?()
            } else {
                d.parent()
            }

        case "ENTERCELL", "ENTERCELL_JUMPTOSTART", "ENTERCELL_JUMPTOEND", "PROGRESSCELL":
            if d.editing != nil {
                d.arrow(
                    dx: (id == "PROGRESSCELL") ? 1 : 0,
                    dy: (id != "PROGRESSCELL") ? 1 : 0,
                    shift: false,
                    thin: options.thin
                )
            } else {
                // `upstream/src/document.h:3431-3434`: thin selections expand to a cell; multi-cell selections fail with `OneCell()`.
                if !s.isThin && (s.w != 1 || s.h != 1) {
                    throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
                }
                d.begin(
                    id.hasSuffix("END") ? .end : .all,
                    insert: nil,
                    first: id == "ENTERCELL_JUMPTOSTART",
                    defaultWidth: options.width
                )
            }

        case "NEXT", "PREV":
            try d.next(backwards: id == "PREV")

        case "SCOLS":
            d.finish()
            s.y = 0
            s.h = g.rows
            d.doc.selection = s

        case "SROWS":
            d.finish()
            s.x = 0
            s.w = g.cols
            d.doc.selection = s

        case "SELECTALL":
            d.choose(GridSelection(grid: s.grid, x: 0, y: 0, w: g.cols, h: g.rows))

        case "HOME", "CHOME", "END", "CEND":
            let atEnd = id.hasSuffix("END")
            d.choose(GridSelection(
                grid: s.grid,
                x: atEnd ? (g.cols - 1) : 0,
                y: atEnd ? (g.rows - 1) : 0,
                w: 1,
                h: 1
            ))

        case "SHOME", "SEND":
            // `upstream/src/document.h:3985, 4042-4043`: only works in cell text edit mode.
            throw TreeSheetsError.invalidDimensions("only works in cell text mode")

        case "DELETE", "BACKSPACE", "DELETE_WORD", "BACKSPACE_WORD":
            if d.editing != nil {
                d.eraseText(before: id.hasPrefix("BACKSPACE"), word: id.hasSuffix("_WORD"))
            } else if id == "BACKSPACE_WORD" {
                // `upstream/src/document.h:3985, 4033`: `A_BACKSPACE_WORD` only works in cell text edit mode.
                throw TreeSheetsError.invalidDimensions("only works in cell text mode")
            } else if id == "DELETE_WORD" {
                // `upstream/src/document.h:3094-3103`: `A_DELETE_WORD` outside text edit mode is a safe no-op.
                d.zoomOutIfNoGrid()
            } else {
                d.eraseCells(before: id == "BACKSPACE")
            }

        case "DELGRID":
            // `upstream/src/document.h:3611-3624`: require at least one directly selected cell with a subgrid;
            // both thin selections (0 cells collected) and non-subgrid cells return exact C++ `NoGrid()`.
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation requires a cell that contains a grid.")
            }
            let directCells = d.doc.selectedCells(recursive: false)
            guard directCells.contains(where: { $0.grid != nil }) else {
                throw TreeSheetsError.invalidDimensions("This operation requires a cell that contains a grid.")
            }
            try d.apply { $0.grid = nil }

        case "WRAP":
            try d.change {
                var tracker = d.makeFilterPathTracker()
                try TreeSheetsGrids.wrap(in: &d.doc, tracker: &tracker)
                d.applyFilterPathTracker(tracker)
            }
            d.begin(.end)

        case "COLLAPSE":
            // `upstream/src/document.h:3158-3185`, `cell.h:80-84`:
            // Exact C++ `NoThin()`, multi-cell guard, and `!fc->HasContent() && ct.IsEmpty()` check
            // where `HasContent()` is `!text.isEmpty || image >= 0 || grid != nil`.
            if s.isThin {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            if s.w * s.h < 2 {
                throw TreeSheetsError.invalidDimensions("More than one cell must be selected.")
            }
            let firstIdx = s.y * g.cols + s.x
            guard s.x >= 0, s.y >= 0, firstIdx >= 0, firstIdx < g.cells.count else {
                throw TreeSheetsError.missingSelection
            }
            let fc = g.cells[firstIdx]
            let firstPath = s.grid + [firstIdx]
            var joinedParts: [String] = []
            let maxY = min(g.rows, s.y + s.h)
            let maxX = min(g.cols, s.x + s.w)
            for y in s.y..<maxY {
                for x in s.x..<maxX {
                    let topIdx = y * g.cols + x
                    let topPath = s.grid + [topIdx]
                    g.cells[topIdx].walk(prefix: topPath) { child, path in
                        if path != firstPath && !child.text.isEmpty {
                            joinedParts.append(child.text)
                        }
                    }
                }
            }
            let fcHasContent = !fc.text.isEmpty || fc.image >= 0 || fc.grid != nil
            if !fcHasContent && joinedParts.isEmpty {
                throw TreeSheetsError.invalidDimensions("There is no content to collapse.")
            }
            let joined = joinedParts.joined(separator: " ")
            try d.change {
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    let firstIdx = s.y * cols + s.x
                    if !joined.isEmpty {
                        let endPos = owner.grid!.cells[firstIdx].text.unicodeScalars.count
                        TreeSheetsRichText.replaceText(
                            &owner.grid!.cells[firstIdx],
                            start: endPos,
                            length: 0,
                            inserted: " " + joined
                        )
                    }
                    for y in s.y..<(s.y + s.h) {
                        for x in s.x..<(s.x + s.w) {
                            let idx = y * cols + x
                            if idx != firstIdx {
                                TreeSheetsGrids.clear(&owner.grid!.cells[idx])
                            }
                        }
                    }
                }
                d.doc.selection = GridSelection(
                    grid: s.grid,
                    x: s.x + (s.w > 1 ? 1 : 0),
                    y: s.y + (s.h > 1 ? 1 : 0),
                    w: s.w - (s.w > 1 ? 1 : 0),
                    h: s.h - (s.h > 1 ? 1 : 0)
                )
                var tracker = d.makeFilterPathTracker()
                _ = try TreeSheetsGrids.removeCells(in: &d.doc, tracker: &tracker)
                d.applyFilterPathTracker(tracker)
                d.doc.selection = GridSelection(grid: s.grid, x: s.x, y: s.y, w: 1, h: 1)
            }

        case "TOGGLECHECK", "CHECKCLICK":
            // Exact C++ `Document::ToggleCheck(bool click)` (`upstream/src/document.h:4819-4851`):
            // - Supports single, multi-cell rectangular, and scattered `extraSelections`.
            // - Returns `NoSel()` (`missingSelection`) on missing/thin selections.
            // - Keeps inline text editing active (`d.editing != nil`), shifting caret offsets by `shift`
            //   (`+2`, `-2`, `-1`, or `0`), clamped to `>= 0`, while preserving rich-text `runs`/`links`.
            let targetPaths = d.multiSelectedCellPaths(recursive: false)
            guard !targetPaths.isEmpty else {
                throw TreeSheetsError.missingSelection
            }
            let isBox: (Cell) -> Bool = { cell in
                cell.text.hasPrefix("☐") || cell.text.hasPrefix("☑")
            }
            let allBoxes = targetPaths.allSatisfy { entry in
                d.doc.cell(at: entry.path).map(isBox) ?? false
            }
            let allTicked = targetPaths.allSatisfy { entry in
                d.doc.cell(at: entry.path)?.text.hasPrefix("☑") == true
            }
            let click = (id == "CHECKCLICK")
            let wasEditing = (d.editing != nil)
            let editingPath = wasEditing ? d.onePath : nil
            d.change({
                for entry in targetPaths {
                    var shift = 0
                    var newUTF16Len = 0
                    d.doc.root.modifyCell(at: entry.path) { k in
                        if !allBoxes {
                            if isBox(k) {
                                newUTF16Len = k.text.utf16.count
                                return
                            }
                            TreeSheetsRichText.replaceText(&k, start: 0, length: 0, inserted: "☐ ")
                            shift = 2
                        } else if allTicked && !click {
                            let scalars = Array(k.text.unicodeScalars)
                            let removeLen = (scalars.count > 1 && scalars[1] == " ") ? 2 : 1
                            TreeSheetsRichText.replaceText(&k, start: 0, length: removeLen, inserted: "")
                            shift = -removeLen
                        } else {
                            TreeSheetsRichText.replaceText(&k, start: 0, length: 1, inserted: allTicked ? "☐" : "☑")
                            shift = 0
                        }
                        newUTF16Len = k.text.utf16.count
                    }
                    if wasEditing, entry.path == editingPath, var currentEdit = d.editing {
                        currentEdit.caret.start = min(newUTF16Len, max(0, currentEdit.caret.start + shift))
                        currentEdit.caret.end = min(newUTF16Len, max(0, currentEdit.caret.end + shift))
                        d.editing = currentEdit
                    }
                }
            }, finishEditing: !wasEditing)
            options.message("")

        case "SPLITCELL":
            // `upstream/src/document.h:3985-4021`: only works in cell text edit mode.
            guard let c, let edit = d.editing, let cellPath = d.onePath else {
                throw TreeSheetsError.invalidDimensions("only works in cell text mode")
            }
            let pos = TreeSheetsTextNavigation.scalarOffset(in: c.text, fromUTF16: min(edit.caret.start, edit.caret.end))
            let totalScalars = c.text.unicodeScalars.count
            let colWidth = (s.x >= 0 && s.x < g.widths.count) ? g.widths[s.x] : options.width
            let border = g.border
            let spacing = g.spacing

            try d.change {
                func makePart(start: Int, count: Int) -> Cell {
                    var piece = Cell(inheritingStyleFrom: c)
                    piece.text = c.text
                    piece.runs = c.runs
                    piece.links = c.links
                    TreeSheetsRichText.replaceText(&piece, start: start, length: count, inserted: "")
                    piece.edited = c.edited
                    return piece
                }

                var first = makePart(start: pos, count: totalScalars - pos)
                let second = makePart(start: 0, count: pos)
                first.image = c.image

                let oldGrid = c.grid
                let prose = c.markdown
                let oldNodeId = c.nodeId

                func makeTwoColGrid(owner: Cell) throws -> Grid {
                    var sub = try Grid(cols: 2, rows: 1, styleCell: owner, defaultWidth: colWidth)
                    sub.border = border
                    sub.spacing = spacing
                    return sub
                }

                var updated = c
                TreeSheetsGrids.clear(&updated)
                updated.markdown = prose
                var outerGrid = try makeTwoColGrid(owner: updated)

                var dest = cellPath
                var holderNodeId: String? = nil
                var imageNodeId: String? = nil

                if let oldGrid {
                    var holder = outerGrid.cells[1]
                    holder.grid = oldGrid
                    var target = outerGrid.cells[0]
                    var innerGrid = try makeTwoColGrid(owner: target)
                    if oldNodeId != nil {
                        holderNodeId = TreeSheetsNodeContent.ensureNodeId(&holder)
                        if first.image >= 0 {
                            imageNodeId = TreeSheetsNodeContent.ensureNodeId(&first)
                        }
                    }
                    innerGrid.cells = [first, second]
                    target.grid = innerGrid
                    outerGrid.cells[0] = target
                    outerGrid.cells[1] = holder
                    dest = cellPath + [0]
                } else {
                    if oldNodeId != nil && first.image >= 0 {
                        imageNodeId = TreeSheetsNodeContent.ensureNodeId(&first)
                    }
                    outerGrid.cells = [first, second]
                }

                updated.grid = outerGrid
                d.doc.root.modifyCell(at: cellPath) { $0 = updated }

                if d.filtered != nil || d.filteredRaw != nil {
                    func remapFilterSet(_ set: Set<CellPath>?) -> Set<CellPath>? {
                        guard let set else { return nil }
                        var next = Set<CellPath>()
                        next.reserveCapacity(set.count + 2)
                        let cellWasIncluded = set.contains(cellPath)
                        for p in set {
                            if p == cellPath {
                                next.insert(cellPath)
                            } else if oldGrid != nil && p.count > cellPath.count && p.starts(with: cellPath) {
                                // Existing subgrid moved under `holder` at `cellPath + [1]`.
                                next.insert(cellPath + [1] + Array(p.dropFirst(cellPath.count)))
                            } else {
                                next.insert(p)
                            }
                        }
                        if cellWasIncluded {
                            // `upstream/src/document.h:3992, 4003`: `first` & `second` inherit `cell->text` filter state.
                            next.insert(dest + [0])
                            next.insert(dest + [1])
                        }
                        return next
                    }
                    d.updateFilteredWithinChange(
                        remapFilterSet(d.filtered),
                        raw: remapFilterSet(d.filteredRaw)
                    )
                }

                if let oldNodeId, (holderNodeId != nil || imageNodeId != nil) {
                    func remapCell(_ node: inout Cell) {
                        if let md = node.markdown {
                            node.markdown = TreeSheetsNodeContent.remapReferences(md) { refId, kind in
                                guard refId == oldNodeId else { return nil }
                                if kind == "grid", let holderNodeId { return holderNodeId }
                                if kind == "image", let imageNodeId { return imageNodeId }
                                return nil
                            }
                        }
                        if node.grid != nil {
                            for idx in node.grid!.cells.indices {
                                remapCell(&node.grid!.cells[idx])
                            }
                        }
                    }
                    remapCell(&d.doc.root)
                }
                d.doc.selection = GridSelection(grid: dest, x: 1, y: 0, w: 1, h: 1)
            }
            d.begin(.start)

        case "FOLD", "FOLDALL", "UNFOLDALL":
            let direct = d.doc.selectedCells(recursive: false)
            let fold = (id == "FOLDALL") || (id == "FOLD" && direct.contains(where: { $0.grid != nil && $0.grid!.folded == false }))
            let targets = d.doc.selectedCells(recursive: id != "FOLD")
            let hasAnyChange = targets.contains { $0.grid != nil && $0.grid!.folded != fold }
            if hasAnyChange {
                try d.apply(recursive: id != "FOLD") { cell in
                    if cell.grid != nil {
                        cell.grid!.folded = fold
                    }
                }
            }

        case "TRANSPOSE":
            // `upstream/src/document.h:3790`: `if (selected.Thin()) { return NoThin(); }`
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            d.change {
                if s.w == g.cols && s.h == g.rows {
                    var transposed = g
                    let oldCols = g.cols
                    let oldRows = g.rows
                    TreeSheetsGrids.transpose(&transposed)
                    d.doc.root.modifyCell(at: s.grid) { $0.grid = transposed }
                    if d.filtered != nil || d.filteredRaw != nil {
                        var tracker = d.makeFilterPathTracker()
                        tracker.didTranspose(in: s.grid, oldCols: oldCols, oldRows: oldRows)
                        d.applyFilterPathTracker(tracker)
                    }
                    d.choose(!s.grid.isEmpty ? d.doc.selectionFor(path: s.grid) : nil)
                } else {
                    var transposedSubgrids: [(path: CellPath, oldCols: Int, oldRows: Int)] = []
                    d.doc.root.modifyCell(at: s.grid) { owner in
                        guard owner.grid != nil else { return }
                        let cols = owner.grid!.cols
                        for y in max(0, s.y)..<min(owner.grid!.rows, s.y + s.h) {
                            for x in max(0, s.x)..<min(cols, s.x + s.w) {
                                let idx = y * cols + x
                                if let sub = owner.grid!.cells[idx].grid {
                                    transposedSubgrids.append((s.grid + [idx], sub.cols, sub.rows))
                                    TreeSheetsGrids.transpose(&owner.grid!.cells[idx].grid!)
                                }
                            }
                        }
                    }
                    if !transposedSubgrids.isEmpty && (d.filtered != nil || d.filteredRaw != nil) {
                        var tracker = d.makeFilterPathTracker()
                        for entry in transposedSubgrids {
                            tracker.didTranspose(in: entry.path, oldCols: entry.oldCols, oldRows: entry.oldRows)
                        }
                        d.applyFilterPathTracker(tracker)
                    }
                }
            }

        case "SORT", "SORTD":
            // `upstream/src/document.h:4335-4345`: reject when `selected.xs != 1 && selected.ys <= 1`.
            if s.w != 1 && s.h <= 1 {
                throw TreeSheetsError.invalidDimensions(
                    "Can't sort: make a 1xN selection to indicate what column to sort on, and what rows to affect"
                )
            }
            guard s.h > 1 else { break }
            let results = d.evaluatedFormulas(variables: options.variables)
            d.change {
                guard var curGrid = d.doc.cell(at: s.grid)?.grid else { return }
                var tracker = d.makeFilterPathTracker()
                var unusedFilter: Set<CellPath>? = nil
                TreeSheetsGrids.sortGrid(
                    &curGrid,
                    selection: s,
                    descending: id == "SORTD",
                    gridPath: s.grid,
                    evaluated: results,
                    filtered: &unusedFilter,
                    tracker: &tracker
                )
                d.doc.root.modifyCell(at: s.grid) { $0.grid = curGrid }
                d.applyFilterPathTracker(tracker)
            }

        case "HIFY", "FLATTEN":
            // `upstream/src/document.h:3806-3845`: accept single cell or whole-grid selection (`IsAll()`);
            // reject other multi-cell / thin selections with `OneCell()`, and cells without subgrids with `NoGrid()`.
            let ownerPath: CellPath?
            if let onePath = d.onePath {
                ownerPath = onePath
            } else if !s.isThin && s.w == g.cols && s.h == g.rows {
                ownerPath = s.grid
            } else {
                ownerPath = nil
            }
            guard let targetOwnerPath = ownerPath else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            guard var targetOwner = d.doc.cell(at: targetOwnerPath),
                  targetOwner.grid != nil else {
                throw TreeSheetsError.invalidDimensions("This operation requires a cell that contains a grid.")
            }
            try d.change {
                var tracker = d.makeFilterPathTracker()
                if id == "FLATTEN" {
                    try TreeSheetsGrids.flatten(&targetOwner, ownerPath: targetOwnerPath, tracker: &tracker)
                } else {
                    try TreeSheetsGrids.hierarchify(&targetOwner, ownerPath: targetOwnerPath, tracker: &tracker)
                }
                d.doc.root.modifyCell(at: targetOwnerPath) { $0 = targetOwner }
                d.applyFilterPathTracker(tracker)
                d.choose(nil)
            }

        case "HSWAP":
            let defaultWidth = options.width
            try d.change {
                var tracker = d.makeFilterPathTracker()
                let nextSel = try TreeSheetsHierarchy.hierarchySwap(
                    in: &d.doc,
                    defaultWidth: defaultWidth,
                    tracker: &tracker
                )
                d.applyFilterPathTracker(tracker)
                d.choose(nextSel)
            }

        case "RESETSTYLE":
            try d.apply(recursive: true) { k in
                TreeSheetsRichText.resetStyle(&k)
            }

        case "RESETCOLOR":
            // `upstream/src/document.h:3538-3547`: resets cell/run/border colors recursively AND resets tag colors
            // to `{g_cellcolor_default (0xffffff), g_tagtextcolor_default (0xff0000)}` when a cell matches an existing tag.
            guard !s.isThin else {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            d.change {
                let existingTagNames = Set(d.doc.tags.map(\.name))
                var tagsToReset = Set<String>()
                func resetCellAndTag(_ cell: inout Cell) {
                    if existingTagNames.contains(cell.text) {
                        tagsToReset.insert(cell.text)
                        cell.background = TreeSheetsConstants.defaultCellBackground
                        if cell.grid != nil {
                            cell.grid!.border = TreeSheetsConstants.defaultGridBorder
                        }
                    } else {
                        TreeSheetsRichText.resetColor(&cell)
                    }
                    if cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            resetCellAndTag(&cell.grid!.cells[idx])
                        }
                    }
                }
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    let maxY = min(owner.grid!.rows, s.y + s.h)
                    let maxX = min(cols, s.x + s.w)
                    for y in max(0, s.y)..<maxY {
                        for x in max(0, s.x)..<maxX {
                            resetCellAndTag(&owner.grid!.cells[y * cols + x])
                        }
                    }
                }
                for tagName in tagsToReset {
                    d.doc.setTag(
                        tagName,
                        background: TreeSheetsConstants.defaultCellBackground,
                        foreground: 0xff0000
                    )
                }
            }

        case "TAGADD", "TAGREMOVE":
            // `upstream/src/document.h:3047, 3774-3787`:
            // - Missing selection (`selected.grid == nullptr`) throws `NoSel()` at the top of `execute`.
            // - Thin selection (`selected.Thin()`) iterates 0 cells via `loopallcellssel(c, false)` and returns
            //   cleanly with zero undo and no error.
            // - `A_TAGADD` stores `{c->cellcolor, c->textcolor}` verbatim (`document.h:3777`), ignoring empty cells
            //   and avoiding no-op undo snapshots.
            let targetPaths = d.multiSelectedCellPaths(recursive: false)
            var nextTags = d.doc.tags
            var mutated = false
            for entry in targetPaths {
                guard let k = d.doc.cell(at: entry.path), !k.text.isEmpty else { continue }
                if id == "TAGADD" {
                    let fg: UInt32 = k.color
                    if let idx = nextTags.firstIndex(where: { $0.name == k.text }) {
                        if nextTags[idx].background != k.background || nextTags[idx].foreground != fg {
                            nextTags[idx].background = k.background
                            nextTags[idx].foreground = fg
                            mutated = true
                        }
                    } else {
                        nextTags.append(TagEntry(name: k.text, background: k.background, foreground: fg))
                        mutated = true
                    }
                } else {
                    let beforeCount = nextTags.count
                    nextTags.removeAll { $0.name == k.text }
                    if nextTags.count != beforeCount {
                        mutated = true
                    }
                }
            }
            if mutated {
                d.change {
                    d.doc.tags = nextTags
                }
            }
            options.message("")

        case "IMAGER":
            // `upstream/src/document.h:3469-3476`, `grid.h:1559` (`ClearImages`):
            // - Missing selection throws `NoSel()` at the top of `execute`.
            // - Thin selection iterates 0 cells via `foreachcellinsel` -> clean no-op with zero undo/dirty.
            // - Direct (non-recursive) clearing only; avoid pushing an undo step when no directly selected cell has an image.
            guard !s.isThin else {
                options.message("")
                return true
            }
            let directCells = d.doc.selectedCells(recursive: false)
            guard directCells.contains(where: { $0.image >= 0 }) else {
                options.message("")
                return true
            }
            try d.apply { $0.image = -1 }
            options.message("")

        case "LINK", "LINKREV", "LINKIMG", "LINKIMGREV":
            // Matches `Document::Action` (`upstream/src/document.h:3845-3873`),
            // `Cell::FindLink` (`upstream/src/cell.h:677-699`), and `Grid::FindLink` (`upstream/src/grid.h:457-467`).
            guard let c, let currentPath = d.onePath else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            let matchImage = (id == "LINKIMG" || id == "LINKIMGREV")
            let forward = (id == "LINK" || id == "LINKIMG")
            let needleText: String
            let targetImageName: String?

            if matchImage {
                guard c.image >= 0 && c.image < d.doc.images.count else {
                    options.message("No image in this cell.")
                    return true
                }
                needleText = ""
                targetImageName = TreeSheetsPictures.pictureName(d.doc.images[c.image])
            } else {
                guard !c.text.isEmpty else {
                    options.message("No text in this cell.")
                    return true
                }
                if let range = textRange(in: d) {
                    let scalars = Array(c.text.unicodeScalars)
                    let lo = max(0, min(scalars.count, range.0))
                    let hi = max(lo, min(scalars.count, range.1))
                    needleText = TreeSheetsTextNavigation.string(from: scalars[lo..<hi])
                } else {
                    needleText = c.text
                }
                guard !needleText.isEmpty else {
                    options.message("No text in this cell.")
                    return true
                }
                targetImageName = nil
            }

            var lastThis = false
            var styleMatch = false

            func findLink(in cell: Cell, path: CellPath, best currentBest: CellPath?) -> CellPath? {
                var best = currentBest
                if let g = cell.grid {
                    if forward {
                        for idx in 0..<g.cells.count {
                            best = findLink(in: g.cells[idx], path: path + [idx], best: best)
                        }
                    } else {
                        for idx in stride(from: g.cells.count - 1, through: 0, by: -1) {
                            best = findLink(in: g.cells[idx], path: path + [idx], best: best)
                        }
                    }
                }
                if path == currentPath {
                    lastThis = true
                    return best
                }
                // `document.h:3867`: root cell (`path.isEmpty`) is never a valid navigation target.
                guard !path.isEmpty else { return best }

                let matched: Bool
                if matchImage {
                    matched = cell.image >= 0
                        && cell.image < d.doc.images.count
                        && (cell.image == c.image
                            || (targetImageName != nil && TreeSheetsPictures.pictureName(d.doc.images[cell.image]) == targetImageName))
                } else {
                    matched = (cell.text == needleText)
                }

                if matched {
                    // `cell.h:686-692`: prefer matching cells with different style/colors over identically styled ones.
                    if c.style != cell.style || c.background != cell.background || c.color != cell.color {
                        if !styleMatch { best = nil }
                        styleMatch = true
                    } else if styleMatch {
                        return best
                    }
                    if best == nil || lastThis {
                        lastThis = false
                        return path
                    }
                }
                return best
            }

            guard let nextPath = findLink(in: d.doc.root, path: [], best: nil) else {
                options.message("No matching cell found!")
                return true
            }
            d.reveal(nextPath)
            if let cb = options.zoomTinyThrough {
                cb()
            } else if let cb = options.zoomTiny {
                cb()
                d.zoomTiny(through: true, options: ViewOptions(shrink: options.shrink))
            } else {
                d.zoomTiny(through: true, options: ViewOptions(shrink: options.shrink))
            }

        default:
            return false
        }

        return true
    }

    @discardableResult
    public static func execute(
        _ id: String,
        on d: SheetDocument,
        options: EditCommandOptions = EditCommandOptions()
    ) throws -> Bool {
        var mutableOptions = options
        return try execute(id, on: d, options: &mutableOptions)
    }
}
