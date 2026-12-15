import Foundation

public enum TreeSheetsHierarchy {
    private struct PathGrid {
        var cols: Int
        var rows: Int
        var cells: [PathNode]
    }

    private struct PathNode {
        var origins: Set<CellPath>
        var grid: PathGrid?

        static func build(from cell: Cell, relPath: CellPath) -> PathNode {
            let origins: Set<CellPath> = relPath.isEmpty ? [] : [relPath]
            guard let g = cell.grid else {
                return PathNode(origins: origins, grid: nil)
            }
            let children = g.cells.enumerated().map { idx, child in
                build(from: child, relPath: relPath + [idx])
            }
            return PathNode(origins: origins, grid: PathGrid(cols: g.cols, rows: g.rows, cells: children))
        }

        func node(at path: CellPath) -> PathNode {
            var cur = self
            for idx in path {
                guard let g = cur.grid, idx >= 0, idx < g.cells.count else {
                    return PathNode(origins: [], grid: nil)
                }
                cur = g.cells[idx]
            }
            return cur
        }

        mutating func modify(at path: CellPath, _ body: (inout PathNode) -> Void) {
            if path.isEmpty {
                body(&self)
                return
            }
            guard var g = grid, path[0] >= 0, path[0] < g.cells.count else { return }
            g.cells[path[0]].modify(at: Array(path.dropFirst()), body)
            grid = g
        }

        func collectMapping(prefix: CellPath = [], into map: inout [CellPath: [CellPath]]) {
            if !prefix.isEmpty {
                for origin in origins {
                    map[origin, default: []].append(prefix)
                }
            }
            if let g = grid {
                for (idx, child) in g.cells.enumerated() {
                    child.collectMapping(prefix: prefix + [idx], into: &map)
                }
            }
        }
    }

    /// Promotes matching descendant cells (`F8` / `HSWAP`), inverting parent-child hierarchy levels
    /// (`upstream/src/document.h:3931-3950`, `grid.h:1307-1438`) and remapping tracked filter paths.
    @discardableResult
    public static func hierarchySwap(
        in doc: inout Sheet,
        defaultWidth: Int = 80,
        tracker: inout CellPathTracker
    ) throws -> GridSelection {
        guard let sel = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard sel.w == 1 && sel.h == 1 else {
            throw TreeSheetsError.invalidDimensions("Single cell required.")
        }
        guard !sel.grid.isEmpty else {
            throw TreeSheetsError.invalidDimensions("Cannot move this cell up in the hierarchy.")
        }

        let path = try doc.selectedPath()
        guard let selectedCell = doc.cell(at: path) else {
            throw TreeSheetsError.missingSelection
        }
        let tag = selectedCell.text
        guard !tag.isEmpty else {
            throw TreeSheetsError.invalidDimensions("Can only swap a cell that has text.")
        }

        let basePath = Array(sel.grid.dropLast())
        guard var base = doc.cell(at: basePath), let initialBaseGrid = base.grid else {
            throw TreeSheetsError.invalidDimensions("Cannot move this cell up in the hierarchy.")
        }
        guard let parentGrid = doc.cell(at: sel.grid)?.grid else {
            throw TreeSheetsError.invalidDimensions("Cannot move this cell up in the hierarchy.")
        }
        if initialBaseGrid.cols > 1 && initialBaseGrid.rows > 1 {
            throw TreeSheetsError.invalidDimensions("Can only move this cell into a Nx1 or 1xN grid.")
        }
        if parentGrid.cols > 1 && parentGrid.rows > 1 {
            throw TreeSheetsError.invalidDimensions("Can only move this cell from a Nx1 or 1xN grid.")
        }

        let width: Int
        if !basePath.isEmpty,
           let containerGrid = doc.cell(at: Array(basePath.dropLast()))?.grid,
           let lastIdx = basePath.last {
            width = containerGrid.widths[lastIdx % containerGrid.cols]
        } else {
            width = defaultWidth
        }

        let trackPaths = (tracker.trackedSet != nil || tracker.secondaryTrackedSet != nil)
        var pathTree = trackPaths ? PathNode.build(from: base, relPath: []) : PathNode(origins: [], grid: nil)

        var aliases: [String: String] = [:]
        // Tracks whether a grid (keyed by path relative to `base`) had grown horizontally before shrinking to 1x1.
        var horizontal: [CellPath: Bool] = [:]

        func isHorizontal(_ g: Grid, relativePath: CellPath) -> Bool {
            if g.cols == g.rows {
                return horizontal[relativePath] ?? false
            }
            return g.cols > g.rows
        }

        func insertPathSlot(in pg: inout PathGrid, across: Bool, node: PathNode) {
            let newCols = pg.cols + (across ? 1 : 0)
            let newRows = pg.rows + (across ? 0 : 1)
            let oldCols = pg.cols
            let prev = pg.cells
            var nextCells: [PathNode] = []
            nextCells.reserveCapacity(newCols * newRows)
            for y in 0..<newRows {
                for x in 0..<newCols {
                    if (across && x == oldCols) || (!across && y == pg.rows) {
                        nextCells.append(PathNode(origins: [], grid: nil))
                    } else {
                        nextCells.append(prev[y * oldCols + x])
                    }
                }
            }
            let idx = across ? pg.cols : (pg.rows * pg.cols)
            nextCells[idx] = node
            pg.cols = newCols
            pg.rows = newRows
            pg.cells = nextCells
        }

        @discardableResult
        func merge(
            into g: inout Grid,
            pathGrid pg: inout PathGrid?,
            relativePath: CellPath,
            incoming: Cell,
            incomingNode: PathNode,
            colWidth: Int
        ) throws -> Int {
            if let existingIdx = g.cells.firstIndex(where: { $0.text == incoming.text }) {
                var existing = g.cells[existingIdx]
                var existingNode = pg?.cells[existingIdx] ?? PathNode(origins: [], grid: nil)
                existingNode.origins.formUnion(incomingNode.origins)

                if let inId = incoming.nodeId, let exId = existing.nodeId {
                    aliases[inId] = exId
                } else if existing.nodeId == nil {
                    existing.nodeId = incoming.nodeId
                }

                var paragraphs = Set(existing.note.components(separatedBy: "\n\n"))
                for part in incoming.note.components(separatedBy: "\n\n") where !part.isEmpty && !paragraphs.contains(part) {
                    existing.note += (existing.note.isEmpty ? "" : "\n\n") + part
                    paragraphs.insert(part)
                }

                if existing.markdown == nil {
                    existing.markdown = incoming.markdown
                } else if let inMd = incoming.markdown, !inMd.isEmpty, existing.markdown != inMd {
                    existing.markdown! += "\n\n" + inMd
                }

                if let inGrid = incoming.grid {
                    if var exGrid = existing.grid {
                        let subWidth = g.widths[existingIdx % g.cols]
                        var exPathGrid = existingNode.grid
                        for (childIdx, child) in inGrid.cells.enumerated() {
                            let childNode = incomingNode.grid?.cells[childIdx] ?? PathNode(origins: [], grid: nil)
                            _ = try merge(
                                into: &exGrid,
                                pathGrid: &exPathGrid,
                                relativePath: relativePath + [existingIdx],
                                incoming: child,
                                incomingNode: childNode,
                                colWidth: subWidth
                            )
                        }
                        existing.grid = exGrid
                        existingNode.grid = exPathGrid
                    } else {
                        existing.grid = inGrid
                        existingNode.grid = incomingNode.grid
                    }
                }
                g.cells[existingIdx] = existing
                pg?.cells[existingIdx] = existingNode
                return existingIdx
            } else {
                let across = isHorizontal(g, relativePath: relativePath)
                let index = across ? g.cols : (g.rows * g.cols)
                try TreeSheetsGrids.insert(
                    in: &g,
                    axis: across ? .column : .row,
                    index: across ? g.cols : g.rows,
                    count: 1,
                    colWidth: colWidth
                )
                g.cells[index] = incoming
                if var currentPG = pg {
                    insertPathSlot(in: &currentPG, across: across, node: incomingNode)
                    pg = currentPG
                }
                return index
            }
        }

        func findMatch(in rootCell: Cell) -> (cell: Cell, indices: CellPath)? {
            var found: (Cell, CellPath)? = nil
            func walkSearch(_ current: Cell, prefix: CellPath) {
                if found != nil { return }
                if prefix.count >= 2 && current.text == tag {
                    found = (current, prefix)
                    return
                }
                if let g = current.grid {
                    for (idx, child) in g.cells.enumerated() {
                        walkSearch(child, prefix: prefix + [idx])
                        if found != nil { return }
                    }
                }
            }
            walkSearch(rootCell, prefix: [])
            return found
        }

        var promotedIndex: Int? = nil

        while true {
            guard let match = findMatch(in: base) else { break }
            var found = match.cell
            let indices = match.indices
            var foundNode = trackPaths ? pathTree.node(at: indices) : PathNode(origins: [], grid: nil)

            // Snapshot ancestor chain `parents[0] == base`, `parents[1] == base.grid.cells[indices[0]]`, ...
            var parents: [Cell] = [base]
            var parentNodes: [PathNode] = [pathTree]
            for idx in indices.dropLast() {
                parents.append(parents[parents.count - 1].grid!.cells[idx])
                if trackPaths {
                    parentNodes.append(parentNodes[parentNodes.count - 1].grid!.cells[idx])
                }
            }

            var removedDepths = Set<Int>()
            var lastBranch = false

            for depth in stride(from: indices.count - 1, through: 0, by: -1) {
                let relOwnerPath = Array(indices.prefix(depth))
                guard var g = base.cell(at: relOwnerPath)?.grid else { break }
                let index = indices[depth]
                removedDepths.insert(depth + 1)

                if g.cells.count == 1 {
                    if depth == 0 {
                        lastBranch = true
                    } else {
                        base.modifyCell(at: relOwnerPath) { $0.grid = nil }
                        if trackPaths {
                            pathTree.modify(at: relOwnerPath) { $0.grid = nil }
                        }
                    }
                    continue
                }

                horizontal[relOwnerPath] = isHorizontal(g, relativePath: relOwnerPath)
                let x = index % g.cols
                let y = index / g.cols
                g.cells[index] = Cell()

                var removedLinearIndex: Int? = nil
                var removeMode = 0 // 0 = blank, 1 = row, 2 = col
                if g.rows > 1 && (g.cols == 1 || g.cells[(y * g.cols)..<((y + 1) * g.cols)].allSatisfy(\.isVacant)) {
                    g.cells.removeSubrange((y * g.cols)..<((y + 1) * g.cols))
                    g.rows -= 1
                    if g.cols == 1 { removedLinearIndex = y }
                    removeMode = 1
                } else if g.rows == 1 || g.cells.enumerated().allSatisfy({ i, c in (i % g.cols != x) || c.isVacant }) {
                    let oldCols = g.cols
                    g.cells = g.cells.enumerated().compactMap { i, c in (i % oldCols != x) ? c : nil }
                    g.widths.remove(at: x)
                    g.cols -= 1
                    if g.rows == 1 { removedLinearIndex = x }
                    removeMode = 2
                }

                if trackPaths {
                    pathTree.modify(at: relOwnerPath) { ownerNode in
                        guard var pg = ownerNode.grid else { return }
                        pg.cells[index] = PathNode(origins: [], grid: nil)
                        if removeMode == 1 {
                            pg.cells.removeSubrange((y * pg.cols)..<((y + 1) * pg.cols))
                            pg.rows -= 1
                        } else if removeMode == 2 {
                            let oldCols = pg.cols
                            pg.cells = pg.cells.enumerated().compactMap { i, n in (i % oldCols != x) ? n : nil }
                            pg.cols -= 1
                        }
                        ownerNode.grid = pg
                    }
                }

                if let removedIdx = removedLinearIndex {
                    var shiftedHorizontal: [CellPath: Bool] = [:]
                    for (hPath, flag) in horizontal {
                        if hPath.count > relOwnerPath.count && Array(hPath.prefix(relOwnerPath.count)) == relOwnerPath {
                            let childIdx = hPath[relOwnerPath.count]
                            if childIdx == removedIdx {
                                continue
                            } else if childIdx > removedIdx {
                                var updated = hPath
                                updated[relOwnerPath.count] = childIdx - 1
                                shiftedHorizontal[updated] = flag
                                continue
                            }
                        }
                        shiftedHorizontal[hPath] = flag
                    }
                    horizontal = shiftedHorizontal
                }

                base.modifyCell(at: relOwnerPath) { $0.grid = g }
                break
            }

            // Re-read post-prune ancestors for depths that were completely pruned, or clone unpruned ones with fresh UUIDs.
            for d in stride(from: parents.count - 1, through: 1, by: -1) {
                let ancestor = parents[d]
                let wasRemoved = removedDepths.contains(d)
                var wrapper = ancestor
                if !wasRemoved, let oldId = ancestor.nodeId {
                    let newId = UUID().uuidString.lowercased()
                    wrapper.nodeId = newId
                    if let md = wrapper.markdown {
                        wrapper.markdown = TreeSheetsNodeContent.remapReferences(md) { id, _ in
                            id == oldId ? newId : nil
                        }
                    }
                }
                wrapper.type = 0
                wrapper.grid = found.grid
                var oneByOne = try Grid(cols: 1, rows: 1, defaultWidth: defaultWidth)
                oneByOne.cells[0] = wrapper
                found.grid = oneByOne

                if trackPaths {
                    let wrapperNode = PathNode(origins: parentNodes[d].origins, grid: foundNode.grid)
                    foundNode.grid = PathGrid(cols: 1, rows: 1, cells: [wrapperNode])
                }
            }

            if lastBranch {
                base.grid!.cells[0] = found
                if trackPaths {
                    pathTree.grid?.cells[0] = foundNode
                }
                promotedIndex = 0
            } else {
                var bg = base.grid!
                var basePG = trackPaths ? pathTree.grid : nil
                promotedIndex = try merge(
                    into: &bg,
                    pathGrid: &basePG,
                    relativePath: [],
                    incoming: found,
                    incomingNode: foundNode,
                    colWidth: width
                )
                base.grid = bg
                if trackPaths {
                    pathTree.grid = basePG
                }
            }

            if parents.dropFirst().contains(where: { $0.text == tag }) {
                break
            }
        }

        guard let finalPromotedIndex = promotedIndex else {
            throw TreeSheetsError.invalidDimensions("No matching cell found!")
        }

        doc.root.modifyCell(at: basePath) { $0 = base }
        if !aliases.isEmpty {
            TreeSheetsGrids.remapMarkdownReferences(in: &doc.root, aliases: aliases)
        }
        if trackPaths {
            var oldToNew: [CellPath: [CellPath]] = [:]
            pathTree.collectMapping(into: &oldToNew)
            tracker.remapSubtreePaths(in: basePath, mapping: oldToNew)
        }

        return doc.selectionFor(path: basePath + [finalPromotedIndex])
    }

    @discardableResult
    public static func hierarchySwap(in doc: inout Sheet, defaultWidth: Int = 80) throws -> GridSelection {
        var tracker = CellPathTracker()
        return try hierarchySwap(in: &doc, defaultWidth: defaultWidth, tracker: &tracker)
    }

    @discardableResult
    public static func swapHierarchy(in doc: inout Sheet, defaultWidth: Int = 80) throws -> GridSelection {
        try hierarchySwap(in: &doc, defaultWidth: defaultWidth)
    }
}
