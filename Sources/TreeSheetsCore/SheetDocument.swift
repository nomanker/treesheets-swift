import Foundation

public enum ResizeKind: String, Hashable, Codable, Sendable {
    case width
    case text
}

public enum BeginEditMode: Hashable, Sendable {
    case all
    case end
    case start
    case offset(Int)
}

public enum FormattingState: Hashable, Sendable {
    case off
    case on
    case mixed
}

public enum ColorTarget: String, Hashable, Codable, Sendable {
    case cell = "Cell"
    case text = "Text"
    case border = "Border"
}

public enum CopyMode: String, Hashable, Codable, Sendable {
    case normal = "COPY"
    case withImages = "COPYWI"
    case continuousText = "COPYCT"
}

public struct StructuredClipboard: Hashable, Sendable {
    public var sheet: Sheet
    public var text: String
    public var htmlFragment: String

    public init(sheet: Sheet, text: String, htmlFragment: String = "") {
        self.sheet = sheet
        self.text = text
        self.htmlFragment = htmlFragment
    }
}

public enum ReplaceMode: String, Hashable, Codable, Sendable {
    case once = "REPLACEONCE"
    case onceAndNext = "REPLACEONCEJ"
    case all = "REPLACEALL"
}

public struct FilterOptions: Hashable, Codable, Sendable {
    public var union: Bool
    public var showSubgrids: Bool
    public var showRows: Bool

    public init(union: Bool = false, showSubgrids: Bool = false, showRows: Bool = false) {
        self.union = union
        self.showSubgrids = showSubgrids
        self.showRows = showRows
    }
}

public struct HyperlinkDraft: Hashable, Sendable {
    public var from: Int
    public var to: Int
    public var target: String
    public var internalLink: Bool
    public var existingLink: TextLink?

    public init(
        from: Int,
        to: Int,
        target: String,
        internalLink: Bool,
        existingLink: TextLink? = nil
    ) {
        self.from = from
        self.to = to
        self.target = target
        self.internalLink = internalLink
        self.existingLink = existingLink
    }
}

public enum FilterKind: Hashable, Sendable {
    case off
    case nextMatch
    case byCellBackground
    case byCellText
    case byCellStyle
    case hasNote
    case search(term: String, caseSensitive: Bool)
    case tag(String)
    case tags(Set<String>)
    case dateRange(from: String, to: String, timeZone: TimeZone = .current)
    case recentPercent(Int)
    case moreRecent
    case lessRecent
}

public final class SheetDocument {
    private struct Snapshot {
        var filter: Set<CellPath>?
        var filterRaw: Set<CellPath>?
        var doc: Sheet
        var revision: Int
        var caret: (caret: Caret, changed: Bool)?
        var textEdit: Bool
    }

    private struct LastResizeState {
        var revision: Int
        var target: GridSelection
        var width: Bool
        var pending: Bool
        var bias: Int32
        var view: CellPath
    }

    private struct FormulaCacheEntry {
        var generation: UInt64
        var editingPath: CellPath?
        var variables: [String: Cell]
        var results: [CellPath: String]
    }

    public let id: String
    public var doc: Sheet {
        didSet {
            docGeneration &+= 1
        }
    }
    public var name: String
    public var fileURL: URL?
    public var diskDigest: String?
    public var printing: PrintSettings

    public private(set) var revision: Int = 0
    /// Monotonic counter incremented whenever `syncDocumentState(from:)` updates shared sheet content
    /// so linked Metal canvas caches always invalidate even if `revision` numerically matches (e.g., external disk reload).
    public private(set) var syncGeneration: UInt64 = 0
    public var saved: String? = "0/0" {
        didSet {
            if dirty {
                if recovery != saveVersion {
                    hasPendingChangesSinceAutoSave = true
                }
            } else {
                hasPendingChangesSinceAutoSave = false
            }
        }
    }
    private var recovery: String? = nil
    /// Tracks whether the document has changes not yet written by either autosave or manual save
    /// (`upstream/src/document.h:155, 269, 356, 461, 2276, 4406` `lastmodsinceautosave != 0`).
    public private(set) var hasPendingChangesSinceAutoSave: Bool = false
    /// Convenience alias for `hasPendingChangesSinceAutoSave`.
    public var modifiedSinceAutoSave: Bool {
        hasPendingChangesSinceAutoSave
    }
    private var changedAtMs: Int64
    private var writtenAtMs: Int64
    private var settingsRevision: Int = 0
    private var serial: Int = 0
    private var past: [Snapshot] = []
    private var future: [Snapshot] = []
    private var lastResize: LastResizeState? = nil

    public var editing: (caret: Caret, changed: Bool)? = nil {
        didSet {
            if (oldValue == nil) != (editing == nil) {
                docGeneration &+= 1
            }
        }
    }
    public var protection: CTSProtection? = nil
    public var filtered: Set<CellPath>? = nil
    /// Raw predicate-matched cell paths before `filterShowRows` / `filterShowSubgrids` display expansion
    /// (`upstream/src/document.h:4879-4915` `filteredraw` vs `filtered`).
    public private(set) var filteredRaw: Set<CellPath>? = nil
    /// Persisted tag selection for `A_FILTERBYTAGS` (`upstream/src/document.h:220, 2940-2957` `filtertags`).
    public var filterTags: Set<String> = []
    public var anchor: GridSelection? = nil
    public var selectionDirection: (Int, Int) = (0, 0)
    public var extraSelections: [GridSelection] = []

    private var docGeneration: UInt64 = 0
    private var formulaCache: FormulaCacheEntry? = nil
    public private(set) var formulaEvaluationCount: Int = 0
    private var filterPercent: Int = 5
    private var activeChangeFilterRemapped: Bool = false
    public private(set) var lastInsertedPicture: Picture? = nil

    /// Bounded per-document hierarchy view navigation history (`VIEWBACK` / `VIEWFORWARD`).
    public static let maxViewHistoryCount: Int = 64
    public private(set) var viewHistoryBack: [CellPath] = []
    public private(set) var viewHistoryForward: [CellPath] = []

    public init(
        doc: Sheet = Sheet.makeEmpty(),
        name: String = "",
        fileURL: URL? = nil,
        printing: PrintSettings = PrintSettings()
    ) {
        self.id = UUID().uuidString.lowercased()
        self.doc = doc
        self.name = name
        self.fileURL = fileURL
        self.printing = printing
        let now = Self.nowMillis()
        self.changedAtMs = now
        self.writtenAtMs = now
    }

    private static func nowMillis(_ date: Date = Date()) -> Int64 {
        Int64(date.timeIntervalSince1970 * 1000)
    }

    /// Computes automatic formula/data cell type after text editing (`R023`).
    public static func editedType(for cell: Cell) -> UInt8 {
        if cell.type == 0 || cell.type == 6 {
            return (cell.text.hasPrefix("=") && cell.text.utf16.count > 1) ? 6 : 0
        }
        return cell.type
    }

    // MARK: - Dirty, Save & Autosave State

    public var saveVersion: String {
        "\(revision)/\(settingsRevision)"
    }

    public var dirty: Bool {
        saveVersion != saved
    }

    /// Upstream dirty-vs-autosaved indicator (`upstream/src/document.h:269`):
    /// `""` when clean, `"*"` when dirty with pending changes since last autosave, `"+"` when dirty but autosaved.
    public var modificationIndicator: String {
        guard dirty else { return "" }
        return (hasPendingChangesSinceAutoSave || recovery != saveVersion) ? "*" : "+"
    }

    public var modifiedMark: String {
        modificationIndicator
    }

    public func recoveryDue(inactive: Bool, now: Date = Date()) -> Bool {
        let nowMs = Self.nowMillis(now)
        return dirty
            && (hasPendingChangesSinceAutoSave || recovery != saveVersion)
            && (inactive || (nowMs - changedAtMs > 60_000) || (nowMs - writtenAtMs > 300_000))
    }

    public func markWritten(_ version: String, recovery isRecovery: Bool = false, now: Date = Date()) {
        writtenAtMs = Self.nowMillis(now)
        recovery = isRecovery ? version : nil
        if !isRecovery {
            saved = version
            lastResize = nil
        }
        if version == saveVersion {
            hasPendingChangesSinceAutoSave = false
        }
    }

    /// Marks the document dirty with pending changes since autosave (e.g. when syncing linked split-pane views).
    public func markDirtyPendingAutoSave(now: Date = Date()) {
        recovery = nil
        saved = nil
        changedAtMs = Self.nowMillis(now)
        hasPendingChangesSinceAutoSave = true
    }

    private func markChanged() {
        changedAtMs = Self.nowMillis()
        recovery = nil
        serial += 1
        revision = serial
        hasPendingChangesSinceAutoSave = true
    }

    public func sheetForSave(copy: Bool = true) -> Sheet {
        if editing?.changed == true,
           let cell = one,
           let path = onePath,
           Self.editedType(for: cell) != cell.type {
            var copyDoc = doc
            let nextType = Self.editedType(for: cell)
            copyDoc.root.modifyCell(at: path) { $0.type = nextType }
            return copyDoc
        }
        return doc
    }

    /// Marks the document as modified due to a non-undoable document-level setting mutation
    /// (e.g. password protection or auto-export flags), matching `Document::ModifiedWithoutUndo()`
    /// (`upstream/src/document.h:2273-2279`).
    /// Invalidates `saved` and advances `settingsRevision` so undoing prior cell edits can never
    /// accidentally flip `dirty` back to `false` and recovery autosave schedules a fresh write.
    public func markModifiedWithoutUndo(now: Date = Date()) {
        recovery = nil
        saved = nil
        changedAtMs = Self.nowMillis(now)
        settingsRevision += 1
        hasPendingChangesSinceAutoSave = true
    }

    public func setAutoExport(_ flags: UInt8) {
        let htmlBits = flags & 3
        let normalized = (htmlBits <= 2 ? htmlBits : 0) | (flags & 4)
        guard doc.autoExport != normalized else { return }
        finish()
        doc.autoExport = normalized
        markModifiedWithoutUndo()
    }

    /// Compacts unreferenced images out of the live `doc.images` table without altering `revision`, `dirty`,
    /// `lastInsertedPicture`, or any in-memory `past`/`future` undo/redo snapshots (each snapshot holds its own
    /// value-typed `Sheet.images` + `root` indices, matching `upstream/src/document.h:307-318` & `system.h:925-938`).
    @discardableResult
    public func compactUnusedImages() -> Int {
        var compacted = doc
        let removed = TreeSheetsPictures.compactUnusedImages(in: &compacted)
        if removed > 0 || compacted.images.count != doc.images.count {
            doc = compacted
        }
        return removed
    }

    public func setProtection(_ value: CTSProtection?) {
        // `upstream/src/document.h:2253-2255`: clearing encryption on an already-unencrypted doc is a clean no-op.
        if value == nil && protection == nil { return }
        finish()
        protection = value
        markModifiedWithoutUndo()
    }

    // MARK: - Selection Accessors

    public var canUndo: Bool { !past.isEmpty }
    public var canRedo: Bool { !future.isEmpty }

    /// Clears undo (`past`) and redo (`future`) history cleanly (e.g., when reloading a document from disk).
    public func clearUndoRedoHistory() {
        past = []
        future = []
        lastResize = nil
    }

    /// Synchronizes shared sheet contents, undo/redo stacks, filter state, revision, and dirty/autosave state
    /// from a linked sibling view while preserving this pane's independent `doc.view` zoom depth and safely
    /// validating/clamping `doc.selection` against the updated sheet tree.
    public func syncDocumentState(from source: SheetDocument) {
        guard self !== source else { return }

        let previousRoot = doc.root
        let previousImages = doc.images
        let preservedView = doc.view
        let preservedSelection = doc.selection

        var updatedSheet = source.doc
        updatedSheet.view = preservedView
        updatedSheet.selection = preservedSelection
        doc = updatedSheet

        // If the sibling deleted or undid the subgrid this pane was zoomed into, zoom out to the nearest valid ancestor.
        maintainView()

        // Validate and clamp preserved selection against the updated tree and current `doc.view`.
        doc.selection = validatedSelection(preservedSelection)

        // Synchronize shared undo/redo stacks and filter state so cross-pane UNDO/REDO works seamlessly.
        past = source.past
        future = source.future
        filtered = source.filtered
        filteredRaw = source.filteredRaw

        // Keep revision, saveVersion, dirty, and modificationIndicator 100% consistent with `source`.
        revision = source.revision
        serial = max(serial, source.serial)
        settingsRevision = source.settingsRevision
        recovery = source.recovery
        saved = source.saved
        hasPendingChangesSinceAutoSave = source.hasPendingChangesSinceAutoSave
        changedAtMs = source.changedAtMs
        writtenAtMs = source.writtenAtMs

        if doc.root != previousRoot || doc.images != previousImages {
            syncGeneration &+= 1
        }

        // Clear stale per-pane editing/interaction state that may reference modified or removed cells.
        editing = nil
        anchor = nil
        selectionDirection = (0, 0)
        extraSelections = []
        lastResize = nil
    }

    private func validatedSelection(_ candidate: GridSelection?) -> GridSelection? {
        guard let s = candidate else { return nil }
        if doc.within(s.grid, ancestor: doc.view),
           let g = doc.cell(at: s.grid)?.grid,
           g.cols > 0,
           g.rows > 0 {
            if s.w == 0 && s.h > 0 {
                let cx = max(0, min(g.cols, s.x))
                let cy = max(0, min(g.rows - 1, s.y))
                let ch = max(1, min(g.rows - cy, s.h))
                return GridSelection(grid: s.grid, x: cx, y: cy, w: 0, h: ch)
            } else if s.h == 0 && s.w > 0 {
                let cx = max(0, min(g.cols - 1, s.x))
                let cy = max(0, min(g.rows, s.y))
                let cw = max(1, min(g.cols - cx, s.w))
                return GridSelection(grid: s.grid, x: cx, y: cy, w: cw, h: 0)
            } else {
                let cx = max(0, min(g.cols - 1, s.x))
                let cy = max(0, min(g.rows - 1, s.y))
                let cw = max(1, min(g.cols - cx, s.w))
                let ch = max(1, min(g.rows - cy, s.h))
                return GridSelection(grid: s.grid, x: cx, y: cy, w: cw, h: ch)
            }
        }
        if let viewGrid = doc.cell(at: doc.view)?.grid, viewGrid.cols > 0, viewGrid.rows > 0 {
            return GridSelection(grid: doc.view, x: 0, y: 0, w: 1, h: 1)
        }
        if let rootGrid = doc.root.grid, rootGrid.cols > 0, rootGrid.rows > 0 {
            return GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        }
        return nil
    }

    public func requireSelection() throws -> GridSelection {
        guard let s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        return s
    }

    public var sel: GridSelection? {
        doc.selection
    }

    public var owner: Cell? {
        guard let s = doc.selection else { return nil }
        return doc.cell(at: s.grid)
    }

    public var grid: Grid? {
        owner?.grid
    }

    public var onePath: CellPath? {
        guard let s = doc.selection, s.w == 1, s.h == 1, let g = grid,
              s.x >= 0, s.x < g.cols, s.y >= 0, s.y < g.rows else {
            return nil
        }
        return s.grid + [s.y * g.cols + s.x]
    }

    public var one: Cell? {
        guard let path = onePath else { return nil }
        return doc.cell(at: path)
    }

    public func modifyOne(_ body: (inout Cell) throws -> Void) rethrows {
        guard let path = onePath else { return }
        try doc.root.modifyCell(at: path, body)
    }

    // MARK: - Single-Pass Formula Evaluation Cache (R095)

    public func evaluatedFormulas(variables: [String: Cell] = [:]) -> [CellPath: String] {
        let activeEditPath: CellPath? = (editing != nil) ? onePath : nil
        if let cached = formulaCache,
           cached.generation == docGeneration,
           cached.editingPath == activeEditPath,
           cached.variables == variables {
            return cached.results
        }
        formulaEvaluationCount += 1
        let computed = TreeSheetsFormulas.evaluateAll(
            in: doc,
            variables: variables,
            editingPath: activeEditPath
        )
        formulaCache = FormulaCacheEntry(
            generation: docGeneration,
            editingPath: activeEditPath,
            variables: variables,
            results: computed
        )
        return computed
    }

    public func cellDisplayText(at path: CellPath, variables: [String: Cell] = [:]) -> String {
        guard let c = doc.cell(at: path) else { return "" }
        if c.type == 6 {
            let results = evaluatedFormulas(variables: variables)
            return results[path] ?? c.text
        }
        return c.text
    }

    public func gridNumbers(at path: CellPath = [], variables: [String: Cell] = [:]) -> [Double] {
        guard let g = doc.cell(at: path)?.grid else { return [] }
        let results = evaluatedFormulas(variables: variables)
        return g.cells.enumerated().compactMap { idx, cell in
            let text = (cell.type == 6) ? (results[path + [idx]] ?? cell.text) : cell.text
            return TreeSheetsFormulas.numberIn(text)
        }
    }

    // MARK: - Undo / Redo & Atomic Transactions (R002, R064)

    public func makeFilterPathTracker() -> CellPathTracker {
        CellPathTracker(trackedSet: filtered, secondaryTrackedSet: filteredRaw)
    }

    public func applyFilterPathTracker(_ tracker: CellPathTracker) {
        if filtered != nil || filteredRaw != nil {
            updateFilteredWithinChange(tracker.trackedSet, raw: tracker.secondaryTrackedSet)
        }
    }

    internal func updateFilteredWithinChange(_ updated: Set<CellPath>?, raw updatedRaw: Set<CellPath>? = nil) {
        filtered = updated
        if let updatedRaw {
            filteredRaw = updatedRaw
        } else if updated == nil {
            filteredRaw = nil
        }
        activeChangeFilterRemapped = true
    }

    private func makeSnapshot(caret: (caret: Caret, changed: Bool)? = nil, textEdit: Bool = false) -> Snapshot {
        Snapshot(
            filter: filtered,
            filterRaw: filteredRaw,
            doc: doc,
            revision: revision,
            caret: caret,
            textEdit: textEdit
        )
    }

    private func restore(_ s: Snapshot, keepView: Bool = false) {
        var restoredDoc = s.doc
        restoredDoc.autoExport = doc.autoExport
        if keepView {
            restoredDoc.view = doc.view
        }
        doc = restoredDoc
        editing = nil
        revision = s.revision
        changedAtMs = Self.nowMillis()
        anchor = nil
        selectionDirection = (0, 0)
        lastResize = nil
        extraSelections = []
        filtered = s.filter
        filteredRaw = s.filterRaw
        if keepView {
            maintainView()
            showSelection()
        }
        if let savedCaret = s.caret, one != nil {
            editing = savedCaret
        }
    }

    private func record(_ s: Snapshot) {
        past.append(s)
        if past.count > 100 {
            past.removeFirst()
        }
        future = []
        markChanged()
    }

    /// Executes `fn` as an atomic undoable transaction (`R002`).
    /// If `fn` throws, all partial changes to `doc`, `filtered`, `editing`, and `revision` are rolled back
    /// while preserving prior undo/redo history.
    /// Pass `finishEditing: false` for operations like `ToggleCheck` (`upstream/src/document.h:4819-4851`)
    /// that mutate the cell in place while keeping inline text editing active.
    public func change(_ fn: () throws -> Void, extendUndo: Bool = false, finishEditing: Bool = true) rethrows {
        let savedCaret = editing
        if finishEditing {
            finish()
        }
        let before = makeSnapshot(caret: savedCaret)
        let beforeRecovery = recovery
        let beforePendingAutoSave = hasPendingChangesSinceAutoSave
        let beforeFilter = filtered
        let beforeFilterRaw = filteredRaw
        let visibleCellsSnapshot: [(path: CellPath, cell: Cell)]? = beforeFilter.map { set in
            set.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { p in
                doc.cell(at: p).map { (p, $0) }
            }
        }
        let rawCellsSnapshot: [(path: CellPath, cell: Cell)]? = beforeFilterRaw.map { set in
            set.sorted { $0.lexicographicallyPrecedes($1) }.compactMap { p in
                doc.cell(at: p).map { (p, $0) }
            }
        }
        let previousFlag = activeChangeFilterRemapped
        activeChangeFilterRemapped = false
        defer { activeChangeFilterRemapped = previousFlag }

        do {
            try fn()
            if !activeChangeFilterRemapped,
               let bf = beforeFilter,
               let snapshotEntries = visibleCellsSnapshot,
               filtered == bf {
                // Fallback value-based filter tracking when a closure mutates `doc.root` directly without `CellPathTracker`
                let unchangedInPlace = snapshotEntries.allSatisfy { doc.cell(at: $0.path) == $0.cell }
                if !unchangedInPlace {
                    var remaining = snapshotEntries.map(\.cell)
                    var remapped = Set<CellPath>()
                    doc.root.walk { c, path in
                        if let matchIdx = remaining.firstIndex(of: c) {
                            remapped.insert(path)
                            remaining.remove(at: matchIdx)
                        }
                    }
                    filtered = remapped
                }
                if let bfr = beforeFilterRaw,
                   let rawEntries = rawCellsSnapshot,
                   filteredRaw == bfr {
                    let rawUnchanged = rawEntries.allSatisfy { doc.cell(at: $0.path) == $0.cell }
                    if !rawUnchanged {
                        var remainingRaw = rawEntries.map(\.cell)
                        var remappedRaw = Set<CellPath>()
                        doc.root.walk { c, path in
                            if let matchIdx = remainingRaw.firstIndex(of: c) {
                                remappedRaw.insert(path)
                                remainingRaw.remove(at: matchIdx)
                            }
                        }
                        filteredRaw = remappedRaw
                    }
                }
            }
            zoomOutIfNoGrid()
            if extendUndo && canUndo {
                future = []
                markChanged()
            } else {
                record(before)
            }
        } catch {
            restore(before)
            recovery = beforeRecovery
            hasPendingChangesSinceAutoSave = beforePendingAutoSave
            throw error
        }
    }

    @discardableResult
    public func endResize() -> Bool {
        guard lastResize?.pending == true else { return false }
        lastResize?.pending = false
        return true
    }

    /// Resizes column width (`steps * 5` px, grouped per-column `R036`) or relative text size (`R048`).
    public func resize(_ kind: ResizeKind, steps: Int, recursive: Bool, wheel: Bool = false) {
        guard let s = doc.selection, let g = grid else { return }
        let isWidth = (kind == .width)
        if s.w == 0 || (!isWidth && s.h == 0) || steps == 0 {
            return
        }
        finish()
        let currentView = doc.view
        let continuing: Bool
        if let last = lastResize {
            continuing = last.revision == revision
                && dirty
                && last.target == s
                && last.width == isWidth
        } else {
            continuing = false
        }
        let merge = continuing && ((isWidth && lastResize?.width == true) || (wheel && lastResize?.pending == true))
        let bias: Int32
        if isWidth {
            bias = 0
        } else if continuing, let last = lastResize, last.pending, !last.width, last.view == currentView {
            bias = last.bias
        } else {
            bias = doc.viewSizeBias()
        }

        change({
            if isWidth {
                func adjustColumns(in gridVal: inout Grid, startX: Int, count: Int) {
                    let endX = min(gridVal.cols, startX + count)
                    guard startX < endX else { return }
                    for col in max(0, startX)..<endX {
                        let (delta, mulOv) = steps.multipliedReportingOverflow(by: 5)
                        let (nextW, addOv) = gridVal.widths[col].addingReportingOverflow(mulOv ? 0 : delta)
                        gridVal.widths[col] = max(5, min(100_000, addOv ? (steps > 0 ? 100_000 : 5) : nextW))
                        if recursive {
                            for row in 0..<gridVal.rows {
                                let idx = row * gridVal.cols + col
                                if gridVal.cells[idx].grid != nil {
                                    let subCols = gridVal.cells[idx].grid!.cols
                                    adjustColumns(in: &gridVal.cells[idx].grid!, startX: 0, count: subCols)
                                }
                            }
                        }
                    }
                }
                var updatedGrid = g
                adjustColumns(in: &updatedGrid, startX: s.x, count: s.w)
                doc.root.modifyCell(at: s.grid) { $0.grid = updatedGrid }
            } else {
                func adjustTextSize(in cell: inout Cell) {
                    let minAllowed = -32 - Int(bias)
                    let maxAllowed = 8 + Int(bias)
                    let (candidate, subOv) = Int(cell.size).subtractingReportingOverflow(steps)
                    let clamped = max(minAllowed, min(maxAllowed, subOv ? (steps > 0 ? minAllowed : maxAllowed) : candidate))
                    cell.size = Int32(clamping: clamped)
                    if recursive, cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            adjustTextSize(in: &cell.grid!.cells[idx])
                        }
                    }
                }
                doc.root.modifyCell(at: s.grid) { owner in
                    guard owner.grid != nil else { return }
                    let cols = owner.grid!.cols
                    let maxY = min(owner.grid!.rows, s.y + s.h)
                    let maxX = min(cols, s.x + s.w)
                    for y in max(0, s.y)..<maxY {
                        for x in max(0, s.x)..<maxX {
                            adjustTextSize(in: &owner.grid!.cells[y * cols + x])
                        }
                    }
                }
            }
        }, extendUndo: merge)

        lastResize = LastResizeState(
            revision: revision,
            target: s,
            width: isWidth,
            pending: wheel,
            bias: bias,
            view: currentView
        )
    }

    @discardableResult
    public func undo() -> Bool {
        let savedCaret = editing
        finish()
        guard let previous = past.popLast() else { return false }
        var futureSnap = makeSnapshot(caret: savedCaret)
        futureSnap.textEdit = previous.textEdit
        future.append(futureSnap)
        restore(previous, keepView: true)
        recovery = nil
        hasPendingChangesSinceAutoSave = dirty
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        let savedCaret = editing
        finish()
        guard let next = future.popLast() else { return false }
        var pastSnap = makeSnapshot(caret: savedCaret)
        pastSnap.textEdit = next.textEdit
        past.append(pastSnap)
        restore(next, keepView: true)
        recovery = nil
        hasPendingChangesSinceAutoSave = dirty
        return true
    }

    // MARK: - Inline Cell Editing (R001, R003, R031, R048)

    public func begin(
        _ mode: BeginEditMode = .all,
        insert: String? = nil,
        first: Bool = false,
        defaultWidth: Int = 80
    ) {
        extraSelections = []
        guard let initialSel = doc.selection, editing == nil else { return }
        if initialSel.w == 0 || initialSel.h == 0 {
            change {
                var tracker = makeFilterPathTracker()
                _ = try? TreeSheetsGrids.expand(in: &doc, first: first, defaultWidth: defaultWidth, tracker: &tracker)
                applyFilterPathTracker(tracker)
            }
        }
        if one == nil {
            guard insert != nil else { return }
            change {
                var tracker = makeFilterPathTracker()
                try? TreeSheetsGrids.wrap(in: &doc, tracker: &tracker)
                applyFilterPathTracker(tracker)
            }
        }
        guard let currentOne = one else { return }
        let end = currentOne.text.utf16.count
        let startPos: Int
        let endPos: Int
        switch mode {
        case .all:
            startPos = 0
            endPos = end
        case .end:
            startPos = end
            endPos = end
        case .start:
            startPos = 0
            endPos = 0
        case .offset(let pos):
            let clamped = max(0, min(end, pos))
            startPos = clamped
            endPos = clamped
        }
        editing = (caret: Caret(start: startPos, end: endPos, backward: false), changed: false)
        if let insert {
            edit(insert, fromGrid: true)
            let insUTF16 = cleanTreeSheetsText(insert).utf16.count
            editing?.caret = Caret(start: insUTF16, end: insUTF16, backward: false)
        }
    }

    private func canMergeLastTextEdit() -> Bool {
        guard let last = past.last,
              last.textEdit,
              let c = one,
              let editState = editing,
              editState.changed,
              dirty,
              last.doc.selection == doc.selection else {
            return false
        }
        let atTrailingSpace = c.text.hasSuffix(" ") && editState.caret.start == c.text.utf16.count
        return !atTrailingSpace
    }

    private func recordText(fromGrid: Bool = false) {
        if canMergeLastTextEdit() {
            future = []
            markChanged()
        } else {
            var before = makeSnapshot(caret: fromGrid ? nil : editing, textEdit: true)
            if fromGrid {
                before.caret = nil
            }
            record(before)
        }
        editing?.changed = true
    }

    public func edit(_ text: String, fromGrid: Bool = false) {
        guard let editState = editing,
              let path = onePath,
              let s = doc.selection,
              let g = grid,
              var cell = doc.cell(at: path) else {
            return
        }
        if cell.text == text && !fromGrid {
            return
        }
        recordText(fromGrid: fromGrid)
        if fromGrid {
            cell.runs = []
            cell.links = []
            if cell.type == 6 {
                cell.type = 0
            }
        }
        // Inherit neighbor relative text size only when cell had no deliberately assigned size (`R048`).
        if cell.text.isEmpty && !text.isEmpty && cell.size == 0 {
            for (dx, dy) in [(0, 1), (1, 0), (0, -1), (-1, 0)] {
                let nx = max(0, min(g.cols - 1, s.x + dx))
                let ny = max(0, min(g.rows - 1, s.y + dy))
                let neighbor = g.cells[ny * g.cols + nx]
                if !neighbor.text.isEmpty {
                    cell.size = neighbor.size
                    break
                }
            }
        }
        TreeSheetsRichText.updateText(&cell, next: text, caret: editState.caret)
        doc.root.modifyCell(at: path) { $0 = cell }
    }

    public func typeText(_ inserted: String) {
        if let editState = editing, let currentOne = one {
            let utf16 = Array(currentOne.text.utf16)
            let cStart = max(0, min(utf16.count, editState.caret.start))
            let cEnd = max(cStart, min(utf16.count, editState.caret.end))
            let prefix = String(utf16CodeUnits: Array(utf16[0..<cStart]), count: cStart)
            let suffix = String(utf16CodeUnits: Array(utf16[cEnd..<utf16.count]), count: utf16.count - cEnd)
            let cleanInserted = cleanTreeSheetsText(inserted)
            edit(prefix + cleanInserted + suffix)
            let nextOffset = cStart + cleanInserted.utf16.count
            editing?.caret = Caret(start: nextOffset, end: nextOffset, backward: false)
        } else {
            begin(.all, insert: inserted)
        }
    }

    public func eraseText(before: Bool, word: Bool) {
        guard let editState = editing,
              let path = onePath,
              var cell = doc.cell(at: path) else {
            return
        }
        // `upstream/src/document.h:3082, 3096, 4034`: collapsed boundary caret produces zero undo & zero dirty bit.
        let utf16Len = cell.text.utf16.count
        let cStart = min(editState.caret.start, editState.caret.end)
        let cEnd = max(editState.caret.start, editState.caret.end)
        if before ? (cStart == 0 && cEnd == 0) : (cStart >= utf16Len && cEnd >= utf16Len) {
            return
        }
        guard let range = TreeSheetsTextNavigation.deletionScalarRange(
            in: cell.text,
            caret: editState.caret,
            before: before,
            word: word
        ) else {
            return
        }
        recordText()
        let charsBefore = Array(cell.text.unicodeScalars)
        TreeSheetsRichText.replaceText(&cell, start: range.start, length: range.length, inserted: "")
        doc.root.modifyCell(at: path) { $0 = cell }
        let nextUTF16 = TreeSheetsTextNavigation.utf16Offset(in: charsBefore, fromScalar: range.start)
        editing?.caret = Caret(start: nextUTF16, end: nextUTF16, backward: false)
        zoomOutIfNoGrid()
    }

    /// Commits or cancels inline cell editing (`R001`: Escape without changes preserves previous accepted text).
    public func finish(cancel: Bool = false) {
        guard let currentEdit = editing else { return }
        let last = past.last
        if cancel
            && currentEdit.changed
            && dirty
            && (last?.textEdit == true)
            && (last?.doc.selection == doc.selection) {
            undo()
        } else if currentEdit.changed, let path = onePath, let cell = doc.cell(at: path) {
            let nextType = Self.editedType(for: cell)
            if cell.type != nextType {
                doc.root.modifyCell(at: path) { $0.type = nextType }
            }
        }
        editing = nil
    }

    // MARK: - Multi-Selection & Navigation (R096)

    public func choose(_ s: GridSelection?) {
        finish()
        doc.selection = s
        anchor = nil
        selectionDirection = (0, 0)
        extraSelections = []
    }

    /// `⌘`-click multi-selection toggle matching `toggleSelection` in `document.ts`.
    public func toggleSelection(_ clicked: GridSelection, previous explicitPrevious: [GridSelection]? = nil) {
        let previous = explicitPrevious ?? (doc.selection.map { extraSelections + [$0] } ?? [])
        let primary = previous.last
        var extra = previous.isEmpty ? [] : Array(previous.dropLast())
        choose(clicked)
        guard clicked.w == 1, clicked.h == 1, let primary, primary.w > 0, primary.h > 0 else {
            return
        }
        if clicked == primary {
            doc.selection = extra.popLast() ?? primary
        } else if let idx = extra.firstIndex(of: clicked) {
            extra.remove(at: idx)
            doc.selection = primary
        } else {
            extra.append(primary)
        }
        extraSelections = extra
    }

    /// `Shift`-click range selection merge matching `Selection::Merge` (`upstream/src/selection.h:87-125`).
    /// Safely merges cells across arbitrary nesting depths via their lowest common ancestor grid and ignores thin endpoints.
    public func merge(_ a: GridSelection, _ b: GridSelection) {
        guard !a.isThin, !b.isThin else {
            return
        }
        var from = a
        var to = b
        if a.grid != b.grid {
            guard let ga = doc.cell(at: a.grid)?.grid,
                  let gb = doc.cell(at: b.grid)?.grid,
                  a.x >= 0, a.y >= 0, a.x < ga.cols, a.y < ga.rows,
                  b.x >= 0, b.y >= 0, b.x < gb.cols, b.y < gb.rows else {
                return
            }
            let ap = a.grid + [a.y * ga.cols + a.x]
            let bp = b.grid + [b.y * gb.cols + b.x]
            var i = 0
            let limit = min(ap.count, bp.count) - 1
            while i < limit && ap[i] == bp[i] {
                i += 1
            }
            from = doc.selectionFor(path: Array(ap.prefix(i + 1)))
            to = doc.selectionFor(path: Array(bp.prefix(i + 1)))
        }
        guard from.grid == to.grid,
              let targetGrid = doc.cell(at: from.grid)?.grid,
              from.x >= 0, from.y >= 0, from.x < targetGrid.cols, from.y < targetGrid.rows,
              to.x >= 0, to.y >= 0, to.x < targetGrid.cols, to.y < targetGrid.rows else {
            return
        }
        doc.selection = GridSelection(
            grid: from.grid,
            x: min(from.x, to.x),
            y: min(from.y, to.y),
            w: abs(from.x - to.x) + 1,
            h: abs(from.y - to.y) + 1
        )
    }

    /// Collects unique `(cellPath, parentGridPath)` targets across `extraSelections + [sel]` (and descendants if `recursive`).
    public func multiSelectedCellPaths(recursive: Bool = false) -> [(path: CellPath, parentGridPath: CellPath)] {
        guard let primary = doc.selection else { return [] }
        var seen = Set<CellPath>()
        var targets: [(path: CellPath, parentGridPath: CellPath)] = []

        func collect(at path: CellPath, parentGridPath: CellPath) {
            guard !seen.contains(path), let cell = doc.cell(at: path) else { return }
            seen.insert(path)
            targets.append((path, parentGridPath))
            if recursive, let sub = cell.grid {
                for idx in 0..<sub.cells.count {
                    collect(at: path + [idx], parentGridPath: path)
                }
            }
        }

        for s in extraSelections + [primary] {
            guard s.w > 0, s.h > 0, let g = doc.cell(at: s.grid)?.grid else { continue }
            let maxY = min(g.rows, s.y + s.h)
            let maxX = min(g.cols, s.x + s.w)
            for y in max(0, s.y)..<maxY {
                for x in max(0, s.x)..<maxX {
                    collect(at: s.grid + [y * g.cols + x], parentGridPath: s.grid)
                }
            }
        }
        return targets
    }

    public func formatCells(
        recursive: Bool,
        apply body: (inout Sheet, [(path: CellPath, parentGridPath: CellPath)]) throws -> Void
    ) rethrows {
        let targets = multiSelectedCellPaths(recursive: recursive)
        guard !targets.isEmpty else { return }
        let keepEditing = (editing != nil)
        try change({
            try body(&doc, targets)
        }, finishEditing: !keepEditing)
    }

    /// Queries tri-state formatting across all disjoint selections (`R096`).
    public func styleState(for flag: TextStyleFlags) -> FormattingState {
        guard let s = doc.selection, s.w > 0, s.h > 0 else { return .off }
        let range = TreeSheetsEditCommands.textRange(in: self)
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        var anyOn = false
        var anyOff = false
        for entry in targets {
            guard let c = doc.cell(at: entry.path) else { continue }
            if TreeSheetsRichText.hasStyle(c, flag: flag, range: range) {
                anyOn = true
            } else {
                anyOff = true
            }
            if anyOn && anyOff {
                return .mixed
            }
        }
        return anyOn ? .on : .off
    }

    public func horizontalAlignmentState() -> (align: UInt8?, mixed: Bool) {
        let targets = multiSelectedCellPaths(recursive: false)
        guard let firstPath = targets.first?.path, let first = doc.cell(at: firstPath) else {
            return (nil, false)
        }
        for entry in targets.dropFirst() {
            if let c = doc.cell(at: entry.path), c.align != first.align {
                return (nil, true)
            }
        }
        return (first.align, false)
    }

    public func verticalAlignmentState() -> (valign: UInt8?, mixed: Bool) {
        let targets = multiSelectedCellPaths(recursive: false)
        guard let firstPath = targets.first?.path, let first = doc.cell(at: firstPath) else {
            return (nil, false)
        }
        for entry in targets.dropFirst() {
            if let c = doc.cell(at: entry.path), c.valign != first.valign {
                return (nil, true)
            }
        }
        return (first.valign, false)
    }

    public func horizontalAlignmentMenuState(for align: UInt8) -> FormattingState {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        var matched = 0
        for entry in targets {
            if doc.cell(at: entry.path)?.align == align {
                matched += 1
            }
        }
        if matched == 0 { return .off }
        return matched == targets.count ? .on : .mixed
    }

    public func verticalAlignmentMenuState(for valign: UInt8) -> FormattingState {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        var matched = 0
        for entry in targets {
            if doc.cell(at: entry.path)?.valign == valign {
                matched += 1
            }
        }
        if matched == 0 { return .off }
        return matched == targets.count ? .on : .mixed
    }

    /// Tri-state cell type matching `Document::SelectionHasCellType` (`upstream/src/document.h:4740-4743`):
    /// `.on` when all selected cells have `type`, `.mixed` when some do, `.off` when none do.
    public func cellTypeState(for type: UInt8) -> FormattingState {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        var matched = 0
        for entry in targets {
            if doc.cell(at: entry.path)?.type == type {
                matched += 1
            }
        }
        if matched == 0 { return .off }
        return matched == targets.count ? .on : .mixed
    }

    /// Tri-state todo checkbox state across all selected cells.
    public func checkboxState() -> FormattingState {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        var matched = 0
        for entry in targets {
            if doc.cell(at: entry.path)?.text.hasPrefix("☑") == true {
                matched += 1
            }
        }
        if matched == 0 { return .off }
        return matched == targets.count ? .on : .mixed
    }

    /// Tri-state layout/render style state across all selected cells (`V_GS`..`H_LS`, `GS`/`BS`/`LS`, `TEXTGRID`).
    public func layoutRenderState(for command: String) -> FormattingState {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else { return .off }
        let predicate: (Cell) -> Bool
        switch command {
        case "STYLEGRID", "GS": predicate = { $0.draw == 0 }
        case "STYLEBUBBLE", "BS": predicate = { $0.draw == 1 }
        case "STYLELINE", "LS": predicate = { $0.draw == 2 }
        case "V_GS": predicate = { $0.vertical && $0.draw == 0 }
        case "V_BS": predicate = { $0.vertical && $0.draw == 1 }
        case "V_LS": predicate = { $0.vertical && $0.draw == 2 }
        case "H_GS": predicate = { !$0.vertical && $0.draw == 0 }
        case "H_BS": predicate = { !$0.vertical && $0.draw == 1 }
        case "H_LS": predicate = { !$0.vertical && $0.draw == 2 }
        case "ORIENTATION", "TEXTGRID": predicate = { !$0.vertical }
        default: return .off
        }
        var matched = 0
        for entry in targets {
            if let c = doc.cell(at: entry.path), predicate(c) {
                matched += 1
            }
        }
        if matched == 0 { return .off }
        return matched == targets.count ? .on : .mixed
    }

    /// Returns whether a toolbar/menu toggle command is uniformly active across all selections (`R096`).
    public func isCommandChecked(_ id: String) -> Bool {
        if let bit = TreeSheetsEditCommands.styleBits[id] {
            return styleState(for: TextStyleFlags(rawValue: bit)) == .on
        }
        if id.count == 5, id.hasPrefix("BORD"), let digit = Int(id.dropFirst(4)), let g = grid {
            return doc.selection != nil && g.spacing == digit + 1
        }
        if let markIndex = TreeSheetsEditCommands.cellTypeCommands.firstIndex(of: id) {
            return cellTypeState(for: UInt8(markIndex)) == .on
        }
        if id == "TOGGLECHECK" {
            return checkboxState() == .on
        }
        if id == "HYPERLINK" {
            return selectionHasLink
        }
        if id == "EDITNOTE" {
            return selectionHasNote
        }
        if let hIndex = TreeSheetsEditCommands.horizontalAlignCommands.firstIndex(of: id) {
            return horizontalAlignmentMenuState(for: UInt8(hIndex)) == .on
        }
        if let vIndex = TreeSheetsEditCommands.verticalAlignCommands.firstIndex(of: id) {
            return verticalAlignmentMenuState(for: UInt8(vIndex)) == .on
        }
        if ["STYLEGRID", "STYLEBUBBLE", "STYLELINE", "GS", "BS", "LS",
            "V_GS", "V_BS", "V_LS", "H_GS", "H_BS", "H_LS",
            "ORIENTATION", "TEXTGRID"].contains(id) {
            return layoutRenderState(for: id) == .on
        }
        return false
    }

    /// Applies a tag text to all selected cells (including scattered `extraSelections`),
    /// matching C++ `Document::TagSet` (`upstream/src/document.h:4853-4870`):
    /// - Returns `NoSel()` (`missingSelection`) when no non-thin cells are selected.
    /// - Records one atomic undo step, exits inline editing, replaces text via `SetText` semantics
    ///   (control filtering + clearing stale `runs`/`links`), updates `edited`, and syncs formula `type`.
    public func applyTag(_ tagText: String) throws {
        let targets = multiSelectedCellPaths(recursive: false)
        guard !targets.isEmpty else {
            throw TreeSheetsError.missingSelection
        }
        let cleaned = TreeSheetsRichText.filterControls(tagText)
        let now = Self.nowMillis()
        change {
            for entry in targets {
                doc.root.modifyCell(at: entry.path) { cell in
                    cell.text = cleaned
                    cell.runs = []
                    cell.links = []
                    cell.type = Self.editedType(for: cell)
                    cell.edited = now
                }
            }
        }
    }

    public func setColor(target: ColorTarget, color: UInt32, recursive: Bool = false) {
        let rgb = color & 0xffffff
        let range = (target == .text) ? TreeSheetsEditCommands.textRange(in: self) : nil
        let now = Self.nowMillis()
        formatCells(recursive: recursive && range == nil) { sheet, targets in
            for entry in targets {
                if let range {
                    sheet.root.modifyCell(at: entry.path) { c in
                        TreeSheetsRichText.formatRange(&c, start: range.0, end: range.1) { run in
                            run.color = rgb
                        }
                        c.edited = now
                    }
                } else if target == .border {
                    sheet.root.modifyCell(at: entry.parentGridPath) { owner in
                        owner.grid?.border = rgb
                    }
                    sheet.root.modifyCell(at: entry.path) { $0.edited = now }
                } else if let cellText = sheet.cell(at: entry.path)?.text,
                          let existingTag = sheet.tagColors(for: cellText) {
                    if target == .cell {
                        sheet.setTag(cellText, background: rgb, foreground: existingTag.foreground)
                    } else {
                        sheet.setTag(cellText, background: existingTag.background, foreground: rgb)
                    }
                    sheet.root.modifyCell(at: entry.path) { $0.edited = now }
                } else if target == .cell {
                    sheet.root.modifyCell(at: entry.path) { c in
                        c.background = rgb
                        c.edited = now
                    }
                } else {
                    sheet.root.modifyCell(at: entry.path) { c in
                        c.color = rgb
                        TreeSheetsRichText.clearRunColors(&c)
                        c.edited = now
                    }
                }
            }
        }
    }

    // MARK: - View Zoom & Grid Traversal

    /// Mirrors `Document::ZoomOutIfNoGrid()` (`upstream/src/document.h:4183-4185`):
    /// whenever `doc.view` is non-empty and its path is invalid or its target cell no longer owns a grid,
    /// zooms out to the deepest valid ancestor that still owns a grid so the zoomed canvas is never broken.
    @discardableResult
    public func zoomOutIfNoGrid() -> Bool {
        guard !doc.view.isEmpty else { return false }
        let previous = doc.view
        var cur = doc.root
        var validDepth = 0
        for index in doc.view {
            guard let g = cur.grid, index >= 0, index < g.cells.count else { break }
            let next = g.cells[index]
            guard next.grid != nil else { break }
            cur = next
            validDepth += 1
        }
        guard validDepth < doc.view.count else { return false }
        let stepsOut = validDepth - doc.view.count
        _ = zoomInternal(stepsOut, fromRoot: false, recordHistory: false)
        if doc.view.count > validDepth {
            doc.view = Array(doc.view.prefix(validDepth))
        }
        return doc.view != previous
    }

    private func isValidViewHistoryTarget(_ path: CellPath) -> Bool {
        guard let cell = doc.cell(at: path),
              let g = cell.grid,
              g.cols > 0,
              g.rows > 0,
              !g.cells.isEmpty else {
            return false
        }
        return true
    }

    /// Returns `true` iff at least one valid, non-current target exists in `viewHistoryBack` (non-mutating).
    public var canNavigateViewBack: Bool {
        viewHistoryBack.contains { $0 != doc.view && isValidViewHistoryTarget($0) }
    }

    /// Returns `true` iff at least one valid, non-current target exists in `viewHistoryForward` (non-mutating).
    public var canNavigateViewForward: Bool {
        viewHistoryForward.contains { $0 != doc.view && isValidViewHistoryTarget($0) }
    }

    /// Records a normal hierarchy navigation away from `previousView`:
    /// pushes `previousView` onto `viewHistoryBack` (deduplicating consecutive identical entries and
    /// capping at `maxViewHistoryCount`) and clears `viewHistoryForward`.
    public func recordViewHistoryTransition(from previousView: CellPath) {
        guard previousView != doc.view else { return }
        if viewHistoryBack.last != previousView {
            viewHistoryBack.append(previousView)
            if viewHistoryBack.count > Self.maxViewHistoryCount {
                viewHistoryBack.removeFirst(viewHistoryBack.count - Self.maxViewHistoryCount)
            }
        }
        viewHistoryForward.removeAll(keepingCapacity: true)
    }

    private func applyRestoredViewPath(_ targetPath: CellPath) {
        if doc.root.grid?.folded == true {
            doc.root.grid?.folded = false
        }
        var curPath: CellPath = []
        for idx in targetPath {
            curPath.append(idx)
            if doc.cell(at: curPath)?.grid?.folded == true {
                doc.root.modifyCell(at: curPath) { cell in
                    cell.grid?.folded = false
                }
            }
        }

        doc.view = targetPath

        let preserveSelection: Bool = {
            guard let sel = doc.selection,
                  sel.grid.starts(with: targetPath),
                  let selGrid = doc.cell(at: sel.grid)?.grid,
                  selGrid.cols > 0,
                  selGrid.rows > 0 else {
                return false
            }
            if sel.isThin {
                return sel.x >= 0 && sel.x <= selGrid.cols && sel.y >= 0 && sel.y <= selGrid.rows
            }
            return sel.x >= 0 && sel.y >= 0 && sel.x + sel.w <= selGrid.cols && sel.y + sel.h <= selGrid.rows
        }()

        if !preserveSelection {
            anchor = nil
            choose(GridSelection(grid: targetPath, x: 0, y: 0, w: 1, h: 1))
        }
    }

    /// Navigates backward in per-document view history (`VIEWBACK`), automatically skipping stale/deleted
    /// or redundant entries. Zero-mutation no-op returning `false` when no valid back entry exists.
    @discardableResult
    public func navigateViewBack() -> Bool {
        guard let validIdx = viewHistoryBack.lastIndex(where: { $0 != doc.view && isValidViewHistoryTarget($0) }) else {
            return false
        }
        finish()
        let targetPath = viewHistoryBack[validIdx]
        viewHistoryBack.removeSubrange(validIdx..<viewHistoryBack.count)
        let previousView = doc.view
        if viewHistoryForward.last != previousView {
            viewHistoryForward.append(previousView)
            if viewHistoryForward.count > Self.maxViewHistoryCount {
                viewHistoryForward.removeFirst(viewHistoryForward.count - Self.maxViewHistoryCount)
            }
        }
        applyRestoredViewPath(targetPath)
        return true
    }

    /// Navigates forward in per-document view history (`VIEWFORWARD`), automatically skipping stale/deleted
    /// or redundant entries. Zero-mutation no-op returning `false` when no valid forward entry exists.
    @discardableResult
    public func navigateViewForward() -> Bool {
        guard let validIdx = viewHistoryForward.lastIndex(where: { $0 != doc.view && isValidViewHistoryTarget($0) }) else {
            return false
        }
        finish()
        let targetPath = viewHistoryForward[validIdx]
        viewHistoryForward.removeSubrange(validIdx..<viewHistoryForward.count)
        let previousView = doc.view
        if viewHistoryBack.last != previousView {
            viewHistoryBack.append(previousView)
            if viewHistoryBack.count > Self.maxViewHistoryCount {
                viewHistoryBack.removeFirst(viewHistoryBack.count - Self.maxViewHistoryCount)
            }
        }
        applyRestoredViewPath(targetPath)
        return true
    }

    public func maintainView() {
        _ = zoomOutIfNoGrid()
    }

    public func reveal(_ path: CellPath) {
        choose(doc.selectionFor(path: path))
        showSelection()
    }

    public func showSelection() {
        guard let s = doc.selection else { return }
        let parent = s.grid
        var common = 0
        while common < parent.count && common < doc.view.count && parent[common] == doc.view[common] {
            common += 1
        }
        // Inside a folded view root its children are already visible. Only unfold the route below it.
        var curPath = Array(parent.prefix(common))
        for index in parent.dropFirst(common) {
            curPath.append(index)
            doc.root.modifyCell(at: curPath) { cell in
                cell.grid?.folded = false
            }
        }
        if common < doc.view.count {
            _ = zoom(common - doc.view.count)
        }
    }

    public func enterGrid(cols: Int = 1, rows: Int = 1, width: Int = 80) throws {
        finish()
        guard let initialSel = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        if initialSel.w == 0 || initialSel.h == 0 {
            guard (initialSel.w == 1 && initialSel.h == 0) || (initialSel.w == 0 && initialSel.h == 1) else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            try change {
                var tracker = makeFilterPathTracker()
                _ = try TreeSheetsGrids.expand(in: &doc, defaultWidth: width, tracker: &tracker)
                applyFilterPathTracker(tracker)
                guard let targetPath = onePath, let currentOne = one, let s = doc.selection, let parentGrid = grid else {
                    throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
                }
                if currentOne.grid == nil {
                    let colWidth = (s.x >= 0 && s.x < parentGrid.widths.count) ? parentGrid.widths[s.x] : width
                    var sub = try Grid(cols: cols, rows: rows, styleCell: currentOne, defaultWidth: colWidth)
                    sub.border = parentGrid.border
                    sub.spacing = parentGrid.spacing
                    doc.root.modifyCell(at: targetPath) { $0.grid = sub }
                }
            }
        } else {
            guard let targetPath = onePath, let currentOne = one, let s = doc.selection, let parentGrid = grid else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            if currentOne.grid == nil {
                let colWidth = (s.x >= 0 && s.x < parentGrid.widths.count) ? parentGrid.widths[s.x] : width
                let border = parentGrid.border
                let spacing = parentGrid.spacing
                try change {
                    var sub = try Grid(cols: cols, rows: rows, styleCell: currentOne, defaultWidth: colWidth)
                    sub.border = border
                    sub.spacing = spacing
                    doc.root.modifyCell(at: targetPath) { $0.grid = sub }
                }
            }
        }
        let path = try doc.selectedPath()
        choose(GridSelection(grid: path, x: 0, y: 0, w: 1, h: 1))
        showSelection()
    }

    public func parent() {
        if editing != nil {
            finish(cancel: true)
            return
        }
        guard let s = doc.selection, let g = grid else { return }
        if !s.grid.isEmpty {
            choose(doc.selectionFor(path: s.grid))
        } else {
            choose(GridSelection(grid: [], x: 0, y: 0, w: g.cols, h: g.rows))
        }
        showSelection()
    }

    @discardableResult
    public func zoom(_ dir: Int, fromRoot: Bool = false) -> Bool {
        zoomInternal(dir, fromRoot: fromRoot, recordHistory: true)
    }

    @discardableResult
    private func zoomInternal(_ dir: Int, fromRoot: Bool, recordHistory: Bool) -> Bool {
        let previous = doc.view
        let depth = max(0, (fromRoot ? 0 : previous.count) + dir)
        if depth == 0 && previous.isEmpty {
            return false
        }
        var target = previous
        var foldedExitPath: CellPath? = nil
        if dir > 0 {
            guard let s = doc.selection else { return false }
            if one?.grid != nil, let selPath = try? doc.selectedPath() {
                target = selPath
            } else {
                target = s.grid
            }
        } else if depth < previous.count && !previous.isEmpty {
            // `upstream/src/document.h:1235-1238`: when zooming out past a folded view root,
            // move selection onto that folded cell only if selection is currently inside it
            // (so `ScrollOrZoom()` zooming out to reveal a selection elsewhere preserves that selection).
            for level in stride(from: previous.count, through: depth + 1, by: -1) {
                let candidate = Array(previous.prefix(level))
                if let s = doc.selection,
                   doc.within(s.grid, ancestor: candidate),
                   doc.cell(at: candidate)?.grid?.folded == true {
                    foldedExitPath = candidate
                }
            }
        }
        let nextView = Array(target.prefix(depth))
        if nextView.count == previous.count {
            return false
        }
        if let foldedExitPath {
            choose(doc.selectionFor(path: foldedExitPath))
        }
        doc.view = nextView
        if recordHistory {
            recordViewHistoryTransition(from: previous)
        }
        anchor = nil
        if let currentOne = one,
           let g = currentOne.grid,
           let selPath = try? doc.selectedPath(),
           selPath == doc.view {
            choose(GridSelection(grid: doc.view, x: 0, y: 0, w: g.cols, h: g.rows))
        }
        return true
    }

    public func next(backwards: Bool) throws {
        guard one != nil, let s = doc.selection, let g = grid else {
            throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
        }
        finish()
        let total = g.cells.count
        let n = (s.y * g.cols + s.x + (backwards ? -1 : 1) + total) % total
        choose(GridSelection(grid: s.grid, x: n % g.cols, y: n / g.cols, w: 1, h: 1))
        begin(.all)
    }

    public func arrow(dx: Int, dy: Int, shift: Bool, thin: Bool) {
        finish()
        guard var s = doc.selection, let g = grid else { return }
        let d = (dx != 0) ? dx : dy
        guard d != 0 else { return }
        let horizontal = (dx != 0)
        let limit = horizontal ? g.cols : g.rows

        var pos = horizontal ? s.x : s.y
        var size = horizontal ? s.w : s.h
        var other = horizontal ? s.h : s.w

        if shift {
            let dirVal = horizontal ? selectionDirection.0 : selectionDirection.1
            let leading = (size != 0 && dirVal != 0) ? dirVal : d
            let start = pos + (leading < 0 ? d : 0)
            let end = pos + size + (leading > 0 ? d : 0)
            pos = max(0, min(limit, start))
            size = max(0, min(limit, end) - pos)
            let nextDir = (size != 0) ? leading : 0
            if horizontal {
                s.x = pos
                s.w = size
                selectionDirection.0 = nextDir
            } else {
                s.y = pos
                s.h = size
                selectionDirection.1 = nextDir
            }
            doc.selection = s
            if s.w == 0 && s.h == 0 {
                choose(nil)
            }
            return
        }

        anchor = nil
        // `upstream/src/selection.h:314-354` (`Dir`):
        // - Perpendicular arrow from a thin line (`size == 0`) wraps modulo `limit` into a 1-cell selection.
        // - Parallel arrow along a thin line (`other == 0`) moves along the grid and stops at `0` / `limit - 1` (never exits to parent).
        if size == 0 {
            pos = (pos + (d < 0 ? -1 : 0) + limit) % limit
            size = 1
        } else if other == 0 {
            pos = max(0, min(limit - 1, pos + d))
        } else if thin {
            if d > 0 {
                pos += size
            }
            size = 0
            other = 1
            selectionDirection = (0, 0)
        } else {
            if pos + d >= 0 && pos + d + size <= limit {
                pos += d
            }
            selectionDirection = (0, 0)
        }

        if horizontal {
            s.x = pos
            s.w = size
            s.h = other
        } else {
            s.y = pos
            s.h = size
            s.w = other
        }
        doc.selection = s
    }

    public func eraseCells(before: Bool = false) {
        guard let s = doc.selection, let g = grid else { return }
        if s.w == 0 || s.h == 0 {
            guard s.w != 0 || s.h != 0 else { return }
            let pos = (s.w != 0) ? s.y : s.x
            let maxLimit = (s.w != 0) ? g.rows : g.cols
            if before ? (pos == 0) : (pos == maxLimit) {
                return
            }
            // `upstream/src/grid.h:698-700`: deleting the only row/col of the root grid is a no-op; avoid dirtying/undo.
            if maxLimit == 1 && s.grid.isEmpty {
                return
            }
            change {
                var tracker = makeFilterPathTracker()
                try? TreeSheetsGrids.removeLine(in: &doc, before: before, tracker: &tracker)
                applyFilterPathTracker(tracker)
            }
        } else {
            var startEdit = false
            change {
                var tracker = makeFilterPathTracker()
                startEdit = (try? TreeSheetsGrids.removeCells(in: &doc, tracker: &tracker)) ?? false
                applyFilterPathTracker(tracker)
            }
            if startEdit {
                begin(.start)
            }
        }
    }

    public func apply(recursive: Bool = false, _ fn: (inout Cell) throws -> Void) throws {
        try applyWithPath(recursive: recursive) { cell, _ in
            try fn(&cell)
        }
    }

    public func applyWithPath(recursive: Bool = false, _ fn: (inout Cell, CellPath) throws -> Void) throws {
        // `upstream/src/document.h:1264, 1321`: disambiguate missing selection (`NoSel()`) vs thin selection (`NoThin()`).
        guard let s = doc.selection else {
            throw TreeSheetsError.missingSelection
        }
        guard !s.isThin else {
            throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
        }
        try change {
            func visitCell(_ cell: inout Cell, path: CellPath) throws {
                try fn(&cell, path)
                if recursive, cell.grid != nil {
                    for idx in cell.grid!.cells.indices {
                        try visitCell(&cell.grid!.cells[idx], path: path + [idx])
                    }
                }
            }

            try doc.root.modifyCell(at: s.grid) { owner in
                guard owner.grid != nil else { return }
                let cols = owner.grid!.cols
                let maxY = min(owner.grid!.rows, s.y + s.h)
                let maxX = min(cols, s.x + s.w)
                for y in max(0, s.y)..<maxY {
                    for x in max(0, s.x)..<maxX {
                        let idx = y * cols + x
                        try visitCell(&owner.grid!.cells[idx], path: s.grid + [idx])
                    }
                }
            }
        }
    }

    // MARK: - Note, Hyperlink & Picture Operations (R066, R067, R092, R065, R049, R081, R084)

    /// Updates the selected cell's note (`R066`, `upstream/src/document.h:3383-3416`):
    /// - Rejects missing or multi-cell non-thin selections with `OneCell()`.
    /// - On an existing single cell, committing the same note text is a clean zero-undo no-op.
    /// - On a thin selection (`s.isThin`), lazily expands the thin line ONLY when `nextNote` is non-empty;
    ///   committing an empty note on a thin line creates no new row/column and no undo step.
    public func setNote(_ nextNote: String) throws {
        guard let sel = doc.selection else {
            throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
        }
        if let currentOne = one, let path = onePath {
            guard nextNote != currentOne.note else { return }
            change {
                doc.root.modifyCell(at: path) { $0.note = nextNote }
            }
            return
        }
        guard sel.isThin else {
            throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
        }
        guard !nextNote.isEmpty else { return }
        try change {
            var tracker = makeFilterPathTracker()
            try TreeSheetsGrids.expand(in: &doc, tracker: &tracker)
            applyFilterPathTracker(tracker)
            if let path = onePath {
                doc.root.modifyCell(at: path) { $0.note = nextNote }
            } else if let expandedSel = doc.selection,
                      let expandedGrid = doc.cell(at: expandedSel.grid)?.grid,
                      expandedSel.x >= 0, expandedSel.x < expandedGrid.cols,
                      expandedSel.y >= 0, expandedSel.y < expandedGrid.rows {
                let fallbackPath = expandedSel.grid + [expandedSel.y * expandedGrid.cols + expandedSel.x]
                doc.root.modifyCell(at: fallbackPath) { $0.note = nextNote }
            }
        }
    }

    /// Mirrors `Document::SelectedLink(Cell *c, int &from, int &to)` (`upstream/src/document.h:4685-4701`):
    /// computes the Unicode-scalar `[from, to)` range that hyperlink commands act on in the single selected cell,
    /// returning the first overlapping `TextLink` (if any).
    /// - When inline editing with a non-empty text selection: `[from, to)` is the selected scalar range.
    /// - When inline editing with a collapsed caret (`from == to`): expands to the link at `from` or `from - 1` if one exists.
    /// - When not inline editing: `[0, textScalarCount)`.
    public func selectedLinkSpan() -> (from: Int, to: Int, link: TextLink?)? {
        guard let c = one else { return nil }
        let textLen = c.text.unicodeScalars.count
        var from: Int
        var to: Int
        if let editState = editing {
            let loUTF16 = min(editState.caret.start, editState.caret.end)
            let hiUTF16 = max(editState.caret.start, editState.caret.end)
            from = TreeSheetsTextNavigation.scalarOffset(in: c.text, fromUTF16: loUTF16)
            to = TreeSheetsTextNavigation.scalarOffset(in: c.text, fromUTF16: hiUTF16)
        } else {
            from = 0
            to = textLen
        }
        if from == to {
            let linkAt: (Int) -> TextLink? = { pos in
                c.links.first { $0.start <= pos && pos < $0.start + $0.length }
            }
            if let k = linkAt(from) ?? (from > 0 ? linkAt(from - 1) : nil) {
                from = k.start
                to = k.start + k.length
            }
        }
        let firstOverlap = c.links.first { ($0.start + $0.length) > from && $0.start < to }
        return (from, to, firstOverlap)
    }

    /// Mirrors `Document::SelectionHasLink()` (`upstream/src/document.h:4703-4708`).
    public var selectionHasLink: Bool {
        selectedLinkSpan()?.link != nil
    }

    /// Mirrors `Document::SelectionHasNote()` (`upstream/src/document.h:4710-4713`).
    public var selectionHasNote: Bool {
        guard let c = one else { return false }
        return !c.note.isEmpty
    }

    /// Finds the nearest other cell matching `target` (plain text or formula-evaluated display text),
    /// mirroring `FormulaEvaluator::LinkTarget(cell, name)` (`upstream/src/evaluator.h:372-380`, `R065`).
    public func findLinkTarget(
        _ target: String,
        from selfPath: CellPath? = nil,
        variables: [String: Cell] = [:]
    ) -> CellPath? {
        guard !target.isEmpty else { return nil }
        let results = evaluatedFormulas(variables: variables)
        let origin = selfPath ?? onePath
        let fromPath = origin ?? (doc.view.isEmpty ? [0] : doc.view)
        return TreeSheetsFormulas.nearest(in: doc.root, from: fromPath, where: { cell, path in
            path != origin && !path.isEmpty && (results[path] ?? cell.text) == target
        })?.path
    }

    /// Computes the initial link dialog draft matching `A_HYPERLINK` (`upstream/src/document.h:3875-3900`).
    /// Returns `nil` if there is no single selected cell or `from >= to` (empty cell or collapsed caret with no link).
    public func selectedLinkDraft(variables: [String: Cell] = [:]) -> HyperlinkDraft? {
        guard let c = one, let span = selectedLinkSpan(), span.from < span.to else {
            return nil
        }
        if let old = span.link {
            return HyperlinkDraft(
                from: span.from,
                to: span.to,
                target: old.target,
                internalLink: old.internalLink,
                existingLink: old
            )
        }
        let scalars = Array(c.text.unicodeScalars)
        let lo = max(0, min(scalars.count, span.from))
        let hi = max(lo, min(scalars.count, span.to))
        let selection = TreeSheetsTextNavigation.string(from: scalars[lo..<hi])
        let isURLScheme = TreeSheetsRichText.hasURLScheme(selection)
        let isInternal = !isURLScheme && (findLinkTarget(selection, variables: variables) != nil)
        let initialTarget = (isURLScheme || isInternal) ? selection : ""
        return HyperlinkDraft(
            from: span.from,
            to: span.to,
            target: initialTarget,
            internalLink: isInternal,
            existingLink: nil
        )
    }

    /// Updates or removes a hyperlink on `[from, to)` from `selectedLinkSpan()`, preserving inline editing
    /// when active (`upstream/src/document.h:3916-3923`, `R067`).
    /// Returns `false` without mutating or pushing undo when `from >= to` (empty cell or collapsed caret with no link).
    @discardableResult
    public func applyHyperlink(target rawTarget: String, internalLink: Bool) throws -> Bool {
        guard let path = onePath, one != nil else {
            throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
        }
        guard let span = selectedLinkSpan(), span.from < span.to else {
            return false
        }
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        let keepEditing = (editing != nil)
        change({
            doc.root.modifyCell(at: path) { cell in
                TreeSheetsRichText.setLink(
                    &cell,
                    start: span.from,
                    end: span.to,
                    target: trimmed,
                    internalLink: internalLink
                )
                TreeSheetsRichText.normalizeRuns(&cell)
            }
        }, finishEditing: !keepEditing)
        return true
    }

    /// Returns the explicit `TextLink` matching `Document::SelectedLink` (`upstream/src/document.h:4685-4701`, `R067`).
    public func explicitLinkAtCaret() -> TextLink? {
        selectedLinkSpan()?.link
    }

    /// Resolves the link target at the current text caret (or first link when not editing) (`R092`).
    public func linkAtCaret(
        forceCellText: Bool = false,
        variables: [String: Cell] = [:]
    ) -> (target: String, internalLink: Bool) {
        guard let c = one, let path = onePath else {
            return ("", false)
        }
        if !forceCellText {
            let link: TextLink?
            if let editState = editing {
                let focusUTF16 = editState.caret.backward ? editState.caret.start : editState.caret.end
                let pos = TreeSheetsTextNavigation.scalarOffset(in: c.text, fromUTF16: focusUTF16)
                let linkAt: (Int) -> TextLink? = { p in
                    c.links.first { $0.start <= p && p < $0.start + $0.length }
                }
                link = linkAt(pos) ?? linkAt(pos - 1)
            } else {
                link = c.links.first
            }
            if let link {
                return (link.target, link.internalLink)
            }
        }
        return (cellDisplayText(at: path, variables: variables), false)
    }

    /// Navigates to an internal cell link target, matching both plain and formula-calculated titles (`R065`).
    @discardableResult
    public func openInternalLink(
        target: String,
        variables: [String: Cell] = [:],
        viewOptions: ViewOptions = ViewOptions()
    ) -> Bool {
        let results = evaluatedFormulas(variables: variables)
        if let foundPath = findLinkTarget(target, variables: variables) {
            reveal(foundPath)
            zoomTiny(through: true, options: viewOptions, evaluated: results)
            return true
        }
        return false
    }

    public func putPicture(_ picture: Picture, targetPath: CellPath? = nil) {
        if let targetPath, doc.cell(at: targetPath) != nil {
            change {
                let idx = TreeSheetsPictures.pictureIndex(in: &doc, picture: picture)
                lastInsertedPicture = doc.images[idx]
                doc.root.modifyCell(at: targetPath) { $0.image = idx }
            }
            return
        }
        change {
            var tracker = makeFilterPathTracker()
            if var s = doc.selection, !s.isThin, (s.w > 1 || s.h > 1) {
                // `upstream/src/document.h:3347`: when pasting an image onto a multi-cell selection,
                // collapse selection to the top-left cell.
                s.w = 1
                s.h = 1
                doc.selection = s
            }
            _ = try? TreeSheetsGrids.expand(in: &doc, tracker: &tracker)
            applyFilterPathTracker(tracker)
            let resolvedPath: CellPath?
            if let path = onePath ?? (try? doc.selectedPath()) {
                resolvedPath = path
            } else if let expandedSel = doc.selection,
                      let expandedGrid = doc.cell(at: expandedSel.grid)?.grid,
                      expandedSel.x >= 0, expandedSel.x < expandedGrid.cols,
                      expandedSel.y >= 0, expandedSel.y < expandedGrid.rows {
                resolvedPath = expandedSel.grid + [expandedSel.y * expandedGrid.cols + expandedSel.x]
            } else {
                resolvedPath = nil
            }
            guard let path = resolvedPath else { return }
            let idx = TreeSheetsPictures.pictureIndex(in: &doc, picture: picture)
            lastInsertedPicture = doc.images[idx]
            doc.root.modifyCell(at: path) { $0.image = idx }
        }
    }

    /// Atomically expands any thin selection (or collapses a multi-cell selection to top-left) and
    /// writes a single file path string into the target cell in one undoable transaction, matching
    /// `PasteOrDrop(wxFileDataObject)` fallback (`upstream/src/document.h:4247, 4267-4271`).
    @discardableResult
    public func pasteSingleFilePath(_ filePath: String) -> Bool {
        guard doc.selection != nil else { return false }
        let cleaned = cleanTreeSheetsText(filePath)
        var applied = false
        change {
            var tracker = makeFilterPathTracker()
            if var s = doc.selection, !s.isThin, (s.w > 1 || s.h > 1) {
                s.w = 1
                s.h = 1
                doc.selection = s
            }
            _ = try? TreeSheetsGrids.expand(in: &doc, tracker: &tracker)
            applyFilterPathTracker(tracker)
            guard let path = onePath ?? (try? doc.selectedPath()) else { return }
            let now = Self.nowMillis()
            doc.root.modifyCell(at: path) { cell in
                cell.text = cleaned
                cell.runs = []
                cell.links = []
                if cleaned.utf16.count > 1 && cleaned.hasPrefix("=") {
                    cell.type = 6
                } else if cell.type == 6 {
                    cell.type = 0
                }
                cell.edited = now
            }
            applied = true
        }
        return applied
    }

    public func recordLastPicture(_ picture: Picture) {
        lastInsertedPicture = picture
    }

    /// Mirrors `A_LASTIMAGE` (`upstream/src/document.h:3519-3561`):
    /// - When `lastPicture == nil`, clean zero-undo no-op.
    /// - On thin selections (`s.isThin` with no non-thin multi-selection targets), `loopallcellssel(c, true)` visits 0 cells
    ///   (clean zero-undo no-op, matching C++ where `A_LASTIMAGE` does not return `NoThin()`).
    /// - Otherwise applies `picture` recursively to all selected cells and nested subgrid cells in one atomic undo step.
    public func repeatLastPicture(_ explicitPicture: Picture? = nil) {
        guard let picture = explicitPicture ?? lastInsertedPicture else { return }
        let targets = multiSelectedCellPaths(recursive: true)
        guard !targets.isEmpty else { return }
        change {
            let idx = TreeSheetsPictures.pictureIndex(in: &doc, picture: picture)
            for entry in targets {
                doc.root.modifyCell(at: entry.path) { $0.image = idx }
            }
        }
    }

    /// Adjusts the view-level display scale of images in the selection (`IMAGESCF` / `IMAGESCN`) without altering outer thumbnails (`R084`).
    /// Matches `upstream/src/document.h:3664-3672, 4745-4767`:
    /// - When no images exist in selection (including nested subgrids), or no image scale changes, returns as a clean zero-undo, zero-dirty no-op.
    /// - On `IMAGESCN` (`percent == nil`), resets display scale to `1.0`, matching C++ `sys->frame->FromDIP(1.0)` on macOS:
    ///   under `wxOSX` / Cocoa, logical coordinates ARE DIPs so `FromDIP(1.0)` returns `1.0` (whereas `GetContentScaleFactor()` is `2.0` on Retina;
    ///   see `upstream/src/tsframe.h:2355` and `upstream/src/image.h:38-46`).
    public func scaleSelectedPicturesInView(percent: Double? = nil) {
        guard let s = doc.selection, s.w > 0, s.h > 0, let g = grid else { return }
        let baseDepth = s.grid.count + 1
        let viewDepth = doc.view.count
        var updates: [(path: CellPath, picture: Picture)] = []

        for y in max(0, s.y)..<min(g.rows, s.y + s.h) {
            for x in max(0, s.x)..<min(g.cols, s.x + s.w) {
                let topIdx = y * g.cols + x
                let topPath = s.grid + [topIdx]
                g.cells[topIdx].walk(prefix: []) { cell, relPath in
                    guard cell.image >= 0, cell.image < doc.images.count else { return }
                    let original = doc.images[cell.image]
                    let depth = baseDepth + relPath.count
                    let current = TreeSheetsPictures.pictureViewScale(original, pathDepth: depth, viewDepth: viewDepth)
                    let next: Double
                    if let percent, percent > 0 {
                        let maxScale = TreeSheetsPictures.maximumPictureScale(original, pathDepth: depth, viewDepth: viewDepth)
                        next = min(maxScale, max(1.0 / 16.0, current * 100.0 / percent))
                    } else {
                        next = 1.0 // IMAGESCN reset (`sys->frame->FromDIP(1.0)` == 1.0 on macOS)
                    }
                    if next != current {
                        let resized = TreeSheetsPictures.resizePictureInView(
                            original,
                            pathDepth: depth,
                            viewDepth: viewDepth,
                            next: next
                        )
                        updates.append((topPath + relPath, resized))
                    }
                }
            }
        }
        guard !updates.isEmpty else { return }
        change {
            for item in updates {
                let idx = TreeSheetsPictures.pictureIndex(in: &doc, picture: item.picture)
                doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
    }

    /// Resamples the underlying bitmap pixel resolution of images in the selection (`IMAGESCW` / `IMAGESCP`) in a single undo step (`image-commands.ts` parity).
    @discardableResult
    public func resampleSelectedPictures(targetWidth: Int? = nil, percent: Double? = nil) throws -> Int {
        guard let s = doc.selection, s.w > 0, s.h > 0, let g = grid else { return 0 }
        struct ImageDedupKey: Hashable {
            let name: String
            let scale: Double
            let levels: PictureLevels?
        }

        var targets: [(path: CellPath, key: ImageDedupKey, original: Picture)] = []
        var originals: [ImageDedupKey: Picture] = [:]

        for y in max(0, s.y)..<min(g.rows, s.y + s.h) {
            for x in max(0, s.x)..<min(g.cols, s.x + s.w) {
                let topIdx = y * g.cols + x
                let topPath = s.grid + [topIdx]
                g.cells[topIdx].walk(prefix: []) { cell, relPath in
                    guard cell.image >= 0, cell.image < doc.images.count else { return }
                    let pic = doc.images[cell.image]
                    let key = ImageDedupKey(name: TreeSheetsPictures.pictureName(pic), scale: pic.scale, levels: pic.levels)
                    targets.append((topPath + relPath, key, pic))
                    originals[key] = pic
                }
            }
        }
        guard !targets.isEmpty else { return 0 }

        var resampledByKey: [ImageDedupKey: Picture] = [:]
        for (key, pic) in originals {
            let updated: Picture
            if let targetWidth {
                updated = try TreeSheetsImageResampler.resamplePicture(pic, targetWidth: targetWidth)
            } else if let percent {
                updated = try TreeSheetsImageResampler.resamplePicture(pic, percent: percent)
            } else {
                continue
            }
            if updated.bytes != pic.bytes || updated.format != pic.format {
                resampledByKey[key] = updated
            }
        }

        let changedTargets = targets.filter { resampledByKey[$0.key] != nil }
        guard !changedTargets.isEmpty else { return 0 }

        change {
            var indexByKey: [ImageDedupKey: Int] = [:]
            for item in changedTargets {
                guard let updatedPic = resampledByKey[item.key] else { continue }
                let idx: Int
                if let existing = indexByKey[item.key] {
                    idx = existing
                } else {
                    let created = TreeSheetsPictures.pictureIndex(in: &doc, picture: updatedPic)
                    indexByKey[item.key] = created
                    idx = created
                }
                doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
        return changedTargets.count
    }

    /// Converts images in the selection between PNG and JPEG (`SAVE_AS_PNG` / `SAVE_AS_JPEG`) in a single undo step (`image-commands.ts` parity).
    @discardableResult
    public func convertSelectedPictures(to format: PictureFormat) throws -> Int {
        guard let s = doc.selection, s.w > 0, s.h > 0, let g = grid else { return 0 }
        struct ImageDedupKey: Hashable {
            let name: String
            let scale: Double
            let levels: PictureLevels?
        }

        var targets: [(path: CellPath, key: ImageDedupKey, original: Picture)] = []
        var originals: [ImageDedupKey: Picture] = [:]

        for y in max(0, s.y)..<min(g.rows, s.y + s.h) {
            for x in max(0, s.x)..<min(g.cols, s.x + s.w) {
                let topIdx = y * g.cols + x
                let topPath = s.grid + [topIdx]
                g.cells[topIdx].walk(prefix: []) { cell, relPath in
                    guard cell.image >= 0, cell.image < doc.images.count else { return }
                    let pic = doc.images[cell.image]
                    let key = ImageDedupKey(name: TreeSheetsPictures.pictureName(pic), scale: pic.scale, levels: pic.levels)
                    targets.append((topPath + relPath, key, pic))
                    originals[key] = pic
                }
            }
        }
        guard !targets.isEmpty else { return 0 }

        var convertedByKey: [ImageDedupKey: Picture] = [:]
        for (key, pic) in originals where pic.format != format {
            let updated = try TreeSheetsImageResampler.convertPicture(pic, to: format)
            if updated.format == format {
                convertedByKey[key] = updated
            }
        }

        let changedTargets = targets.filter { convertedByKey[$0.key] != nil }
        guard !changedTargets.isEmpty else { return 0 }

        change {
            var indexByKey: [ImageDedupKey: Int] = [:]
            for item in changedTargets {
                guard let updatedPic = convertedByKey[item.key] else { continue }
                let idx: Int
                if let existing = indexByKey[item.key] {
                    idx = existing
                } else {
                    let created = TreeSheetsPictures.pictureIndex(in: &doc, picture: updatedPic)
                    indexByKey[item.key] = created
                    idx = created
                }
                doc.root.modifyCell(at: item.path) { $0.image = idx }
            }
        }
        return changedTargets.count
    }

    /// Script-compatible per-cell view display scale adjustment (`SetImageDisplayScale`, `R084`).
    public func setPictureDisplayScale(at path: CellPath, percent: Double) {
        guard percent > 0, percent != 100,
              let cell = doc.cell(at: path),
              cell.image >= 0, cell.image < doc.images.count else {
            return
        }
        change {
            let pic = doc.images[cell.image]
            let depth = path.count
            let viewDepth = doc.view.count
            let maxScale = TreeSheetsPictures.maximumPictureScale(pic, pathDepth: depth, viewDepth: viewDepth)
            let current = TreeSheetsPictures.pictureViewScale(pic, pathDepth: depth, viewDepth: viewDepth)
            let next = max(1.0 / 16.0, min(maxScale, current * 100.0 / percent))
            let resized = TreeSheetsPictures.resizePictureInView(pic, pathDepth: depth, viewDepth: viewDepth, next: next)
            let newIdx = TreeSheetsPictures.pictureIndex(in: &doc, picture: resized)
            doc.root.modifyCell(at: path) { $0.image = newIdx }
        }
    }

    public func resizePictureInView(toPixelWidth targetWidth: Double) {
        guard targetWidth > 0,
              let path = onePath,
              let cell = one,
              cell.image >= 0, cell.image < doc.images.count else {
            return
        }
        let photo = doc.images[cell.image]
        let (w, h) = TreeSheetsPictures.pixels(photo)
        guard w > 0 && h > 0 else { return }
        let depth = path.count
        let viewDepth = doc.view.count
        let currentScale = TreeSheetsPictures.pictureViewScale(photo, pathDepth: depth, viewDepth: viewDepth)
        let shownWidth = (Double(w) / currentScale).rounded()
        guard targetWidth != shownWidth else { return }
        let limit = TreeSheetsPictures.maximumPictureScale(photo, pathDepth: depth, viewDepth: viewDepth)
        let next = min(limit, max(1.0 / 16.0, Double(w) / targetWidth))
        change {
            let resized = TreeSheetsPictures.resizePictureInView(photo, pathDepth: depth, viewDepth: viewDepth, next: next)
            let idx = TreeSheetsPictures.pictureIndex(in: &doc, picture: resized)
            doc.root.modifyCell(at: path) { $0.image = idx }
        }
    }

    /// Returns deduplicated original pictures referenced in the current selection (`R081`).
    public func deduplicatedSelectedPictures() -> [Picture] {
        var seenNames = Set<String>()
        var result: [Picture] = []
        for cell in doc.selectedCells(recursive: true) {
            guard cell.image >= 0, cell.image < doc.images.count else { continue }
            let pic = doc.images[cell.image]
            let key = TreeSheetsPictures.pictureName(pic)
            if !seenNames.contains(key) {
                seenNames.insert(key)
                result.append(pic)
            }
        }
        return result
    }

    // MARK: - Copy, Cut & Paste (R006, R007, R026, R040, R070)

    public func copySelection(
        mode: CopyMode = .normal,
        viewOptions: ViewOptions = ViewOptions(),
        variables: [String: Cell] = [:],
        flatHidden: ((Cell, CellPath) -> Bool)? = nil
    ) throws -> StructuredClipboard {
        // `upstream/src/document.h:3047`: missing selection -> `NoSel()`.
        guard let s = doc.selection, let g = grid else {
            throw TreeSheetsError.missingSelection
        }
        // `upstream/src/document.h:3109-3111`: reject thin selections with exact C++ `NoThin()`.
        if s.isThin {
            throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
        }
        let results = evaluatedFormulas(variables: variables)
        var clipSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        clipSheet.root.grid = try TreeSheetsGrids.block(in: doc)
        clipSheet.images = doc.images
        clipSheet.tags = doc.tags

        if mode == .continuousText {
            var pieces: [String] = []
            for y in s.y..<(s.y + s.h) {
                for x in s.x..<(s.x + s.w) {
                    let topIdx = y * g.cols + x
                    let topPath = s.grid + [topIdx]
                    if let flatHidden {
                        if !flatHidden(g.cells[topIdx], topPath) {
                            let val = results[topPath] ?? g.cells[topIdx].text
                            if !val.isEmpty { pieces.append(val + " ") }
                        }
                    } else {
                        g.cells[topIdx].walk(prefix: topPath) { child, path in
                            let val = results[path] ?? child.text
                            if !val.isEmpty { pieces.append(val + " ") }
                        }
                    }
                }
            }
            return StructuredClipboard(sheet: clipSheet, text: pieces.joined(), htmlFragment: "")
        }

        let originals = doc.selectedCells(recursive: false)
        var plainOut = ""
        if flatHidden == nil && originals.contains(where: { $0.grid != nil }) {
            for y in s.y..<(s.y + s.h) {
                for x in s.x..<(s.x + s.w) {
                    let idx = y * g.cols + x
                    let path = s.grid + [idx]
                    plainOut += TreeSheetsExchange.plain(g.cells[idx], depth: 0, path: path, evaluated: results)
                }
            }
        } else {
            func included(_ x: Int, _ y: Int) -> Bool {
                let idx = y * g.cols + x
                return !(flatHidden?(g.cells[idx], s.grid + [idx]) ?? false)
            }
            let cols = (s.x..<(s.x + s.w)).filter { x in
                flatHidden == nil || (s.y..<(s.y + s.h)).contains { y in included(x, y) }
            }
            for y in s.y..<(s.y + s.h) {
                if flatHidden != nil && cols.allSatisfy({ !included($0, y) }) {
                    continue
                }
                let rowStr = cols.map { x -> String in
                    let idx = y * g.cols + x
                    let v = included(x, y) ? (results[s.grid + [idx]] ?? g.cells[idx].text) : ""
                    if v.hasPrefix("\"") || v.contains("\t") {
                        return "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                    }
                    return v
                }.joined(separator: "\t")
                plainOut += rowStr + "\n"
            }
        }

        let htmlMode = (mode == .withImages) ? "EXPHTMLTI" : "EXPHTMLT"
        let html = TreeSheetsHTML.exportHTML(
            doc: doc,
            view: doc.view,
            mode: htmlMode,
            evaluated: results,
            settings: HTMLSettings(
                font: viewOptions.font,
                fixedFont: viewOptions.fixedFont,
                selection: s,
                flat: flatHidden
            )
        ).fragment

        return StructuredClipboard(sheet: clipSheet, text: plainOut, htmlFragment: html)
    }

    /// Mirrors `Document::CopyTextRange()` (`upstream/src/document.h:1128-1146`):
    /// when inline-editing with a non-empty text range `[caret.start, caret.end)`, returns the plain substring
    /// plus a single-cell rich `StructuredClipboard` (with `type = 0`, `grid = nil`, `image = -1`, `note = ""`,
    /// `colwidth = 0`) if the sliced substring contains any rich runs or hyperlinks; returns `nil` if not editing
    /// or the caret selection is collapsed.
    public func copyEditingTextRange() -> (text: String, richClipboard: StructuredClipboard?)? {
        guard let edit = editing, let cell = one else { return nil }
        let utf16Len = cell.text.utf16.count
        let loUTF16 = max(0, min(utf16Len, min(edit.caret.start, edit.caret.end)))
        let hiUTF16 = max(loUTF16, min(utf16Len, max(edit.caret.start, edit.caret.end)))
        let fromScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: loUTF16)
        let toScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: hiUTF16)
        guard fromScalar < toScalar else { return nil }

        let scalars = Array(cell.text.unicodeScalars)
        let slice = String(String.UnicodeScalarView(scalars[fromScalar..<toScalar]))
        guard let richCell = TreeSheetsRichText.sliceRichCell(cell, utf16Start: loUTF16, utf16End: hiUTF16) else {
            return (text: slice, richClipboard: nil)
        }
        var clipSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        clipSheet.root.grid?.widths = [0]
        clipSheet.root.grid?.cells = [richCell]
        clipSheet.images = []
        clipSheet.tags = []
        let richClip = StructuredClipboard(sheet: clipSheet, text: slice, htmlFragment: "")
        return (text: slice, richClipboard: richClip)
    }

    /// Mirrors `Cell::Paste` + `Text::Insert` + `Text::OverlayRuns` (`upstream/src/cell.h:594-612`,
    /// `upstream/src/text.h:1330-1356`) while inline-editing (`editing != nil`):
    /// inserts `rawSource.text` at the current caret (replacing any active range selection) and overlays
    /// `rawSource`'s inline runs (including cell-level `rawSource.style` on uncovered segments) and hyperlinks.
    @discardableResult
    public func pasteRichTextInEditor(from rawSource: Cell, sourceImages: [Picture] = []) -> Bool {
        guard let editState = editing,
              let path = onePath,
              let s = doc.selection,
              let g = grid,
              var cell = doc.cell(at: path) else {
            return false
        }
        let cleanedText = TreeSheetsRichText.filterControls(rawSource.text)
        let hasImage = rawSource.image >= 0 && rawSource.image < sourceImages.count
        guard !cleanedText.isEmpty || hasImage else { return false }

        record(makeSnapshot(caret: editState, textEdit: true))
        editing?.changed = true

        let utf16Len = cell.text.utf16.count
        let loUTF16 = max(0, min(utf16Len, min(editState.caret.start, editState.caret.end)))
        let hiUTF16 = max(loUTF16, min(utf16Len, max(editState.caret.start, editState.caret.end)))
        let startScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: loUTF16)
        let endScalar = TreeSheetsTextNavigation.scalarOffset(in: cell.text, fromUTF16: hiUTF16)

        let wasEmpty = cell.text.isEmpty
        if wasEmpty {
            if !rawSource.note.isEmpty {
                cell.note = rawSource.note
            }
            if !cleanedText.isEmpty {
                if cell.size == 0 {
                    for (dx, dy) in [(0, 1), (1, 0), (0, -1), (-1, 0)] {
                        let nx = max(0, min(g.cols - 1, s.x + dx))
                        let ny = max(0, min(g.rows - 1, s.y + dy))
                        let neighbor = g.cells[ny * g.cols + nx]
                        if !neighbor.text.isEmpty {
                            cell.size = neighbor.size
                            break
                        }
                    }
                }
                cell.background = rawSource.background
                cell.color = rawSource.color
                cell.style = rawSource.style
            }
        }

        if !cleanedText.isEmpty {
            TreeSheetsRichText.replaceText(
                &cell,
                start: startScalar,
                length: endScalar - startScalar,
                inserted: cleanedText,
                typing: true
            )
            if TreeSheetsRichText.isRich(rawSource) {
                var overlaySource = rawSource
                overlaySource.text = cleanedText
                TreeSheetsRichText.overlayRuns(&cell, at: startScalar, source: overlaySource)
            }
        }

        if hasImage {
            cell.image = TreeSheetsPictures.pictureIndex(in: &doc, picture: sourceImages[rawSource.image])
        }

        doc.root.modifyCell(at: path) { $0 = cell }
        let nextUTF16 = loUTF16 + cleanedText.utf16.count
        editing?.caret = Caret(start: nextUTF16, end: nextUTF16, backward: false)
        return true
    }

    public func cutSelection(
        mode: CopyMode = .normal,
        viewOptions: ViewOptions = ViewOptions(),
        variables: [String: Cell] = [:],
        flatHidden: ((Cell, CellPath) -> Bool)? = nil
    ) throws -> StructuredClipboard {
        let clip = try copySelection(mode: mode, viewOptions: viewOptions, variables: variables, flatHidden: flatHidden)
        eraseCells()
        return clip
    }

    /// Pastes a structured `Sheet` tile into this document, deduplicating referenced images (`R026`)
    /// and importing only tags actually displayed by the pasted cells (`R070`).
    public func pasteSheet(_ source: Sheet, mode: PasteMode? = nil) throws {
        guard let srcGrid = source.root.grid else { return }
        if editing != nil, srcGrid.cells.count == 1, let single = srcGrid.cells.first, single.grid == nil {
            _ = pasteRichTextInEditor(from: single, sourceImages: source.images)
            return
        }
        try change {
            var rootCopy = source.root
            var imageIndexMap: [Int: Int] = [:]

            func remapImages(in cell: inout Cell) {
                if cell.image >= 0 && cell.image < source.images.count {
                    if let mapped = imageIndexMap[cell.image] {
                        cell.image = mapped
                    } else {
                        let mapped = TreeSheetsPictures.pictureIndex(in: &doc, picture: source.images[cell.image])
                        imageIndexMap[cell.image] = mapped
                        cell.image = mapped
                    }
                }
                if cell.grid != nil {
                    for idx in cell.grid!.cells.indices {
                        remapImages(in: &cell.grid!.cells[idx])
                    }
                }
            }
            remapImages(in: &rootCopy)

            if !source.tags.isEmpty {
                let sourceResults = TreeSheetsFormulas.evaluateAll(in: source)
                source.root.walk { cell, path in
                    let displayed = sourceResults[path] ?? cell.text
                    if let colors = source.tagColors(for: displayed),
                       doc.tagColors(for: displayed) == nil {
                        doc.setTag(displayed, background: colors.background, foreground: colors.foreground)
                    }
                }
            }

            var tracker = makeFilterPathTracker()
            try TreeSheetsGrids.pasteBlock(in: &doc, source: rootCopy.grid!, mode: mode, tracker: &tracker)
            applyFilterPathTracker(tracker)
        }
    }

    /// Pastes style, alignment, size, image, and note from the copied template cell (`upstream/src/grid.h:1547-1557` `SetStyles`).
    public func pasteStyle(from source: Sheet) throws {
        guard let template = source.root.grid?.cells.first else {
            throw TreeSheetsError.invalidDimensions("No style to paste.")
        }
        let templateImage: Picture? = (template.image >= 0 && template.image < source.images.count)
            ? source.images[template.image]
            : nil
        try change {
            guard let s = doc.selection, !s.isThin else {
                throw TreeSheetsError.missingSelection
            }
            let mappedImageIdx: Int
            if let templateImage {
                mappedImageIdx = TreeSheetsPictures.pictureIndex(in: &doc, picture: templateImage)
            } else {
                mappedImageIdx = -1
            }
            let now = Self.nowMillis()
            doc.root.modifyCell(at: s.grid) { owner in
                guard owner.grid != nil else { return }
                let cols = owner.grid!.cols
                let rows = owner.grid!.rows
                for y in max(0, s.y)..<min(rows, s.y + s.h) {
                    for x in max(0, s.x)..<min(cols, s.x + s.w) {
                        let idx = y * cols + x
                        owner.grid!.cells[idx].background = template.background
                        owner.grid!.cells[idx].color = template.color
                        owner.grid!.cells[idx].style = template.style
                        owner.grid!.cells[idx].align = template.align
                        owner.grid!.cells[idx].valign = template.valign
                        owner.grid!.cells[idx].vertical = template.vertical
                        owner.grid!.cells[idx].draw = template.draw
                        owner.grid!.cells[idx].size = template.size
                        owner.grid!.cells[idx].image = mappedImageIdx
                        owner.grid!.cells[idx].note = template.note
                        owner.grid!.cells[idx].edited = now
                    }
                }
            }
        }
    }

    public func paste(
        text: String? = nil,
        forceTable: Bool = false,
        structuredClipboard: StructuredClipboard? = nil
    ) throws {
        if !forceTable, let clip = structuredClipboard, (text == nil || text == clip.text) {
            try pasteSheet(clip.sheet)
            return
        }
        if let text, !text.isEmpty {
            try TreeSheetsGrids.pasteText(in: self, input: text, forceTable: forceTable)
        }
    }

    // MARK: - Search, Replace & Filter (R019–R025, R061–R065, R099)

    /// Computes `[CellPath: Bool]` mapping every visible cell in `doc.view` (excluding folded interiors)
    /// to whether it renders at `tiny` thumbnail scale (`layout.ts` parity for `R019` and `R099`).
    public func visibleTinyMap(
        options: ViewOptions = ViewOptions(),
        evaluated explicitEvaluated: [CellPath: String]? = nil
    ) -> [CellPath: Bool] {
        guard let viewRoot = doc.cell(at: doc.view) else { return [:] }
        let results = explicitEvaluated ?? evaluatedFormulas()
        let bias = Double(doc.viewSizeBias())
        var out: [CellPath: Bool] = [:]

        @discardableResult
        func measureTiny(_ c: Cell, path: CellPath, depth: Int, forceTiny: Bool) -> Bool {
            let rawPt = options.baseSize - (options.shrink ? Double(depth) : 0.0) - Double(c.size) + bias
            let pt = max(options.baseSize - 8.0, min(options.baseSize + 32.0, rawPt))
            let isFilteredOut = (filtered != nil) && !(filtered!.contains(path))
            var tiny = forceTiny || (pt == options.baseSize - 8.0) || (isFilteredOut && c.grid == nil)
            let text = results[path] ?? c.text
            let hasHeader = !text.isEmpty || c.image >= 0

            if let g = c.grid, (!g.folded || path == doc.view) {
                let childForceTiny = forceTiny || (hasHeader && tiny)
                var allChildrenTiny = true
                for (i, child) in g.cells.enumerated() {
                    let childIsTiny = measureTiny(
                        child,
                        path: path + [i],
                        depth: depth + 1,
                        forceTiny: childForceTiny
                    )
                    if !childIsTiny {
                        allChildrenTiny = false
                    }
                }
                if !hasHeader {
                    tiny = allChildrenTiny
                }
            }
            out[path] = tiny
            return tiny
        }

        _ = measureTiny(viewRoot, path: doc.view, depth: 0, forceTiny: false)
        return out
    }

    public func zoomTiny(
        through: Bool = false,
        options: ViewOptions = ViewOptions(),
        evaluated: [CellPath: String]? = nil
    ) {
        let results = evaluated ?? evaluatedFormulas()
        let startView = doc.view
        while let currentPath = onePath {
            let tinyMap = visibleTinyMap(options: options, evaluated: results)
            guard tinyMap[currentPath] == true else { break }
            let previousPath = currentPath
            if !zoomInternal(1, fromRoot: false, recordHistory: false) { break }
            if !through && onePath == previousPath { break }
        }
        if doc.view != startView {
            recordViewHistoryTransition(from: startView)
        }
    }

    /// Reconciles an externally or programmatically updated `doc.selection` before rendering (`script-api.ts:74-83` parity):
    /// clears out-of-bounds selections, unfolds folded ancestors below `doc.view`, and zooms out of `tiny` micro-text cells without recording an undo entry.
    public func reconcileSelectionVisibility(
        through: Bool = false,
        options: ViewOptions = ViewOptions(),
        evaluated: [CellPath: String]? = nil
    ) {
        guard let sel = doc.selection else { return }
        guard let owner = doc.cell(at: sel.grid)?.grid,
              sel.x >= 0,
              sel.y >= 0,
              sel.w >= 0,
              sel.h >= 0,
              sel.x + sel.w <= owner.cols,
              sel.y + sel.h <= owner.rows else {
            choose(nil)
            return
        }
        showSelection()
        zoomTiny(through: through, options: options, evaluated: evaluated)
    }

    private func searchableCells(
        restrictToView: Bool,
        options: ViewOptions,
        evaluated: [CellPath: String]
    ) -> [(cell: Cell, path: CellPath)] {
        let base = restrictToView ? doc.view : []
        guard let baseCell = doc.cell(at: base) else { return [] }
        let tinyMap = restrictToView ? visibleTinyMap(options: options, evaluated: evaluated) : nil
        var entries: [(cell: Cell, path: CellPath)] = []
        baseCell.walk(prefix: base) { cell, path in
            guard path.count > base.count else { return }
            if let tinyMap {
                guard let isTiny = tinyMap[path], !isTiny else { return }
            }
            entries.append((cell, path))
        }
        return entries
    }

    /// Searches forward or backward for `term` (or next filtered match), matching evaluated formulas (`R020`),
    /// respecting view restriction (`R019`), and zooming deep tiny matches into legible view (`R099`).
    @discardableResult
    public func findNext(
        term: String,
        caseSensitive: Bool = true,
        restrictToView: Bool = false,
        reverse: Bool = false,
        filterMatchesOnly: Bool = false,
        jump: Bool = true,
        viewOptions: ViewOptions = ViewOptions(),
        variables: [String: Cell] = [:]
    ) -> CellPath? {
        let results = evaluatedFormulas(variables: variables)
        var cells = searchableCells(restrictToView: restrictToView, options: viewOptions, evaluated: results)
        guard !cells.isEmpty else { return nil }
        if reverse {
            cells.reverse()
        }
        let currentPath = onePath
        let currentIdx = currentPath.flatMap { p in cells.firstIndex(where: { $0.path == p }) } ?? -1
        for offset in 1...cells.count {
            let candidate = cells[(currentIdx + offset) % cells.count]
            let isMatch: Bool
            if filterMatchesOnly {
                isMatch = filtered?.contains(candidate.path) == true
            } else {
                let displayed = results[candidate.path] ?? candidate.cell.text
                isMatch = TreeSheetsSearch.matches(text: displayed, term: term, caseSensitive: caseSensitive)
            }
            if isMatch {
                if jump {
                    reveal(candidate.path)
                    zoomTiny(through: true, options: viewOptions, evaluated: results)
                }
                return candidate.path
            }
        }
        return nil
    }

    /// Performs literal search-and-replace (`R019`, `R021`, `R022`, `R023`, `upstream/src/document.h:2866-2887`,
    /// `grid.h:492-497, 1076-1084`, `cell.h:701-710`, `text.h:1386-1405`),
    /// returning both the number of modified cells and the next search match (for `.onceAndNext`).
    @discardableResult
    public func replaceDetailed(
        mode: ReplaceMode,
        term: String,
        replacement rawReplacement: String,
        caseSensitive: Bool = true,
        restrictToView: Bool = false,
        viewOptions: ViewOptions = ViewOptions(),
        variables: [String: Cell] = [:]
    ) -> (replacedCount: Int, nextMatch: CellPath?) {
        guard !term.isEmpty else { return (0, nil) }
        // `upstream/src/document.h:2871` & `text.h:24-29` (`Text::FilterControls`):
        // replace ASCII control chars (`< 0x20`) with `' '` 1-for-1 to preserve rich-text offsets.
        let replacement = cleanTreeSheetsText(rawReplacement)
        let results = evaluatedFormulas(variables: variables)

        var targetPaths: [CellPath] = []
        if mode == .all {
            // `upstream/src/cell.h:701-710` (`FindReplaceAllStart`) & `grid.h:492-497`:
            // start at `restrictToView ? doc.view : []`, skip start node's own text,
            // and skip `restrictToView && tiny` and `restrictToView && grid.folded` subtrees.
            let searchable = searchableCells(restrictToView: restrictToView, options: viewOptions, evaluated: results)
            targetPaths = searchable.map(\.path)
        } else if let s = doc.selection, s.w > 0, s.h > 0, let g = grid {
            // `upstream/src/grid.h:1076-1084` (`Grid::ReplaceStr`):
            // replace in the direct selected cells (`foreachcellinsel(c, sel)`), NOT recursively into subgrids.
            for y in max(0, s.y)..<min(g.rows, s.y + s.h) {
                for x in max(0, s.x)..<min(g.cols, s.x + s.w) {
                    let topIdx = y * g.cols + x
                    targetPaths.append(s.grid + [topIdx])
                }
            }
        }

        var edits: [(path: CellPath, ranges: [ScalarSpan])] = []
        for path in targetPaths {
            guard let cell = doc.cell(at: path) else { continue }
            guard TreeSheetsSearch.matches(text: cell.text, term: term, caseSensitive: caseSensitive) else {
                continue
            }
            let ranges = TreeSheetsSearch.replacementRanges(
                text: cell.text,
                term: term,
                caseSensitive: caseSensitive,
                replacement: replacement
            )
            if !ranges.isEmpty {
                edits.append((path, ranges))
            }
        }

        // Preserve clean state and redo history when there are no actual text edits (`R022`).
        if !edits.isEmpty {
            change {
                for editItem in edits {
                    doc.root.modifyCell(at: editItem.path) { cell in
                        for span in editItem.ranges.reversed() {
                            TreeSheetsRichText.replaceText(
                                &cell,
                                start: span.start,
                                length: span.length,
                                inserted: replacement
                            )
                        }
                        cell.type = Self.editedType(for: cell)
                    }
                }
            }
        }

        let nextMatch: CellPath?
        if mode == .onceAndNext {
            nextMatch = findNext(
                term: term,
                caseSensitive: caseSensitive,
                restrictToView: restrictToView,
                reverse: false,
                viewOptions: viewOptions,
                variables: variables
            )
        } else {
            nextMatch = nil
        }
        return (edits.count, nextMatch)
    }

    /// Performs literal search-and-replace (`R019`, `R021`, `R022`, `R023`, `upstream/src/document.h:2866-2887`),
    /// returning the number of modified cells.
    @discardableResult
    public func replace(
        mode: ReplaceMode,
        term: String,
        replacement rawReplacement: String,
        caseSensitive: Bool = true,
        restrictToView: Bool = false,
        viewOptions: ViewOptions = ViewOptions(),
        variables: [String: Cell] = [:]
    ) -> Int {
        replaceDetailed(
            mode: mode,
            term: term,
            replacement: rawReplacement,
            caseSensitive: caseSensitive,
            restrictToView: restrictToView,
            viewOptions: viewOptions,
            variables: variables
        ).replacedCount
    }

    private static func parseLocalDay(_ ymd: String, timeZone: TimeZone) -> Date? {
        let parts = ymd.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              month >= 1 && month <= 12,
              day >= 1 && day <= 31 else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        var comps = DateComponents()
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = cal.date(from: comps) else { return nil }
        // Verify calendar didn't roll invalid dates like Feb 31 into March
        let check = cal.dateComponents([.year, .month, .day], from: date)
        guard check.year == year && check.month == month && check.day == day else {
            return nil
        }
        return date
    }

    /// Recomputes `self.filtered` (display set) from `self.filteredRaw` (raw predicate matches),
    /// matching `Document::RecomputeFilteredDisplay` (`upstream/src/document.h:4887-4915`).
    /// Idempotent so toggling `FILTERSHOWROWS` or `FILTERSHOWSUBGRIDS` updates the live view immediately.
    public func recomputeFilteredDisplay(options: FilterOptions) {
        guard let raw = filteredRaw else { return }
        var expanded = Set<CellPath>()

        func visitGrid(_ g: Grid, gridPath: CellPath, showAll: Bool) {
            var visibleRowCols = [Bool](repeating: false, count: g.cells.count)
            for y in 0..<g.rows {
                var showRow = showAll
                if options.showRows && !showRow {
                    for x in 0..<g.cols {
                        if raw.contains(gridPath + [y * g.cols + x]) {
                            showRow = true
                            break
                        }
                    }
                }
                for x in 0..<g.cols {
                    let idx = y * g.cols + x
                    let path = gridPath + [idx]
                    let visible = showRow || raw.contains(path)
                    visibleRowCols[idx] = visible
                    if visible {
                        expanded.insert(path)
                    }
                }
            }
            for y in 0..<g.rows {
                for x in 0..<g.cols {
                    let idx = y * g.cols + x
                    if let sub = g.cells[idx].grid {
                        visitGrid(
                            sub,
                            gridPath: gridPath + [idx],
                            showAll: options.showSubgrids && visibleRowCols[idx]
                        )
                    }
                }
            }
        }

        if let rootGrid = doc.root.grid {
            visitGrid(rootGrid, gridPath: [], showAll: false)
        }
        filtered = expanded
    }

    /// Applies a filter to `self.filtered` (`R025`, `R061`, `R062`, `R063`, `upstream/src/document.h:2908-2979, 3952-3982, 4924-4962`).
    /// On invalid input (missing single cell or reversed date range), throws an error and preserves `self.filtered`.
    @discardableResult
    public func applyFilter(
        _ kind: FilterKind,
        options: FilterOptions = FilterOptions(),
        viewOptions: ViewOptions = ViewOptions(),
        restrictToView: Bool = false,
        variables: [String: Cell] = [:]
    ) throws -> CellPath? {
        switch kind {
        case .off:
            filtered = nil
            filteredRaw = nil
            return nil
        case .nextMatch:
            return findNext(
                term: "",
                filterMatchesOnly: true,
                viewOptions: viewOptions,
                variables: variables
            )
        default:
            break
        }

        var items: [(cell: Cell, path: CellPath)] = []
        doc.root.walk { cell, path in
            if !path.isEmpty {
                items.append((cell, path))
            }
        }

        var rawMatches = Set<CellPath>()
        switch kind {
        case .byCellBackground:
            guard doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard let src = one else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            let bg = src.background
            for (c, path) in items where c.background == bg {
                rawMatches.insert(path)
            }

        case .byCellText:
            guard doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard let src = one else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            let txt = src.text
            for (c, path) in items where c.text == txt {
                rawMatches.insert(path)
            }

        case .byCellStyle:
            guard doc.selection != nil else {
                throw TreeSheetsError.missingSelection
            }
            guard let src = one else {
                throw TreeSheetsError.invalidDimensions("This operation works on a single selected cell only.")
            }
            let st = src.style
            for (c, path) in items where c.style == st {
                rawMatches.insert(path)
            }

        case .hasNote:
            for (c, path) in items where !c.note.isEmpty {
                rawMatches.insert(path)
            }

        case .search(let term, let caseSensitive):
            let results = evaluatedFormulas(variables: variables)
            let scopePaths: Set<CellPath>? = restrictToView
                ? Set(searchableCells(restrictToView: true, options: viewOptions, evaluated: results).map(\.path))
                : nil
            for (c, path) in items {
                if let scopePaths, !scopePaths.contains(path) { continue }
                if TreeSheetsSearch.matches(text: results[path] ?? c.text, term: term, caseSensitive: caseSensitive) {
                    rawMatches.insert(path)
                }
            }

        case .tag(let tagName):
            guard !doc.tags.isEmpty else {
                throw TreeSheetsError.invalidDimensions("There are no tags in this document.")
            }
            if !tagName.isEmpty {
                filterTags = [tagName]
            }
            let results = evaluatedFormulas(variables: variables)
            for (c, path) in items where (results[path] ?? c.text) == tagName {
                rawMatches.insert(path)
            }

        case .tags(let tagNames):
            guard !doc.tags.isEmpty else {
                throw TreeSheetsError.invalidDimensions("There are no tags in this document.")
            }
            // `upstream/src/document.h:2948-2956`: empty selection leaves prior `filtertags` & filter unchanged.
            guard !tagNames.isEmpty else {
                return nil
            }
            filterTags = tagNames
            let results = evaluatedFormulas(variables: variables)
            for (c, path) in items where tagNames.contains(results[path] ?? c.text) {
                rawMatches.insert(path)
            }

        case .dateRange(let fromStr, let toStr, let timeZone):
            guard let startDay = Self.parseLocalDay(fromStr, timeZone: timeZone),
                  let endDayStart = Self.parseLocalDay(toStr, timeZone: timeZone),
                  startDay <= endDayStart else {
                throw TreeSheetsError.invalidDimensions("Choose a valid start and end date in chronological order.")
            }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = timeZone
            let endExclusive = cal.date(byAdding: .day, value: 1, to: endDayStart) ?? endDayStart.addingTimeInterval(86_400)
            let startMs = Self.nowMillis(startDay)
            let endMs = Self.nowMillis(endExclusive)
            for (c, path) in items where c.edited >= startMs && c.edited < endMs {
                rawMatches.insert(path)
            }

        case .recentPercent(let pct):
            // `upstream/src/document.h:4941-4952` (`ApplyEditFilter`): clamp to `1...99`,
            // sort descending by `edited`, and keep indices `i <= items.count * editfilter / 100`.
            filterPercent = max(1, min(99, pct))
            rawMatches = recentEditMatchPaths(in: items, percent: filterPercent)

        case .moreRecent:
            filterPercent = max(1, min(99, filterPercent + 1))
            rawMatches = recentEditMatchPaths(in: items, percent: filterPercent)

        case .lessRecent:
            filterPercent = max(1, min(99, filterPercent - 1))
            rawMatches = recentEditMatchPaths(in: items, percent: filterPercent)

        case .off, .nextMatch:
            return nil
        }

        // `upstream/src/document.h:4927-4933` (`ApplyFilter` with `filterunion`):
        // keep prior raw matches unless all cells were already shown.
        if options.union, let priorRaw = filteredRaw ?? filtered, priorRaw.count < items.count {
            rawMatches.formUnion(priorRaw)
        }
        filteredRaw = rawMatches
        recomputeFilteredDisplay(options: options)
        return nil
    }

    /// Exact C++ `Document::ApplyEditFilter` (`upstream/src/document.h:4941-4952`) index-based selection:
    /// sorts cells in descending `edited` order (preserving document order on ties) and keeps `i <= count * percent / 100`.
    private func recentEditMatchPaths(in items: [(cell: Cell, path: CellPath)], percent: Int) -> Set<CellPath> {
        guard !items.isEmpty else { return [] }
        let ordered = items.enumerated().sorted { lhs, rhs in
            if lhs.element.cell.edited != rhs.element.cell.edited {
                return lhs.element.cell.edited > rhs.element.cell.edited
            }
            return lhs.offset < rhs.offset
        }
        let maxIncludedIdx = min(ordered.count - 1, (ordered.count * percent) / 100)
        var keep = Set<CellPath>()
        keep.reserveCapacity(maxIncludedIdx + 1)
        for i in 0...maxIncludedIdx {
            keep.insert(ordered[i].element.path)
        }
        return keep
    }
}
