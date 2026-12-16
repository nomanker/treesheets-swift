import Foundation

public enum GridAxis: String, Hashable, Codable, Sendable {
    case column
    case row
}

public enum PasteMode: String, Hashable, Codable, Sendable {
    case fit
    case rows
    case columns
}

/// Tracks logical cell paths across grid insertions, line removals, row sorts, transposes, and subtree replacements.
public struct CellPathTracker: Sendable {
    private var namedPaths: [String: CellPath?] = [:]
    public var trackedSet: Set<CellPath>?
    public var secondaryTrackedSet: Set<CellPath>?

    public init(trackedSet: Set<CellPath>? = nil, secondaryTrackedSet: Set<CellPath>? = nil) {
        self.trackedSet = trackedSet
        self.secondaryTrackedSet = secondaryTrackedSet
    }

    public subscript(key: String) -> CellPath? {
        get { namedPaths[key] ?? nil }
        set { namedPaths[key] = newValue }
    }

    private static func hasPrefix(_ path: CellPath, _ prefix: CellPath) -> Bool {
        guard prefix.count <= path.count else { return false }
        for i in 0..<prefix.count where path[i] != prefix[i] {
            return false
        }
        return true
    }

    private mutating func transformAll(_ transform: (CellPath) -> CellPath?) {
        for (k, maybePath) in namedPaths {
            if let p = maybePath {
                namedPaths[k] = transform(p)
            }
        }
        if let set = trackedSet {
            var next = Set<CellPath>()
            next.reserveCapacity(set.count)
            for p in set {
                if let mapped = transform(p) {
                    next.insert(mapped)
                }
            }
            trackedSet = next
        }
        if let set = secondaryTrackedSet {
            var next = Set<CellPath>()
            next.reserveCapacity(set.count)
            for p in set {
                if let mapped = transform(p) {
                    next.insert(mapped)
                }
            }
            secondaryTrackedSet = next
        }
    }

    public mutating func didInsert(
        in gridPath: CellPath,
        axis: GridAxis,
        index: Int,
        count: Int,
        oldCols: Int
    ) {
        guard count > 0 else { return }
        let newCols = oldCols + (axis == .column ? count : 0)
        transformAll { path in
            guard path.count > gridPath.count, Self.hasPrefix(path, gridPath) else {
                return path
            }
            let linear = path[gridPath.count]
            let oldX = linear % oldCols
            let oldY = linear / oldCols
            let newX = (axis == .column && oldX >= index) ? (oldX + count) : oldX
            let newY = (axis == .row && oldY >= index) ? (oldY + count) : oldY
            var updated = path
            updated[gridPath.count] = newY * newCols + newX
            return updated
        }
    }

    public mutating func didRemoveLines(
        in gridPath: CellPath,
        rows: Bool,
        start: Int,
        count: Int,
        oldCols: Int
    ) {
        guard count > 0 else { return }
        let newCols = rows ? oldCols : (oldCols - count)
        transformAll { path in
            guard path.count > gridPath.count, Self.hasPrefix(path, gridPath) else {
                return path
            }
            let linear = path[gridPath.count]
            let oldX = linear % oldCols
            let oldY = linear / oldCols
            if rows {
                if oldY >= start && oldY < start + count {
                    return nil
                }
                let newY = oldY >= start + count ? (oldY - count) : oldY
                var updated = path
                updated[gridPath.count] = newY * newCols + oldX
                return updated
            } else {
                if oldX >= start && oldX < start + count {
                    return nil
                }
                let newX = oldX >= start + count ? (oldX - count) : oldX
                var updated = path
                updated[gridPath.count] = oldY * newCols + newX
                return updated
            }
        }
    }

    public mutating func didReplaceSubtree(at cellPath: CellPath) {
        transformAll { path in
            if path.count > cellPath.count && Self.hasPrefix(path, cellPath) {
                return nil
            }
            return path
        }
    }

    public mutating func didTranspose(in gridPath: CellPath, oldCols: Int, oldRows: Int) {
        let newCols = oldRows
        transformAll { path in
            guard path.count > gridPath.count, Self.hasPrefix(path, gridPath) else {
                return path
            }
            let linear = path[gridPath.count]
            let oldX = linear % oldCols
            let oldY = linear / oldCols
            var updated = path
            updated[gridPath.count] = oldX * newCols + oldY
            return updated
        }
    }

    public mutating func didPermuteIndices(in gridPath: CellPath, oldToNew: [Int: Int]) {
        guard !oldToNew.isEmpty else { return }
        transformAll { path in
            guard path.count > gridPath.count, Self.hasPrefix(path, gridPath) else {
                return path
            }
            let oldIdx = path[gridPath.count]
            guard let newIdx = oldToNew[oldIdx] else { return path }
            var updated = path
            updated[gridPath.count] = newIdx
            return updated
        }
    }

    /// Replaces tracked paths strictly inside `ownerPath` according to a 1-to-many relative-path map,
    /// preserving all tracked paths outside `ownerPath` (including `ownerPath` itself).
    public mutating func remapSubtreePaths(in ownerPath: CellPath, mapping: [CellPath: [CellPath]]) {
        func remapSet(_ set: Set<CellPath>) -> Set<CellPath> {
            var next = Set<CellPath>()
            next.reserveCapacity(set.count)
            for p in set {
                if p.count > ownerPath.count && Self.hasPrefix(p, ownerPath) {
                    let rel = Array(p.dropFirst(ownerPath.count))
                    if let destinations = mapping[rel] {
                        for destRel in destinations {
                            next.insert(ownerPath + destRel)
                        }
                    }
                } else {
                    next.insert(p)
                }
            }
            return next
        }

        if let set = trackedSet {
            trackedSet = remapSet(set)
        }
        if let set = secondaryTrackedSet {
            secondaryTrackedSet = remapSet(set)
        }
        for (k, maybePath) in namedPaths {
            if let p = maybePath, p.count > ownerPath.count, Self.hasPrefix(p, ownerPath) {
                let rel = Array(p.dropFirst(ownerPath.count))
                namedPaths[k] = mapping[rel]?.first.map { ownerPath + $0 }
            }
        }
    }

    /// Extracts and removes paths inside rectangle `[x..<x+w, y..<y+h]` of `gridPath` before `wrap` compacts the grid.
    internal mutating func extractWrappedPaths(
        in gridPath: CellPath,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        oldCols: Int
    ) -> (primary: [(localIdx: Int, tail: CellPath)], secondary: [(localIdx: Int, tail: CellPath)]) {
        func extract(from set: inout Set<CellPath>?) -> [(localIdx: Int, tail: CellPath)] {
            guard var current = set else { return [] }
            var extracted: [(localIdx: Int, tail: CellPath)] = []
            var kept = Set<CellPath>()
            kept.reserveCapacity(current.count)
            for p in current {
                if p.count > gridPath.count && Self.hasPrefix(p, gridPath) {
                    let linear = p[gridPath.count]
                    let px = linear % oldCols
                    let py = linear / oldCols
                    if px >= x && px < x + w && py >= y && py < y + h {
                        let localIdx = (py - y) * w + (px - x)
                        extracted.append((localIdx, Array(p.dropFirst(gridPath.count + 1))))
                        continue
                    }
                }
                kept.insert(p)
            }
            current = kept
            set = current
            return extracted
        }
        let primary = extract(from: &trackedSet)
        let secondary = extract(from: &secondaryTrackedSet)
        return (primary, secondary)
    }

    /// Re-inserts paths previously extracted by `extractWrappedPaths` under the new wrapper cell at `(x, y)`.
    internal mutating func restoreWrappedPaths(
        in gridPath: CellPath,
        wrapperLinearIndex: Int,
        extracted: (primary: [(localIdx: Int, tail: CellPath)], secondary: [(localIdx: Int, tail: CellPath)])
    ) {
        if trackedSet != nil {
            for item in extracted.primary {
                trackedSet?.insert(gridPath + [wrapperLinearIndex, item.localIdx] + item.tail)
            }
        }
        if secondaryTrackedSet != nil {
            for item in extracted.secondary {
                secondaryTrackedSet?.insert(gridPath + [wrapperLinearIndex, item.localIdx] + item.tail)
            }
        }
    }
}

public enum TreeSheetsGrids {
    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    public static func hasHeading(_ c: Cell) -> Bool {
        !c.text.isEmpty || !c.note.isEmpty || c.image >= 0 || c.nodeId != nil || c.markdown != nil
    }

    public static func insert(
        in g: inout Grid,
        axis: GridAxis,
        index: Int,
        count: Int = 1,
        colWidth: Int = 80
    ) throws {
        let cols = g.cols + (axis == .column ? count : 0)
        let rows = g.rows + (axis == .row ? count : 0)
        guard cols >= 1, rows >= 1, cols * rows <= TreeSheetsConstants.maxCells else {
            throw TreeSheetsError.invalidDimensions("Grid is too large.")
        }
        let previous = g.cells
        let oldCols = g.cols
        func source(_ x: Int, _ y: Int) -> Cell {
            previous[y * oldCols + x]
        }

        var cells: [Cell] = []
        cells.reserveCapacity(cols * rows)
        for y in 0..<rows {
            for x in 0..<cols {
                if axis == .column && x >= index && x < index + count {
                    cells.append(Cell(inheritingStyleFrom: source(max(0, index - 1), y)))
                } else if axis == .row && y >= index && y < index + count {
                    cells.append(Cell(inheritingStyleFrom: source(x, max(0, index - 1))))
                } else {
                    let srcX = x - ((axis == .column && x >= index) ? count : 0)
                    let srcY = y - ((axis == .row && y >= index) ? count : 0)
                    cells.append(source(srcX, srcY))
                }
            }
        }
        if axis == .column {
            let clampedIdx = max(0, min(g.widths.count, index))
            let insertedWidths = Array(repeating: max(5, colWidth), count: count)
            g.widths = Array(g.widths[0..<clampedIdx]) + insertedWidths + Array(g.widths[clampedIdx..<g.widths.count])
        }
        g.cols = cols
        g.rows = rows
        g.cells = cells
        g.setOrient()
    }

    @discardableResult
    public static func expand(
        in doc: inout Sheet,
        first: Bool = false,
        defaultWidth: Int = 80,
        tracker: inout CellPathTracker
    ) throws -> Cell {
        guard var s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard var g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        if s.w == 0 {
            let oldCols = g.cols
            // `upstream/src/grid.h:733` & `cell.h:773-775`: inserted column inherits owner cell's column width.
            let ownerColWidth: Int
            if let lastIdx = s.grid.last,
               let parentGrid = doc.root.cell(at: Array(s.grid.dropLast()))?.grid,
               parentGrid.cols > 0 {
                let col = lastIdx % parentGrid.cols
                ownerColWidth = (col >= 0 && col < parentGrid.widths.count) ? parentGrid.widths[col] : defaultWidth
            } else {
                ownerColWidth = defaultWidth
            }
            try insert(in: &g, axis: .column, index: s.x, colWidth: ownerColWidth)
            tracker.didInsert(in: s.grid, axis: .column, index: s.x, count: 1, oldCols: oldCols)
            s.w = 1
            if first { s.y = 0 }
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            doc.selection = s
        } else if s.h == 0 {
            let oldCols = g.cols
            try insert(in: &g, axis: .row, index: s.y)
            tracker.didInsert(in: s.grid, axis: .row, index: s.y, count: 1, oldCols: oldCols)
            s.h = 1
            if first { s.x = 0 }
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            doc.selection = s
        }
        return g.cells[s.y * g.cols + s.x]
    }

    @discardableResult
    public static func expand(in doc: inout Sheet, first: Bool = false, defaultWidth: Int = 80) throws -> Cell {
        var tracker = CellPathTracker()
        return try expand(in: &doc, first: first, defaultWidth: defaultWidth, tracker: &tracker)
    }

    public static func clear(_ c: inout Cell) {
        c.text = ""
        c.grid = nil
        c.image = -1
        c.runs = []
        c.links = []
        if c.type == 6 {
            c.type = 0
        }
        c.markdown = nil
    }

    private static func detachGrid(in doc: inout Sheet, selection s: GridSelection, tracker: inout CellPathTracker) {
        guard !s.grid.isEmpty else { return }
        doc.root.modifyCell(at: s.grid) { $0.grid = nil }
        tracker.didReplaceSubtree(at: s.grid)
        if doc.within(doc.view, ancestor: s.grid) {
            doc.view = Array(s.grid.dropLast())
        }
        doc.selection = doc.selectionFor(path: s.grid)
    }

    private static func removeLines(in g: inout Grid, rows: Bool, start: Int, count: Int) {
        if rows {
            let from = start * g.cols
            g.cells.removeSubrange(from..<(from + count * g.cols))
            g.rows -= count
        } else {
            let oldCols = g.cols
            g.cells = g.cells.enumerated().compactMap { i, cell in
                let col = i % oldCols
                return (col < start || col >= start + count) ? cell : nil
            }
            g.widths.removeSubrange(start..<(start + count))
            g.cols -= count
        }
        g.setOrient()
    }

    public static func removeLine(in doc: inout Sheet, before: Bool, tracker: inout CellPathTracker) throws {
        guard var s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard var g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        guard s.w != 0 || s.h != 0 else { return }
        let rows = (s.w != 0 && s.h == 0)
        let start = (rows ? s.y : s.x) - (before ? 1 : 0)
        let limit = rows ? g.rows : g.cols
        guard start >= 0 && start < limit else { return }
        if limit == 1 {
            detachGrid(in: &doc, selection: s, tracker: &tracker)
        } else {
            let oldCols = g.cols
            removeLines(in: &g, rows: rows, start: start, count: 1)
            tracker.didRemoveLines(in: s.grid, rows: rows, start: start, count: 1, oldCols: oldCols)
            if rows {
                s.y = start
            } else {
                s.x = start
            }
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            doc.selection = s
        }
    }

    public static func removeLine(in doc: inout Sheet, before: Bool) throws {
        var tracker = CellPathTracker()
        try removeLine(in: &doc, before: before, tracker: &tracker)
    }

    @discardableResult
    public static func removeCells(
        in doc: inout Sheet,
        moving: Bool = false,
        tracker: inout CellPathTracker
    ) throws -> Bool {
        guard var s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard var g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        if s.w == 0 || s.h == 0 {
            return false
        }

        for y in s.y..<(s.y + s.h) where y >= 0 && y < g.rows {
            for x in s.x..<(s.x + s.w) where x >= 0 && x < g.cols {
                let idx = y * g.cols + x
                clear(&g.cells[idx])
                if moving {
                    g.cells[idx].note = ""
                    g.cells[idx].nodeId = nil
                }
                tracker.didReplaceSubtree(at: s.grid + [idx])
            }
        }

        var rows = true
        var cols = true
        for (i, c) in g.cells.enumerated() {
            if c.isVacant { continue }
            let x = i % g.cols
            let y = i / g.cols
            if x >= s.x && x < s.x + s.w { cols = false }
            if y >= s.y && y < s.y + s.h { rows = false }
        }
        if rows && cols && ((s.w == g.cols) != (s.h == g.rows)) {
            rows = (s.w == g.cols)
            cols = !rows
        }
        if !rows && !cols {
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            return s.w == 1 && s.h == 1
        }

        let byRow = rows && (!cols || s.w >= s.h)
        if byRow ? (s.h == g.rows) : (s.w == g.cols) {
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            detachGrid(in: &doc, selection: s, tracker: &tracker)
        } else {
            let oldCols = g.cols
            let start = byRow ? s.y : s.x
            let count = byRow ? s.h : s.w
            removeLines(in: &g, rows: byRow, start: start, count: count)
            tracker.didRemoveLines(in: s.grid, rows: byRow, start: start, count: count, oldCols: oldCols)
            s.w = byRow ? 1 : 0
            s.h = byRow ? 0 : 1
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            doc.selection = s
        }
        return false
    }

    @discardableResult
    public static func removeCells(in doc: inout Sheet, moving: Bool = false) throws -> Bool {
        var tracker = CellPathTracker()
        return try removeCells(in: &doc, moving: moving, tracker: &tracker)
    }

    public static func block(in doc: Sheet) throws -> Grid {
        guard let s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard let g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        guard !s.isThin else {
            throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
        }
        var out = try Grid(
            cols: s.w,
            rows: s.h,
            border: g.border,
            spacing: g.spacing,
            folded: false,
            cells: doc.selectedCells(recursive: false)
        )
        out.widths = Array(g.widths[s.x..<(s.x + s.w)])
        return out
    }

    public static func mergeGrid(
        into g: inout Grid,
        gridPath: CellPath,
        source: Grid,
        selection s: inout GridSelection,
        ownerSlot: (x: Int, y: Int)?,
        mode: PasteMode,
        tracker: inout CellPathTracker
    ) throws {
        func isEmptySlot(x: Int, y: Int, in grid: Grid) -> Bool {
            if let ownerSlot, ownerSlot.x == x && ownerSlot.y == y {
                return true
            }
            return grid.cells[y * grid.cols + x].isVacant
        }

        func firstConflict(columns: Bool) -> Int {
            let count = columns ? source.cols : source.rows
            let length = columns ? source.rows : source.cols
            for k in 0..<count {
                for i in 0..<length {
                    let x = s.x + (columns ? k : i)
                    let y = s.y + (columns ? i : k)
                    if x < g.cols && y < g.rows && !isEmptySlot(x: x, y: y, in: g) {
                        return k
                    }
                }
            }
            return count
        }

        var addRows = 0
        var addCols = 0
        switch mode {
        case .rows:
            addRows = source.rows - 1
        case .columns:
            addCols = source.cols - 1
        case .fit:
            let r = source.rows - firstConflict(columns: false)
            let c = source.cols - firstConflict(columns: true)
            if c < r || (c == r && source.cols > source.rows) {
                addCols = c
            } else {
                addRows = r
            }
        }

        var currentOwnerSlot = ownerSlot
        func trackInsert(axis: GridAxis, index: Int, count: Int) throws {
            guard count > 0 else { return }
            let oldCols = g.cols
            try insert(in: &g, axis: axis, index: index, count: count)
            tracker.didInsert(in: gridPath, axis: axis, index: index, count: count, oldCols: oldCols)
            if let slot = currentOwnerSlot {
                if axis == .column && slot.x >= index {
                    currentOwnerSlot = (slot.x + count, slot.y)
                } else if axis == .row && slot.y >= index {
                    currentOwnerSlot = (slot.x, slot.y + count)
                }
            }
        }

        if addRows > 0 {
            try trackInsert(axis: .row, index: s.y + source.rows - addRows, count: addRows)
        }
        if addCols > 0 {
            try trackInsert(axis: .column, index: s.x + source.cols - addCols, count: addCols)
        }
        if s.x + source.cols > g.cols {
            try trackInsert(axis: .column, index: g.cols, count: s.x + source.cols - g.cols)
        }
        if s.y + source.rows > g.rows {
            try trackInsert(axis: .row, index: g.rows, count: s.y + source.rows - g.rows)
        }

        for x in 0..<source.cols {
            let col = x + s.x
            var allVacant = true
            for y in 0..<g.rows {
                let isOwner = (currentOwnerSlot?.x == col && currentOwnerSlot?.y == y)
                if !isOwner && !g.cells[y * g.cols + col].isVacant {
                    allVacant = false
                    break
                }
            }
            let srcWidth = x < source.widths.count ? source.widths[x] : 80
            g.widths[col] = allVacant ? srcWidth : max(g.widths[col], srcWidth)
        }

        for y in 0..<source.rows {
            for x in 0..<source.cols {
                let destIdx = (s.y + y) * g.cols + (s.x + x)
                g.cells[destIdx] = source.cells[y * source.cols + x]
                tracker.didReplaceSubtree(at: gridPath + [destIdx])
            }
        }
        s.w = min(g.cols - s.x, s.w + source.cols - 1)
        s.h = min(g.rows - s.y, s.h + source.rows - 1)
    }

    @discardableResult
    public static func pasteCell(
        in doc: inout Sheet,
        source rawSource: Cell,
        selection s: inout GridSelection,
        width: Int = 0,
        mode explicitMode: PasteMode? = nil,
        moving: Bool = false,
        tracker: inout CellPathTracker
    ) throws -> CellPath {
        let resolvedMode: PasteMode = explicitMode ?? (s.w == 0 ? .columns : (s.h == 0 ? .rows : .fit))
        guard var g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        if s.w == 0 {
            let oldCols = g.cols
            try insert(in: &g, axis: .column, index: s.x)
            tracker.didInsert(in: s.grid, axis: .column, index: s.x, count: 1, oldCols: oldCols)
            s.w = 1
        }
        if s.h == 0 {
            let oldCols = g.cols
            try insert(in: &g, axis: .row, index: s.y)
            tracker.didInsert(in: s.grid, axis: .row, index: s.y, count: 1, oldCols: oldCols)
            s.h = 1
        }
        // Write expanded grid back before `copyWithReferences` walks `doc.root` for occupied IDs
        doc.root.modifyCell(at: s.grid) { $0.grid = g }

        let targetLinear = s.y * g.cols + s.x
        var c = g.cells[targetLinear]
        let source = TreeSheetsNodeContent.copyWithReferences(
            rawSource,
            root: doc.root,
            destination: c,
            keepIds: moving
        )

        if source.grid == nil || hasHeading(source) {
            c.note = source.note
        }
        c.markdown = source.markdown
        if let srcId = source.nodeId, c.nodeId == nil {
            c.nodeId = srcId
        }
        if !source.text.isEmpty {
            c.text = source.text
            c.runs = source.runs
            c.links = source.links
            c.background = source.background
            c.color = source.color
            c.style = source.style
            c.edited = nowMillis()
            c.type = source.type
        }
        if source.image >= 0 {
            c.image = source.image
        }
        if width > 0 && (source.grid == nil || !c.text.isEmpty) {
            g.widths[s.x] = max(g.widths[s.x], width)
        }
        g.cells[targetLinear] = c

        guard var children = source.grid else {
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            return s.grid + [s.y * g.cols + s.x]
        }

        if hasHeading(c) {
            let offset = Int(c.size) - Int(source.size)
            if offset != 0 {
                // Match `upstream/src/cell.h:627-629` & `text.h:280-283` (`gridclone->RelSize(offset, pathscalebias)`):
                // clamp adjusted subgrid sizes to `[-32 - pathscalebias, 8 + pathscalebias]`.
                let bias = Int(doc.viewSizeBias())
                let minRelsize = -32 - bias
                let maxRelsize = 8 + bias
                func adjustSize(_ cell: inout Cell) {
                    let (candidate, overflow) = Int(cell.size).addingReportingOverflow(offset)
                    let clamped = overflow
                        ? (offset > 0 ? maxRelsize : minRelsize)
                        : max(minRelsize, min(maxRelsize, candidate))
                    cell.size = Int32(clamping: clamped)
                    if cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            adjustSize(&cell.grid!.cells[idx])
                        }
                    }
                }
                for idx in children.cells.indices {
                    adjustSize(&children.cells[idx])
                }
            }
            c.grid = children
            g.cells[targetLinear] = c
            tracker.didReplaceSubtree(at: s.grid + [targetLinear])
            doc.root.modifyCell(at: s.grid) { $0.grid = g }
            return s.grid + [targetLinear]
        }

        try mergeGrid(
            into: &g,
            gridPath: s.grid,
            source: children,
            selection: &s,
            ownerSlot: (s.x, s.y),
            mode: resolvedMode,
            tracker: &tracker
        )
        doc.root.modifyCell(at: s.grid) { $0.grid = g }
        return s.grid + [s.y * g.cols + s.x]
    }

    @discardableResult
    public static func pasteCell(
        in doc: inout Sheet,
        source: Cell,
        selection: GridSelection? = nil,
        width: Int = 0,
        mode: PasteMode? = nil,
        moving: Bool = false
    ) throws -> Cell {
        var s = try selection ?? {
            guard let sel = doc.selection else { throw TreeSheetsError.missingSelection }
            return sel
        }()
        let useDocSelection = (selection == nil)
        var tracker = CellPathTracker()
        let resultPath = try pasteCell(
            in: &doc,
            source: source,
            selection: &s,
            width: width,
            mode: mode,
            moving: moving,
            tracker: &tracker
        )
        if useDocSelection {
            doc.selection = s
        }
        return doc.requireCell(at: resultPath)
    }

    public static func pasteBlock(
        in doc: inout Sheet,
        source: Grid,
        mode: PasteMode? = nil,
        tracker: inout CellPathTracker
    ) throws {
        guard var s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        if s.w * s.h > 1 {
            let one: Cell? = (source.cells.count == 1) ? source.cells[0] : nil
            let pattern: Grid
            if let one, let sub = one.grid, !hasHeading(one) {
                pattern = sub
            } else {
                pattern = source
            }
            if s.w % pattern.cols == 0 && s.h % pattern.rows == 0 {
                guard var g = doc.root.cell(at: s.grid)?.grid else {
                    throw TreeSheetsError.missingSelection
                }
                var ids = TreeSheetsNodeContent.occupiedIds(in: doc.root)
                for y in stride(from: s.y, to: s.y + s.h, by: pattern.rows) {
                    for x in stride(from: s.x, to: s.x + s.w, by: pattern.cols) {
                        var slots: [Cell] = []
                        slots.reserveCapacity(pattern.cols * pattern.rows)
                        for py in 0..<pattern.rows {
                            for px in 0..<pattern.cols {
                                slots.append(g.cells[(y + py) * g.cols + (x + px)])
                            }
                        }
                        let copies = TreeSheetsNodeContent.copyCellsWithReferences(
                            sources: pattern.cells,
                            destinations: slots,
                            occupied: ids
                        )
                        for copied in copies {
                            copied.walk { child, _ in
                                if let id = child.nodeId { ids.insert(id) }
                            }
                        }
                        for (i, copied) in copies.enumerated() {
                            let destIdx = (y + (i / pattern.cols)) * g.cols + (x + (i % pattern.cols))
                            g.cells[destIdx] = copied
                            tracker.didReplaceSubtree(at: s.grid + [destIdx])
                        }
                    }
                }
                for x in 0..<s.w {
                    let pw = pattern.widths[x % pattern.cols]
                    g.widths[s.x + x] = max(g.widths[s.x + x], pw)
                }
                doc.root.modifyCell(at: s.grid) { $0.grid = g }
                return
            }
            s.w = 1
            s.h = 1
            doc.selection = s
        }

        if source.cells.count == 1 {
            _ = try pasteCell(
                in: &doc,
                source: source.cells[0],
                selection: &s,
                width: source.widths.first ?? 0,
                mode: mode,
                tracker: &tracker
            )
            doc.selection = s
        } else {
            var container = Cell()
            container.grid = source
            _ = try pasteCell(
                in: &doc,
                source: container,
                selection: &s,
                width: 0,
                mode: mode,
                tracker: &tracker
            )
            doc.selection = s
        }
    }

    public static func pasteBlock(in doc: inout Sheet, source: Grid, mode: PasteMode? = nil) throws {
        var tracker = CellPathTracker()
        try pasteBlock(in: &doc, source: source, mode: mode, tracker: &tracker)
    }

    /// Exact C++ `System::IsTSV` (`upstream/src/system.h:868-873`):
    /// tab-separated text (unlike tab-indented outlines) contains a `'\t'` *after* a line's leading
    /// `' '` / `'\t'` indentation (`System::CountCol`).
    public static func isTSV(_ lines: [String]) -> Bool {
        for line in lines {
            let col = TreeSheetsExchange.countLeadingIndent(line)
            if line.unicodeScalars.dropFirst(col).contains("\t") {
                return true
            }
        }
        return false
    }

    /// Pastes plain/TSV/indented text into `d` (`R006`, `R040`, `upstream/src/document.h:4233-4236, 4284-4305`).
    public static func pasteText(in d: SheetDocument, input: String, forceTable: Bool = false) throws {
        let normalized = input
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.isEmpty else { return }

        // Multi-line tab-indented outlines (e.g. `"\tChild 1\n\t\tGrandchild 1"`) have NO tab after leading
        // indentation and must be parsed as indented outlines (`System::IsTSV`), never flat TSV tables.
        // Single-line leading-tab TSV (e.g. `"\tTotal"` when not inline-editing) preserves R006 empty first column.
        let singleLineLeadingTab = lines.count == 1 && lines[0].hasPrefix("\t")
        let tabular = forceTable || ((d.editing == nil || lines.count > 1) && (isTSV(lines) || singleLineLeadingTab))

        if lines.count == 1 && !tabular {
            let text = TreeSheetsRichText.filterControls(lines[0])
            if let editState = d.editing, let one = d.one {
                let utf16 = Array(one.text.utf16)
                let rawLo = min(editState.caret.start, editState.caret.end)
                let rawHi = max(editState.caret.start, editState.caret.end)
                let cStart = max(0, min(utf16.count, rawLo))
                let cEnd = max(cStart, min(utf16.count, rawHi))
                let prefix = String(utf16CodeUnits: Array(utf16[0..<cStart]), count: cStart)
                let suffix = String(utf16CodeUnits: Array(utf16[cEnd..<utf16.count]), count: utf16.count - cEnd)
                d.edit(prefix + text + suffix)
                let nextPos = cStart + text.utf16.count
                if var updatedEdit = d.editing {
                    updatedEdit.caret.start = nextPos
                    updatedEdit.caret.end = nextPos
                    updatedEdit.caret.backward = false
                    d.editing = updatedEdit
                }
                return
            }
            d.change {
                guard var s = d.doc.selection else { return }
                var tracker = d.makeFilterPathTracker()
                if s.w == 0 || s.h == 0 {
                    _ = try? expand(in: &d.doc, tracker: &tracker)
                    s = d.doc.selection ?? s
                }
                d.doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    let rows = owner.grid!.rows
                    for y in s.y..<min(rows, s.y + s.h) {
                        for x in s.x..<min(cols, s.x + s.w) {
                            let idx = y * cols + x
                            owner.grid!.cells[idx].text = text
                            owner.grid!.cells[idx].runs = []
                            owner.grid!.cells[idx].links = []
                            // Match `EndFormulaEdit(c, false)` in `upstream/src/document.h:4170-4174, 4226`:
                            // any cell receiving `"=..."` becomes `CT_FORMULA` (6); non-formula text reverts `CT_FORMULA` to `CT_DATA` (0).
                            if text.utf16.count > 1 && text.hasPrefix("=") {
                                owner.grid!.cells[idx].type = 6
                            } else if owner.grid!.cells[idx].type == 6 {
                                owner.grid!.cells[idx].type = 0
                            }
                            owner.grid!.cells[idx].edited = nowMillis()
                        }
                    }
                }
                d.applyFilterPathTracker(tracker)
            }
            if d.one != nil {
                d.begin(.end)
            }
            return
        }

        let sourceGrid = tabular
            ? try TreeSheetsExchange.delimited(input, separator: "\t")
            : try TreeSheetsExchange.indented(lines.joined(separator: "\n"), clampDepth: true)

        try d.change {
            guard var s = d.doc.selection else {
                throw TreeSheetsError.missingSelection
            }
            let mode: PasteMode = (s.w == 0) ? .columns : ((s.h == 0) ? .rows : .fit)
            if s.w * s.h > 1 {
                s.w = 1
                s.h = 1
                d.doc.selection = s
            }
            var tracker = d.makeFilterPathTracker()
            let dest = try expand(in: &d.doc, tracker: &tracker)
            s = d.doc.selection!
            guard var g = d.doc.root.cell(at: s.grid)?.grid else { return }
            if hasHeading(dest) {
                let idx = s.y * g.cols + s.x
                g.cells[idx].grid = sourceGrid
                tracker.didReplaceSubtree(at: s.grid + [idx])
            } else {
                try mergeGrid(
                    into: &g,
                    gridPath: s.grid,
                    source: sourceGrid,
                    selection: &s,
                    ownerSlot: (s.x, s.y),
                    mode: mode,
                    tracker: &tracker
                )
            }
            d.doc.root.modifyCell(at: s.grid) { $0.grid = g }
            d.doc.selection = s
            d.applyFilterPathTracker(tracker)
        }
    }

    /// Drag-moves or drag-copies a single cell to another slot or thin insertion line (`R038`).
    @discardableResult
    public static func dragCell(
        in d: SheetDocument,
        from: GridSelection,
        to: GridSelection,
        copy: Bool
    ) throws -> Bool {
        if from.w != 1 || from.h != 1 || from == to || to.w > 1 || to.h > 1 || (to.w == 0 && to.h == 0) {
            return false
        }
        guard let g = d.doc.root.cell(at: from.grid)?.grid,
              from.x >= 0, from.x < g.cols, from.y >= 0, from.y < g.rows else {
            return false
        }
        let i = from.y * g.cols + from.x
        let source = g.cells[i]
        let sourcePath = from.grid + [i]
        if !copy && d.doc.within(to.grid, ancestor: sourcePath) {
            return false
        }
        guard let destGrid = d.doc.root.cell(at: to.grid)?.grid else {
            return false
        }
        let targetPath: CellPath? = (to.w > 0 && to.h > 0)
            ? (to.grid + [to.y * destGrid.cols + to.x])
            : nil
        let ancestor = (targetPath != nil) && d.doc.within(sourcePath, ancestor: targetPath!)
        let removeSource = !copy && !ancestor
        // When a sub-grid replaces its ancestor's grid, the old subtree disappears during the paste.
        let keepIds = removeSource || (ancestor && source.grid != nil)
        let fromColWidth = g.widths[from.x]

        try d.change {
            var drop = to
            let sourceId = source.nodeId
            var tracker = d.makeFilterPathTracker()
            tracker["source"] = sourcePath
            tracker["view"] = d.doc.view
            tracker["destination"] = to.grid

            let pastedPath = try pasteCell(
                in: &d.doc,
                source: source,
                selection: &drop,
                width: fromColWidth,
                mode: nil,
                moving: keepIds,
                tracker: &tracker
            )
            tracker["target"] = pastedPath

            if removeSource, let currentSourcePath = tracker["source"] {
                d.doc.selection = d.doc.selectionFor(path: currentSourcePath)
                _ = try removeCells(in: &d.doc, moving: true, tracker: &tracker)
            }

            if keepIds,
               let sourceId,
               let finalTargetPath = tracker["target"],
               let targetNodeId = d.doc.cell(at: finalTargetPath)?.nodeId,
               sourceId != targetNodeId {
                remapMarkdownReferences(in: &d.doc.root, aliases: [sourceId: targetNodeId])
            }

            if let viewPath = tracker["view"] {
                d.doc.view = viewPath
            }
            d.applyFilterPathTracker(tracker)
            let targetLocation = tracker["target"] ?? tracker["destination"] ?? []
            d.reveal(targetLocation)
        }
        return true
    }

    internal static func remapMarkdownReferences(in cell: inout Cell, aliases: [String: String]) {
        guard !aliases.isEmpty else { return }
        if let md = cell.markdown {
            cell.markdown = TreeSheetsNodeContent.remapReferences(md) { id, _ in aliases[id] }
        }
        if cell.grid != nil {
            for idx in cell.grid!.cells.indices {
                remapMarkdownReferences(in: &cell.grid!.cells[idx], aliases: aliases)
            }
        }
    }

    public static func wrap(in doc: inout Sheet, tracker: inout CellPathTracker) throws {
        guard let s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard !s.isThin else {
            throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
        }
        guard var g = doc.root.cell(at: s.grid)?.grid else {
            throw TreeSheetsError.missingSelection
        }
        let extractedWrapped = tracker.extractWrappedPaths(
            in: s.grid,
            x: s.x,
            y: s.y,
            w: s.w,
            h: s.h,
            oldCols: g.cols
        )
        var parent = Cell(inheritingStyleFrom: g.cells[s.y * g.cols + s.x])
        parent.grid = try block(in: doc)

        // The original entries are being moved into a subgrid. References now belong to those copies.
        for y in s.y..<(s.y + s.h) {
            for x in s.x..<(s.x + s.w) {
                g.cells[y * g.cols + x].nodeId = nil
            }
        }
        g.cells[s.y * g.cols + s.x].text = "."
        doc.root.modifyCell(at: s.grid) { $0.grid = g }

        if s.w > 1 {
            doc.selection = GridSelection(grid: s.grid, x: s.x + 1, y: s.y, w: s.w - 1, h: s.h)
            _ = try removeCells(in: &doc, tracker: &tracker)
        }
        if s.h > 1 {
            doc.selection = GridSelection(grid: s.grid, x: s.x, y: s.y + 1, w: 1, h: s.h - 1)
            _ = try removeCells(in: &doc, tracker: &tracker)
        }
        var finalCols = g.cols
        doc.root.modifyCell(at: s.grid) { owner in
            guard let cols = owner.grid?.cols else { return }
            finalCols = cols
            owner.grid?.cells[s.y * cols + s.x] = parent
        }
        tracker.restoreWrappedPaths(
            in: s.grid,
            wrapperLinearIndex: s.y * finalCols + s.x,
            extracted: extractedWrapped
        )
        doc.selection = GridSelection(grid: s.grid, x: s.x, y: s.y, w: 1, h: 1)
    }

    public static func wrap(in doc: inout Sheet) throws {
        var tracker = CellPathTracker()
        try wrap(in: &doc, tracker: &tracker)
    }

    public static func transpose(_ g: inout Grid) {
        let newCols = g.rows
        let newRows = g.cols
        let oldCols = g.cols
        let oldCells = g.cells
        let cells = (0..<oldCells.count).map { i in
            oldCells[(i % newCols) * oldCols + (i / newCols)]
        }
        let fallbackWidth = g.widths.last ?? 80
        let widths = (0..<newCols).map { x in
            x < g.widths.count ? g.widths[x] : fallbackWidth
        }
        g.cols = newCols
        g.rows = newRows
        g.widths = widths
        g.cells = cells
        g.setOrient()
    }

    /// Sorts rows in `s.y..<(s.y + s.h)` starting comparison at column `s.x` (`R098`),
    /// and updates `filtered` cell paths (`R064`) when supplied.
    public static func sortGrid(
        _ g: inout Grid,
        selection s: GridSelection,
        descending: Bool,
        gridPath: CellPath? = nil,
        evaluated: [CellPath: String]? = nil,
        filtered: inout Set<CellPath>?
    ) {
        guard s.h > 1, g.cols > 0 else { return }
        let baseGridPath = gridPath ?? s.grid
        let maxH = min(s.h, g.rows - s.y)
        guard maxH > 1 else { return }

        let rowLabels: [[String]] = (0..<maxH).map { i in
            let y = s.y + i
            return (0..<g.cols).map { x in
                let idx = y * g.cols + x
                let raw = evaluated?[baseGridPath + [idx]] ?? g.cells[idx].text
                return raw.lowercased()
            }
        }

        var rowOrder = Array(0..<maxH)
        rowOrder.sort { a, b in
            for j in 0..<g.cols {
                let x = (j + max(0, s.x)) % g.cols
                let l = rowLabels[a][x]
                let r = rowLabels[b][x]
                if l != r {
                    return descending ? (l > r) : (l < r)
                }
            }
            return a < b
        }

        let originalRows: [[Cell]] = (0..<maxH).map { i in
            let y = s.y + i
            return Array(g.cells[(y * g.cols)..<((y + 1) * g.cols)])
        }

        var indexPermutation: [Int: Int] = [:]
        for (newOffset, oldOffset) in rowOrder.enumerated() {
            let newY = s.y + newOffset
            let oldY = s.y + oldOffset
            for x in 0..<g.cols {
                g.cells[newY * g.cols + x] = originalRows[oldOffset][x]
                if oldY != newY {
                    indexPermutation[oldY * g.cols + x] = newY * g.cols + x
                }
            }
        }

        if filtered != nil && !indexPermutation.isEmpty {
            var tracker = CellPathTracker(trackedSet: filtered)
            tracker.didPermuteIndices(in: baseGridPath, oldToNew: indexPermutation)
            filtered = tracker.trackedSet
        }
    }

    public static func sortGrid(
        _ g: inout Grid,
        selection s: GridSelection,
        descending: Bool,
        gridPath: CellPath? = nil,
        evaluated: [CellPath: String]? = nil,
        filtered: inout Set<CellPath>?,
        tracker: inout CellPathTracker
    ) {
        guard s.h > 1, g.cols > 0 else { return }
        let baseGridPath = gridPath ?? s.grid
        let maxH = min(s.h, g.rows - s.y)
        guard maxH > 1 else { return }

        let rowLabels: [[String]] = (0..<maxH).map { i in
            let y = s.y + i
            return (0..<g.cols).map { x in
                let idx = y * g.cols + x
                let raw = evaluated?[baseGridPath + [idx]] ?? g.cells[idx].text
                return raw.lowercased()
            }
        }

        var rowOrder = Array(0..<maxH)
        rowOrder.sort { a, b in
            for j in 0..<g.cols {
                let x = (j + max(0, s.x)) % g.cols
                let l = rowLabels[a][x]
                let r = rowLabels[b][x]
                if l != r {
                    return descending ? (l > r) : (l < r)
                }
            }
            return a < b
        }

        let originalRows: [[Cell]] = (0..<maxH).map { i in
            let y = s.y + i
            return Array(g.cells[(y * g.cols)..<((y + 1) * g.cols)])
        }

        var indexPermutation: [Int: Int] = [:]
        for (newOffset, oldOffset) in rowOrder.enumerated() {
            let newY = s.y + newOffset
            let oldY = s.y + oldOffset
            for x in 0..<g.cols {
                g.cells[newY * g.cols + x] = originalRows[oldOffset][x]
                if oldY != newY {
                    indexPermutation[oldY * g.cols + x] = newY * g.cols + x
                }
            }
        }

        if !indexPermutation.isEmpty {
            tracker.didPermuteIndices(in: baseGridPath, oldToNew: indexPermutation)
            if filtered != nil {
                var filterTracker = CellPathTracker(trackedSet: filtered)
                filterTracker.didPermuteIndices(in: baseGridPath, oldToNew: indexPermutation)
                filtered = filterTracker.trackedSet
            }
        }
    }

    public static func sortGrid(
        _ g: inout Grid,
        selection s: GridSelection,
        descending: Bool,
        gridPath: CellPath? = nil,
        evaluated: [CellPath: String]? = nil
    ) {
        var noFilter: Set<CellPath>? = nil
        sortGrid(&g, selection: s, descending: descending, gridPath: gridPath, evaluated: evaluated, filtered: &noFilter)
    }

    /// Flattens a nested hierarchy into a 2D table, preserving custom column widths (`R071`),
    /// independent rich-text runs (`R004`), and tracked filter paths (`upstream/src/grid.h:1496-1512`).
    public static func flatten(
        _ owner: inout Cell,
        ownerPath: CellPath,
        tracker: inout CellPathTracker
    ) throws {
        guard let source = owner.grid else {
            throw TreeSheetsError.invalidDimensions("This operation requires a cell that contains a grid.")
        }
        var rows: [[(cell: Cell, oldRelPath: CellPath)]] = []
        var widths: [Int] = []

        func visit(_ c: Cell, relPath: CellPath, path: [(cell: Cell, oldRelPath: CellPath)], width: Int) {
            let colIdx = path.count
            if colIdx >= widths.count {
                widths.append(contentsOf: Array(repeating: 0, count: colIdx - widths.count + 1))
            }
            widths[colIdx] = max(widths[colIdx], width)
            let next = path + [(c, relPath)]
            if let sub = c.grid {
                for (i, child) in sub.cells.enumerated() {
                    visit(child, relPath: relPath + [i], path: next, width: sub.widths[i % sub.cols])
                }
            } else {
                rows.append(next)
            }
        }

        for (i, c) in source.cells.enumerated() {
            visit(c, relPath: [i], path: [], width: source.widths[i % source.cols])
        }

        let maxCols = rows.reduce(1) { max($0, $1.count) }
        var g = try Grid(cols: maxCols, rows: max(1, rows.count), styleCell: owner)
        if widths.count < maxCols {
            widths.append(contentsOf: Array(repeating: 80, count: maxCols - widths.count))
        }
        g.widths = Array(widths.prefix(maxCols)).map { max(5, $0) }

        var oldToNew: [CellPath: [CellPath]] = [:]
        for (y, row) in rows.enumerated() {
            for (x, entry) in row.enumerated() {
                var c = entry.cell
                c.grid = nil
                let linear = y * g.cols + x
                g.cells[linear] = c
                oldToNew[entry.oldRelPath, default: []].append([linear])
            }
        }
        owner.grid = g
        tracker.remapSubtreePaths(in: ownerPath, mapping: oldToNew)
    }

    public static func flatten(_ owner: inout Cell) throws {
        var tracker = CellPathTracker()
        try flatten(&owner, ownerPath: [], tracker: &tracker)
    }

    /// Converts a flat multi-column table into nested 1-column hierarchies (`R090`, `upstream/src/grid.h:1449-1490`)
    /// while remapping tracked filter paths (`filtered` / `filteredRaw`).
    public static func hierarchify(
        _ owner: inout Cell,
        ownerPath: CellPath,
        tracker: inout CellPathTracker
    ) throws {
        guard let g = owner.grid else {
            throw TreeSheetsError.invalidDimensions("This operation requires a cell that contains a grid.")
        }
        if g.cols < 2 {
            throw TreeSheetsError.invalidDimensions("Select a table with at least two columns.")
        }
        if g.cells.contains(where: { $0.grid != nil }) {
            throw TreeSheetsError.invalidDimensions("Selected grid is not a table: cells must not already have sub-grids.")
        }

        struct IndexedRow {
            let origY: Int
            let cells: [Cell]
        }

        let rows: [IndexedRow] = (0..<g.rows).map { y in
            IndexedRow(origY: y, cells: Array(g.cells[(y * g.cols)..<((y + 1) * g.cols)]))
        }
        var oldToNew: [CellPath: [CellPath]] = [:]

        func group(_ subsetRows: [IndexedRow], col x: Int, prefix: CellPath) throws -> Grid {
            var orderedKeys: [String] = []
            var groups: [String: [IndexedRow]] = [:]
            for row in subsetRows {
                let key = row.cells[x].text
                if groups[key] == nil {
                    orderedKeys.append(key)
                    groups[key] = [row]
                } else {
                    groups[key]!.append(row)
                }
            }

            var outCells: [Cell] = []
            outCells.reserveCapacity(orderedKeys.count)
            for (groupIdx, key) in orderedKeys.enumerated() {
                let parts = groups[key]!
                let headPath = prefix + [groupIdx]
                for row in parts {
                    oldToNew[[row.origY * g.cols + x], default: []].append(headPath)
                }
                var c = parts[0].cells[x]
                if x + 1 < g.cols {
                    if x + 2 == g.cols {
                        var leafCells: [Cell] = []
                        leafCells.reserveCapacity(parts.count)
                        for (leafIdx, row) in parts.enumerated() {
                            leafCells.append(row.cells[x + 1])
                            oldToNew[[row.origY * g.cols + (x + 1)], default: []].append(headPath + [leafIdx])
                        }
                        var leafGrid = try Grid(
                            cols: 1,
                            rows: parts.count,
                            border: g.border,
                            spacing: g.spacing,
                            folded: g.folded,
                            cells: leafCells
                        )
                        leafGrid.widths = [g.widths[x + 1]]
                        c.grid = leafGrid
                    } else {
                        c.grid = try group(parts, col: x + 1, prefix: headPath)
                    }
                }
                outCells.append(c)
            }
            var result = try Grid(
                cols: 1,
                rows: outCells.count,
                border: g.border,
                spacing: g.spacing,
                folded: g.folded,
                cells: outCells
            )
            result.widths = [g.widths[x]]
            return result
        }

        owner.grid = try group(rows, col: 0, prefix: [])
        tracker.remapSubtreePaths(in: ownerPath, mapping: oldToNew)
    }

    public static func hierarchify(_ owner: inout Cell) throws {
        var tracker = CellPathTracker()
        try hierarchify(&owner, ownerPath: [], tracker: &tracker)
    }
}
