import AppKit
import Darwin
import Foundation
import Security
import TreeSheetsCore
import TreeSheetsMetal

// MARK: - Lobster Native Script Engine (`R002`, `R094`, `R095`)

@MainActor
final class LobsterScriptEngine {
    private unowned let workbench: WorkbenchState
    private var isRunning: Bool = false

    // Per-run cursor & state
    private var currentPath: CellPath = []
    private var cursorDocumentID: String? = nil
    private var selectedDocumentID: String? = nil
    private var drawnState: (documentID: String, path: CellPath)? = nil
    private var scriptClipboard: (cell: Cell, width: Int, images: [TreeSheetsCore.Picture])? = nil
    private var queuedUserFileNames: [String] = []
    private var agentResult: String = ""
    private var lastAgentResult: String = ""

    func takeLastAgentResult() -> String {
        let out = lastAgentResult
        lastAgentResult = ""
        return out
    }

    func queueUserFileName(_ path: String) {
        queuedUserFileNames.append(path)
    }

    func clearQueuedUserFileNames() {
        queuedUserFileNames.removeAll()
    }

    /// Pre-script rollback snapshot per touched `SheetDocument` (`R002`).
    private struct PreScriptSnapshot {
        let document: SheetDocument
        var initialDoc: Sheet
        var initialFiltered: Set<CellPath>?
        var initialEditing: (caret: Caret, changed: Bool)?
        var initialSaved: String?
        var initialExtraSelections: [GridSelection]
        var mutated: Bool
    }

    private var rollbackSnapshots: [String: PreScriptSnapshot] = [:]

    init(workbench: WorkbenchState) {
        self.workbench = workbench
    }

    func runScript(file: String, code: String) async throws -> String {
        guard !workbench.isTerminating else {
            throw TreeSheetsError.scriptError("The documents are closing.")
        }
        guard !isRunning else {
            throw TreeSheetsError.scriptError("busy")
        }
        guard let binaryURL = AppResources.lobsterExecutableURL() else {
            throw TreeSheetsError.scriptError("treesheets-lobster runtime binary not found.")
        }

        isRunning = true
        workbench.lastExecutedLobsterScriptFile = file
        agentResult = ""
        lastAgentResult = ""
        beginScriptSession()

        var succeeded = false
        defer {
            lastAgentResult = agentResult
            finalizeScriptSession(commit: succeeded)
            isRunning = false
            workbench.bumpRevision()
        }

        let initialPayloadObj: [String: Any] = ["file": file, "code": code]
        let initialPayloadData = try JSONSerialization.data(withJSONObject: initialPayloadObj)

        let engineRef = self
        try await Self.executeLobsterSubprocess(
            binaryURL: binaryURL,
            initialPayload: initialPayloadData,
            rpcHandler: { method, args in
                try await MainActor.run {
                    try engineRef.handleRPC(method: method, args: args)
                }
            }
        )

        succeeded = true
        return agentResult
    }

    // MARK: - Subprocess Pipe Transport (Off-MainActor Blocking I/O, Hopping to `@MainActor` per RPC)

    nonisolated private static func executeLobsterSubprocess(
        binaryURL: URL,
        initialPayload: Data,
        rpcHandler: @escaping @Sendable (String, [Any]) async throws -> Any?
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = binaryURL
                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardInput = stdinPipe
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                let stderrLock = NSLock()
                var stderrBuffer = Data()
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else { return }
                    stderrLock.lock()
                    stderrBuffer.append(chunk)
                    if stderrBuffer.count > 8192 {
                        stderrBuffer = Data(stderrBuffer.suffix(4096))
                    }
                    stderrLock.unlock()
                }

                do {
                    try proc.run()
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(throwing: error)
                    return
                }

                let stdinHandle = stdinPipe.fileHandleForWriting
                let stdoutHandle = stdoutPipe.fileHandleForReading

                func writeLine(_ data: Data) throws {
                    var framed = data
                    framed.append(0x0a)
                    try stdinHandle.write(contentsOf: framed)
                }

                do {
                    try writeLine(initialPayload)

                    var readBuffer = Data()
                    var sawDone = false
                    var doneError = ""

                    readLoop: while true {
                        while let newlineIndex = readBuffer.firstIndex(of: 0x0a) {
                            let lineData = Data(readBuffer[readBuffer.startIndex..<newlineIndex])
                            readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
                            if lineData.isEmpty { continue }

                            guard let msg = try JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                                continue
                            }
                            if (msg["done"] as? Bool) == true {
                                sawDone = true
                                doneError = (msg["error"] as? String) ?? ""
                                break readLoop
                            }

                            let method = (msg["method"] as? String) ?? ""
                            let args = (msg["args"] as? [Any]) ?? []

                            let sema = DispatchSemaphore(value: 0)
                            var replyPayload: [String: Any] = [:]
                            Task {
                                do {
                                    let val = try await rpcHandler(method, args)
                                    replyPayload = ["value": val ?? NSNull()]
                                } catch {
                                    replyPayload = ["error": error.localizedDescription]
                                }
                                sema.signal()
                            }
                            sema.wait()

                            let replyData = try JSONSerialization.data(withJSONObject: replyPayload)
                            try writeLine(replyData)
                        }

                        let chunk = stdoutHandle.availableData
                        if chunk.isEmpty {
                            break
                        }
                        readBuffer.append(chunk)
                    }

                    try? stdinHandle.close()
                    proc.waitUntilExit()
                    stderrPipe.fileHandleForReading.readabilityHandler = nil

                    stderrLock.lock()
                    let diagnostic = String(decoding: stderrBuffer, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    stderrLock.unlock()

                    if !sawDone || proc.terminationStatus != 0 || !doneError.isEmpty {
                        let msg = !doneError.isEmpty
                            ? doneError
                            : (!diagnostic.isEmpty ? diagnostic : "Lobster runtime exited with status \(proc.terminationStatus).")
                        if proc.isRunning { proc.terminate() }
                        continuation.resume(throwing: TreeSheetsError.scriptError(msg))
                        return
                    }

                    continuation.resume(returning: ())
                } catch {
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    if proc.isRunning { proc.terminate() }
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Atomic Rollback Session Lifecycle (`R002`, `R094`)

    private func beginScriptSession() {
        currentPath = []
        cursorDocumentID = workbench.activeDocument?.id
        selectedDocumentID = nil
        drawnState = nil
        rollbackSnapshots.removeAll()
        workbench.activeDocument?.finish()
    }

    private func captureSnapshotIfNeeded(for doc: SheetDocument) {
        guard rollbackSnapshots[doc.id] == nil else { return }
        doc.finish()
        rollbackSnapshots[doc.id] = PreScriptSnapshot(
            document: doc,
            initialDoc: doc.doc,
            initialFiltered: doc.filtered,
            initialEditing: doc.editing,
            initialSaved: doc.saved,
            initialExtraSelections: doc.extraSelections,
            mutated: false
        )
    }

    /// Commits pending script mutations on `doc` as a single undoable `SheetDocument.change` transaction,
    /// used either at successful script completion or immediately before an in-script `Undo` / `SaveDocument`.
    private func commitPendingSnapshot(for doc: SheetDocument) {
        guard var snap = rollbackSnapshots[doc.id], snap.mutated else { return }
        let finalDoc = doc.doc
        let finalFiltered = doc.filtered
        guard finalDoc != snap.initialDoc || finalFiltered != snap.initialFiltered else {
            doc.saved = snap.initialSaved
            snap.mutated = false
            rollbackSnapshots[doc.id] = snap
            return
        }
        // Restore initial state and execute one atomic `doc.change` so undo/redo & revision are 100% consistent
        doc.doc = snap.initialDoc
        doc.filtered = snap.initialFiltered
        doc.editing = snap.initialEditing
        doc.saved = snap.initialSaved
        doc.extraSelections = snap.initialExtraSelections
        doc.change {
            doc.doc = finalDoc
            doc.filtered = finalFiltered
        }
        // Refresh baseline snapshot to current committed state
        rollbackSnapshots[doc.id] = PreScriptSnapshot(
            document: doc,
            initialDoc: doc.doc,
            initialFiltered: doc.filtered,
            initialEditing: doc.editing,
            initialSaved: doc.saved,
            initialExtraSelections: doc.extraSelections,
            mutated: false
        )
    }

    private func finalizeScriptSession(commit: Bool) {
        drawnState = nil
        if commit {
            for snap in rollbackSnapshots.values where snap.mutated {
                commitPendingSnapshot(for: snap.document)
            }
            if let selDocID = selectedDocumentID,
               let selDoc = workbench.documents.first(where: { $0.id == selDocID }),
               let sel = selDoc.doc.selection {
                if let ownerGrid = selDoc.doc.cell(at: sel.grid)?.grid,
                   sel.x + sel.w <= ownerGrid.cols,
                   sel.y + sel.h <= ownerGrid.rows {
                    if selDoc.id == workbench.activeDocument?.id {
                        selDoc.showSelection()
                        selDoc.zoomTiny(options: workbench.settings.viewOptions)
                    }
                } else {
                    selDoc.choose(nil)
                }
            }
        } else {
            // Atomic rollback on script error (`R002`)!
            for snap in rollbackSnapshots.values where snap.mutated {
                let d = snap.document
                d.doc = snap.initialDoc
                d.filtered = snap.initialFiltered
                d.editing = snap.initialEditing
                d.saved = snap.initialSaved
                d.extraSelections = snap.initialExtraSelections
            }
        }
        rollbackSnapshots.removeAll()
        selectedDocumentID = nil
        currentPath = []
    }

    private func mutateDocument(_ d: SheetDocument, _ action: (SheetDocument) throws -> Void) rethrows {
        captureSnapshotIfNeeded(for: d)
        d.extraSelections = []
        try action(d)
        if var snap = rollbackSnapshots[d.id] {
            snap.mutated = true
            rollbackSnapshots[d.id] = snap
        }
        // Temporarily mark `d.saved = nil` if `doc` diverged so `IsModified` returns `true` during script execution
        if let snap = rollbackSnapshots[d.id], d.doc != snap.initialDoc {
            d.saved = nil
        }
    }

    private func mutateGrid(_ d: SheetDocument, _ action: (SheetDocument, inout CellPathTracker) throws -> Void) rethrows {
        let oldSelection = d.doc.selection
        let oldView = d.doc.view

        var viewCoords: [(Int, Int)] = []
        var owner = d.doc.root
        for idx in oldView {
            guard let g = owner.grid, idx >= 0, idx < g.cells.count else { break }
            viewCoords.append((idx % g.cols, idx / g.cols))
            owner = g.cells[idx]
        }
        let lastDrawnPath: CellPath = (drawnState?.documentID == d.id)
            ? drawnState!.path
            : oldView

        var tracker = d.makeFilterPathTracker()
        tracker["cursor"] = currentPath
        tracker["selectionGrid"] = oldSelection?.grid
        tracker["drawn"] = lastDrawnPath

        try mutateDocument(d) { doc in
            try action(doc, &tracker)
            doc.applyFilterPathTracker(tracker)
        }

        if let mappedCursor = tracker["cursor"], d.doc.cell(at: mappedCursor) != nil {
            currentPath = mappedCursor
        } else {
            currentPath = []
        }

        if let sel = oldSelection, d.doc.selection == sel {
            if let parentPath = tracker["selectionGrid"],
               let selGrid = d.doc.cell(at: parentPath)?.grid,
               sel.x + sel.w <= selGrid.cols,
               sel.y + sel.h <= selGrid.rows {
                var updatedSel = sel
                updatedSel.grid = parentPath
                d.doc.selection = updatedSel
            } else {
                d.choose(nil)
            }
        }

        if oldView != d.doc.view {
            drawnState = nil
        } else if !viewCoords.isEmpty {
            if let mappedDrawn = tracker["drawn"], d.doc.cell(at: mappedDrawn) != nil {
                drawnState = (documentID: d.id, path: mappedDrawn)
            } else {
                drawnState = nil
            }
            var newView: CellPath = []
            var cur = d.doc.root
            for (vx, vy) in viewCoords {
                guard let g = cur.grid, vx >= 0, vx < g.cols, vy >= 0, vy < g.rows else { break }
                let idx = vy * g.cols + vx
                let next = g.cells[idx]
                guard next.grid != nil else { break }
                newView.append(idx)
                cur = next
            }
            d.doc.view = newView
        }
    }

    /// Converts a UTF-8 byte offset inside `text` to a Unicode scalar offset, matching C++
    /// `TreeSheetsScriptImpl::TextPos(int utf8pos)` (`upstream/src/treesheets_impl.h:399-402`).
    /// Safely clamps negative offsets to `0`, out-of-bounds offsets to `text.unicodeScalars.count`,
    /// and mid-character UTF-8 offsets to the start scalar of that character without crashing.
    static func scalarIndexAtUTF8Byte(_ text: String, byteOffset: Int) -> Int {
        guard byteOffset > 0 else { return 0 }
        var scalarIndex = 0
        var utf8Seen = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let width = (v <= 0x7f) ? 1 : ((v <= 0x7ff) ? 2 : ((v <= 0xffff) ? 3 : 4))
            utf8Seen += width
            if utf8Seen > byteOffset {
                break
            }
            scalarIndex += 1
        }
        return scalarIndex
    }

    /// Converts a UTF-8 byte span `[start, start + size)` into a validated, clamped Unicode scalar
    /// range `[startScalar, endScalar)` safely handling negative inputs and integer overflow
    /// (`upstream/src/treesheets_impl.h:399-439`, `textruns.h:148-152, 285-288`).
    static func scalarRangeAtUTF8Span(_ text: String, start: Int, size: Int) -> Range<Int>? {
        guard size > 0 else { return nil }
        let utf8Len = text.utf8.count
        guard utf8Len > 0 else { return nil }
        let (rawEnd, overflow) = start.addingReportingOverflow(size)
        let clampedStartByte = max(0, min(utf8Len, start))
        let clampedEndByte = overflow ? utf8Len : max(0, min(utf8Len, rawEnd))
        guard clampedStartByte < clampedEndByte else { return nil }
        let startScalar = scalarIndexAtUTF8Byte(text, byteOffset: clampedStartByte)
        let endScalar = scalarIndexAtUTF8Byte(text, byteOffset: clampedEndByte)
        guard startScalar < endScalar else { return nil }
        return startScalar..<endScalar
    }

    /// Matches `Drawn(Cell *c)` + `Document::InView(const Cell *c)` (`upstream/src/treesheets_impl.h:657`,
    /// `upstream/src/document.h:1312-1318`): true iff `path == sheet.view` or `path` is a descendant of
    /// `sheet.view` with no folded strict ancestor between `sheet.view` and `path`.
    static func isCellDrawn(path: CellPath, in sheet: Sheet) -> Bool {
        let viewPath = sheet.view
        if path == viewPath {
            return true
        }
        guard path.count > viewPath.count else {
            return false
        }
        for i in 0..<viewPath.count where path[i] != viewPath[i] {
            return false
        }
        if viewPath.count + 1 < path.count {
            for depth in (viewPath.count + 1)..<path.count {
                let ancestorPath = Array(path.prefix(depth))
                if sheet.cell(at: ancestorPath)?.grid?.folded == true {
                    return false
                }
            }
        }
        return sheet.cell(at: path) != nil
    }

    // MARK: - Complete JSON-RPC `ScriptInterface` Dispatcher

    private func intArg(_ args: [Any], _ index: Int, default fallback: Int = 0) -> Int {
        guard index < args.count else { return fallback }
        if let n = args[index] as? NSNumber { return n.intValue }
        if let s = args[index] as? String, let v = Int(s) { return v }
        return fallback
    }

    private func uint32Arg(_ args: [Any], _ index: Int) -> UInt32 {
        guard index < args.count else { return 0 }
        if let n = args[index] as? NSNumber {
            return UInt32(truncatingIfNeeded: n.int64Value) & 0xffffff
        }
        if let s = args[index] as? String, let v = Int64(s) {
            return UInt32(truncatingIfNeeded: v) & 0xffffff
        }
        return 0
    }

    private func boolArg(_ args: [Any], _ index: Int) -> Bool {
        guard index < args.count else { return false }
        if let b = args[index] as? Bool { return b }
        if let n = args[index] as? NSNumber { return n.boolValue }
        return false
    }

    private func stringArg(_ args: [Any], _ index: Int) -> String? {
        guard index < args.count else { return nil }
        if args[index] is NSNull { return nil }
        if let s = args[index] as? String { return s }
        return "\(args[index])"
    }

    private func resolveFilePath(_ raw: String, defaultExtension: String? = nil) -> URL {
        let expanded = (raw as NSString).expandingTildeInPath
        var url: URL
        if expanded.hasPrefix("/") {
            url = URL(fileURLWithPath: expanded)
        } else {
            let base = workbench.activeDocument?.fileURL?.deletingLastPathComponent()
                ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            url = URL(fileURLWithPath: expanded, relativeTo: base)
        }
        if let ext = defaultExtension, url.pathExtension.isEmpty {
            url = url.appendingPathExtension(ext)
        }
        return url.standardizedFileURL
    }

    func handleRPC(method: String, args: [Any]) throws -> Any? {
        guard !workbench.isTerminating else {
            throw TreeSheetsError.scriptError("The documents are closing.")
        }

        // Host-level RPCs that don't require an active cell lookup
        switch method {
        case "BeginScript":
            beginScriptSession()
            return nil
        case "EndScript":
            return nil
        case "SetAgentResult":
            agentResult = stringArg(args, 0) ?? ""
            return nil
        case "CloseAgentSocket":
            // `upstream/src/treesheets_impl.h:479-486`: defer closing so the socket stays open
            // until the reply to the currently running agent `eval` request is written.
            workbench.agentServer.requestCloseAfterReply()
            return nil
        case "SetWindowSize":
            let w = max(320, intArg(args, 0, default: 1024))
            let h = max(240, intArg(args, 1, default: 768))
            if let win = workbench.mainWindow {
                var frame = win.frame
                frame.size = NSSize(width: w, height: h)
                win.setFrame(frame, display: true)
            }
            return nil
        case "GetVersion":
            return "2.24.14"
        case "GetExecutablePath":
            return Bundle.main.executablePath ?? CommandLine.arguments.first ?? ""
        case "GetDataPath", "GetDocPath":
            let rel = stringArg(args, 0) ?? ""
            let roots = AppResources.assetRoots()
            if !rel.isEmpty {
                for root in roots {
                    let candidate = root.appendingPathComponent(rel).standardizedFileURL
                    if FileManager.default.fileExists(atPath: candidate.path) {
                        return candidate.path
                    }
                }
            }
            if let root = roots.first {
                return root.appendingPathComponent(rel).standardizedFileURL.path
            }
            return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(rel).path
        case "GetFileNameFromUser":
            if !queuedUserFileNames.isEmpty {
                return queuedUserFileNames.removeFirst()
            }
            guard !workbench.launchConfig.headless else { return "" }
            let isSave = boolArg(args, 0)
            if isSave {
                let panel = NSSavePanel()
                return (panel.runModal() == .OK) ? (panel.url?.path ?? "") : ""
            } else {
                let panel = NSOpenPanel()
                panel.allowsMultipleSelection = false
                panel.canChooseDirectories = false
                return (panel.runModal() == .OK) ? (panel.url?.path ?? "") : ""
            }
        default:
            break
        }

        guard let d = workbench.activeDocument else {
            throw TreeSheetsError.scriptError("No document open.")
        }

        // R094: Safely reset cursor if active document changed or cursor path became invalid
        if cursorDocumentID != d.id || d.doc.cell(at: currentPath) == nil {
            currentPath = []
            drawnState = nil
            cursorDocumentID = d.id
        }

        if method == "GoToRoot" {
            currentPath = []
            return nil
        }

        let currentCell = d.doc.cell(at: currentPath) ?? d.doc.root
        let currentGrid = currentCell.grid
        let parentPath: CellPath? = currentPath.isEmpty ? nil : Array(currentPath.dropLast())
        let parentGrid: Grid? = parentPath.flatMap { d.doc.cell(at: $0)?.grid }
        let currentCol: Int = {
            guard let pg = parentGrid, pg.cols > 0, let last = currentPath.last else { return 0 }
            return last % pg.cols
        }()

        // R095: Reuse `SheetDocument`'s single-pass formula evaluation cache lazily
        var cachedEvaluated: [CellPath: String]? = nil
        func displayText(of cell: Cell, at path: CellPath) -> String {
            if cell.type == 6 {
                if cachedEvaluated == nil {
                    cachedEvaluated = d.evaluatedFormulas(variables: workbench.variables(for: d))
                }
                return cachedEvaluated?[path] ?? cell.text
            }
            return cell.text
        }

        let x = intArg(args, 0)
        let y = intArg(args, 1)
        let w = intArg(args, 2)
        let h = intArg(args, 3)
        let str = stringArg(args, 0) ?? ""
        let flag = boolArg(args, 0)

        func inCurrentGridRange() -> Bool {
            guard let g = currentGrid else { return false }
            return x >= 0 && y >= 0 && w >= 0 && h >= 0 && (x + w) <= g.cols && (y + h) <= g.rows
        }

        switch method {
        case "GoToView":
            if let drawn = drawnState, drawn.documentID == d.id, d.doc.cell(at: drawn.path) != nil {
                currentPath = drawn.path
            } else {
                currentPath = d.doc.view
            }
            return nil

        case "GoToSelection":
            if let sel = d.doc.selection, sel.w > 0, sel.h > 0, let selPath = try? d.doc.selectedPath() {
                currentPath = selPath
            }
            return nil

        case "GoToParent":
            if !currentPath.isEmpty {
                currentPath.removeLast()
            }
            return nil

        case "HasParent":
            return !currentPath.isEmpty

        case "HasSelection":
            return d.doc.selection != nil

        case "GoToChild":
            if let g = currentGrid, x >= 0, x < g.cells.count {
                currentPath.append(x)
            }
            return nil

        case "GoToColumnRow":
            if let g = currentGrid, x >= 0, x < g.cols, y >= 0, y < g.rows {
                currentPath.append(y * g.cols + x)
            }
            return nil

        case "GoToPath":
            let rawPath = (args.first as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            var node = d.doc.root
            for (depthIdx, step) in rawPath.enumerated() {
                guard let g = node.grid, step >= 0, step < g.cells.count else {
                    return depthIdx
                }
                node = g.cells[step]
            }
            currentPath = rawPath
            return -1

        case "GetPath":
            return currentPath

        case "NumChildren":
            return currentGrid?.cells.count ?? 0

        case "NumColumnsRows":
            return [currentGrid?.cols ?? 0, currentGrid?.rows ?? 0]

        case "IsGrid":
            return currentGrid != nil

        case "SelectionBox":
            let sel = d.doc.selection
            return [
                [sel?.x ?? 0, sel?.y ?? 0],
                [sel?.w ?? 0, sel?.h ?? 0]
            ]

        case "SelectCurrent":
            if !currentPath.isEmpty {
                captureSnapshotIfNeeded(for: d)
                d.choose(d.doc.selectionFor(path: currentPath))
                selectedDocumentID = d.id
            }
            return nil

        case "SelectRange":
            if inCurrentGridRange() {
                captureSnapshotIfNeeded(for: d)
                d.choose(GridSelection(grid: currentPath, x: x, y: y, w: w, h: h))
                selectedDocumentID = d.id
            }
            return nil

        case "Zoom":
            drawnState = nil
            captureSnapshotIfNeeded(for: d)
            return d.zoom(x, fromRoot: boolArg(args, 1))

        case "GetText":
            return displayText(of: currentCell, at: currentPath)

        case "GetFormula":
            return currentCell.type == 6 ? currentCell.text : ""

        case "GetNote":
            return currentCell.note

        case "SetText", "SetFormula":
            guard parentGrid != nil else { return nil }
            let nextValue = (method == "SetFormula" && str.isEmpty)
                ? displayText(of: currentCell, at: currentPath)
                : cleanTreeSheetsText(str)
            let now = Int64(Date().timeIntervalSince1970 * 1000)
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { c in
                    c.text = nextValue
                    c.runs = []
                    c.links = []
                    c.edited = now
                    if method == "SetFormula" {
                        c.type = str.isEmpty ? 0 : 6
                        if c.type == 6 && !nextValue.hasPrefix("=") {
                            c.text = "=" + nextValue
                        }
                    } else if c.type == 6 {
                        c.type = 0
                    }
                }
            }
            return nil

        case "SetNote":
            guard parentGrid != nil else { return nil }
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { $0.note = str }
            }
            return nil

        case "GetCellType":
            return Int(currentCell.type)

        case "SetCellType":
            let prevDisplay = displayText(of: currentCell, at: currentPath)
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { c in
                    let clamped = UInt8(clamping: max(0, min(6, x)))
                    // `upstream/src/treesheets_impl.h:607`: infer against evaluated display text.
                    c.type = (clamped == 1) ? TreeSheetsProgram.inferCellType(prevDisplay) : clamped
                    if c.type == 6 && !c.text.hasPrefix("=") {
                        c.text = "=" + c.text
                    } else if c.type != 6 {
                        c.text = prevDisplay
                    }
                }
            }
            return nil

        case "CreateGrid":
            // `upstream/src/script_interface.h:7`, `treesheets_impl.h:316`: max_new_grid_cells = 256 * 256.
            let maxNewGridCells: Int64 = 256 * 256
            if currentGrid == nil && x > 0 && y > 0 && Int64(x) <= maxNewGridCells && Int64(y) <= maxNewGridCells && Int64(x) * Int64(y) <= maxNewGridCells {
                let colWidth = (parentGrid != nil && currentCol < parentGrid!.widths.count)
                    ? parentGrid!.widths[currentCol]
                    : workbench.settings.defaultColumnWidth
                try mutateDocument(d) { doc in
                    var sub = try Grid(cols: x, rows: y, styleCell: currentCell, defaultWidth: colWidth)
                    if let pg = parentGrid {
                        sub.spacing = pg.spacing
                        sub.border = pg.border
                    }
                    doc.doc.root.modifyCell(at: currentPath) { $0.grid = sub }
                }
            }
            return nil

        case "InsertColumn", "InsertColumns", "InsertRow", "InsertRows":
            let isColumn = method.hasPrefix("InsertColumn")
            let count = max(1, args.count >= 2 ? intArg(args, 1, default: 1) : 1)
            if let g = currentGrid, x >= 0, x <= (isColumn ? g.cols : g.rows) {
                let colWidth = (parentGrid != nil && currentCol < parentGrid!.widths.count)
                    ? parentGrid!.widths[currentCol]
                    : workbench.settings.defaultColumnWidth
                let targetGridPath = currentPath
                let oldCols = g.cols
                let axis: GridAxis = isColumn ? .column : .row
                try mutateGrid(d) { doc, tracker in
                    var updated = g
                    try TreeSheetsGrids.insert(
                        in: &updated,
                        axis: axis,
                        index: x,
                        count: count,
                        colWidth: colWidth
                    )
                    doc.doc.root.modifyCell(at: targetGridPath) { $0.grid = updated }
                    tracker.didInsert(in: targetGridPath, axis: axis, index: x, count: count, oldCols: oldCols)
                }
            }
            return nil

        case "Delete":
            if inCurrentGridRange() && (w * h) > 0 {
                let targetPath = currentPath
                try mutateGrid(d) { doc, tracker in
                    doc.choose(GridSelection(grid: targetPath, x: x, y: y, w: w, h: h))
                    _ = try TreeSheetsGrids.removeCells(in: &doc.doc, tracker: &tracker)
                    doc.choose(nil)
                    _ = doc.zoom(-1, fromRoot: true)
                }
            }
            return nil

        case "SortSelection":
            guard let sel = d.doc.selection, (sel.w == 1 || sel.h > 1), let g = d.grid else {
                return false
            }
            let evalResults = d.evaluatedFormulas(variables: workbench.variables(for: d))
            mutateGrid(d) { doc, tracker in
                var updated = g
                var unusedFilter: Set<CellPath>? = nil
                TreeSheetsGrids.sortGrid(
                    &updated,
                    selection: sel,
                    descending: flag,
                    gridPath: sel.grid,
                    evaluated: evalResults,
                    filtered: &unusedFilter,
                    tracker: &tracker
                )
                doc.doc.root.modifyCell(at: sel.grid) { $0.grid = updated }
            }
            return true

        case "GetRelativeSize":
            return Int(-currentCell.size)

        case "SetRelativeSize":
            // `upstream/src/lobster_impl.cpp:291`: clamp relative size to -10..10.
            let clamped = max(-10, min(10, x))
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { $0.size = Int32(-clamped) }
            }
            return nil

        case "GetStyle":
            return Int(currentCell.style)

        case "SetStyle":
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { c in
                    c.style = UInt32(truncatingIfNeeded: x) & 0x1F
                    c.runs = []
                    c.edited = Int64(Date().timeIntervalSince1970 * 1000)
                }
            }
            return nil

        case "GetRenderStyle":
            return Int(currentCell.draw)

        case "IsVerticalLayout":
            return currentCell.vertical

        case "GetTextAlignment":
            return Int(currentCell.align)

        case "GetVerticalAlignment":
            return Int(currentCell.valign)

        case "SetTextAlignment":
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { $0.align = UInt8(clamping: max(0, min(3, x))) }
            }
            return nil

        case "SetVerticalAlignment":
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { $0.valign = UInt8(clamping: max(0, min(3, x))) }
            }
            return nil

        case "GetBackgroundColor":
            return currentCell.background

        case "GetTextColor":
            return currentCell.color

        case "GetBorderColor":
            return currentGrid?.border ?? 0

        case "SetBackgroundColor", "SetTextColor", "SetBorderColor":
            // `upstream/src/treesheets_impl.h:371`: SetBorderColor is a no-op when current has no grid.
            if method == "SetBorderColor" && currentGrid == nil {
                return nil
            }
            let col = uint32Arg(args, 0)
            let recursive = boolArg(args, 1)
            mutateDocument(d) { doc in
                func apply(to cell: inout Cell) {
                    if method == "SetBackgroundColor" {
                        cell.background = col
                    } else if method == "SetTextColor" {
                        cell.color = col
                    } else if cell.grid != nil {
                        cell.grid!.border = col
                    }
                    if recursive, cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            apply(to: &cell.grid!.cells[idx])
                        }
                    }
                }
                doc.doc.root.modifyCell(at: currentPath) { apply(to: &$0) }
            }
            return nil

        case "SetTextFiltered":
            if parentGrid != nil {
                let targetPath = currentPath
                mutateDocument(d) { doc in
                    if doc.filtered == nil && flag {
                        var allPaths = Set<CellPath>()
                        doc.doc.root.walk { _, p in allPaths.insert(p) }
                        doc.filtered = allPaths
                    }
                    if flag {
                        doc.filtered?.remove(targetPath)
                    } else {
                        doc.filtered?.insert(targetPath)
                    }
                }
            }
            return nil

        case "IsTextFiltered":
            guard let f = d.filtered else { return false }
            return !f.contains(currentPath)

        case "GetColWidth":
            guard let pg = parentGrid, currentCol < pg.widths.count else { return 0 }
            return pg.widths[currentCol]

        case "SetColWidth":
            if let pPath = parentPath, parentGrid != nil {
                mutateDocument(d) { doc in
                    doc.doc.root.modifyCell(at: pPath) { owner in
                        if owner.grid != nil && currentCol < owner.grid!.widths.count {
                            owner.grid!.widths[currentCol] = max(5, x)
                        }
                    }
                }
            }
            return nil

        case "SetSpanStyle", "SetSpanTextColor", "SetLink":
            // `upstream/src/treesheets_impl.h:399-439`, `text.h:464-471`:
            // validate/clamp UTF-8 byte offsets safely, mask style bits (`& 0x1F`) and 24-bit BGR
            // colors (`& 0xffffff`), coalesce/normalize runs & links, and bump `c.edited`.
            if let scalarRange = Self.scalarRangeAtUTF8Span(currentCell.text, start: x, size: y) {
                let startScalar = scalarRange.lowerBound
                let endScalar = scalarRange.upperBound
                mutateDocument(d) { doc in
                    doc.doc.root.modifyCell(at: currentPath) { c in
                        if method == "SetLink" {
                            TreeSheetsRichText.setLink(
                                &c,
                                start: startScalar,
                                end: endScalar,
                                target: stringArg(args, 2) ?? "",
                                internalLink: boolArg(args, 3)
                            )
                        } else {
                            let spanStyleVal = UInt32(truncatingIfNeeded: w) & 0x1F
                            let spanColorVal = uint32Arg(args, 2) & 0xffffff
                            TreeSheetsRichText.formatRange(&c, start: startScalar, end: endScalar) { run in
                                if method == "SetSpanStyle" {
                                    run.style = spanStyleVal
                                } else {
                                    run.color = spanColorVal
                                }
                            }
                            TreeSheetsRichText.normalizeRuns(&c)
                        }
                        c.edited = Int64(Date().timeIntervalSince1970 * 1000)
                    }
                }
            }
            return nil

        case "GetSpanStyle", "GetSpanTextColor", "GetLink":
            // `upstream/src/treesheets_impl.h:412-439`: out-of-bounds or uncovered positions fall
            // back cleanly to `currentCell.style`, `currentCell.color`, or `["", false]`.
            let utf8Len = currentCell.text.utf8.count
            guard x >= 0 && x < utf8Len else {
                if method == "GetLink" {
                    return ["", false]
                } else if method == "GetSpanStyle" {
                    return Int(currentCell.style)
                } else {
                    return currentCell.color
                }
            }
            let pos = Self.scalarIndexAtUTF8Byte(currentCell.text, byteOffset: x)
            if method == "GetLink" {
                let link = currentCell.links.first { $0.start <= pos && pos < $0.start + $0.length }
                return [link?.target ?? "", link?.internalLink ?? false]
            }
            let run = currentCell.runs.first { $0.start <= pos && pos < $0.start + $0.length }
            if method == "GetSpanStyle" {
                return Int(run?.style ?? currentCell.style)
            } else {
                return run?.color ?? currentCell.color
            }

        case "IsFolded":
            return currentGrid?.folded ?? false

        case "SetFolded":
            if currentGrid != nil {
                mutateDocument(d) { doc in
                    doc.doc.root.modifyCell(at: currentPath) { $0.grid?.folded = flag }
                }
            }
            return nil

        case "IsTag":
            return d.doc.tagColors(for: currentCell.text) != nil

        case "GetLastEdit", "LastEdit":
            return currentCell.edited

        case "IsModified":
            return d.dirty

        case "FindExact":
            var matchedPath: CellPath? = nil
            currentCell.walk(prefix: currentPath) { child, p in
                if matchedPath == nil && displayText(of: child, at: p) == str {
                    matchedPath = p
                }
            }
            if let matchedPath {
                currentPath = matchedPath
                return true
            }
            return false

        case "FindText":
            let ignoreCase = boolArg(args, 1)
            let needle = ignoreCase ? str.lowercased() : str
            var matches: [[Int]] = []
            currentCell.walk(prefix: currentPath) { child, p in
                let hay = ignoreCase ? displayText(of: child, at: p).lowercased() : displayText(of: child, at: p)
                if needle.isEmpty || hay.range(of: needle, options: .literal) != nil {
                    matches.append(p)
                }
            }
            return matches

        case "HasImage":
            return currentCell.image >= 0

        case "RemoveImage":
            mutateDocument(d) { doc in
                doc.doc.root.modifyCell(at: currentPath) { $0.image = -1 }
            }
            return nil

        case "SetImage":
            let imgURL = resolveFilePath(str)
            guard let bytes = try? Data(contentsOf: imgURL),
                  let pic = try? workbench.makePicture(fromImageData: bytes) else {
                return false
            }
            let targetPath = currentPath
            var storedPic: TreeSheetsCore.Picture? = nil
            mutateDocument(d) { doc in
                let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: pic)
                storedPic = doc.doc.images[idx]
                doc.doc.root.modifyCell(at: targetPath) { $0.image = idx }
            }
            if let storedPic {
                d.recordLastPicture(storedPic)
                workbench.lastPicture = storedPic
            }
            return true

        case "SetImageDisplayScale", "SetImageScale":
            if currentCell.image >= 0, currentCell.image < d.doc.images.count, x > 0, x != 100 {
                let targetPath = currentPath
                let pct = Double(x)
                mutateDocument(d) { doc in
                    let pic = doc.doc.images[currentCell.image]
                    let depth = targetPath.count
                    let viewDepth = doc.doc.view.count
                    let maxScale = TreeSheetsPictures.maximumPictureScale(pic, pathDepth: depth, viewDepth: viewDepth)
                    let curScale = TreeSheetsPictures.pictureViewScale(pic, pathDepth: depth, viewDepth: viewDepth)
                    let nextScale = max(1.0 / 16.0, min(maxScale, curScale * 100.0 / pct))
                    let resized = TreeSheetsPictures.resizePictureInView(pic, pathDepth: depth, viewDepth: viewDepth, next: nextScale)
                    let idx = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: resized)
                    doc.doc.root.modifyCell(at: targetPath) { $0.image = idx }
                }
            }
            return nil

        case "GetFileName":
            return d.fileURL?.path ?? ""

        case "GetOpenFileNames":
            return workbench.documents.map { $0.fileURL?.path ?? "" }

        case "GetAutoExport":
            return [Int(d.doc.autoExport & 3), (d.doc.autoExport & 4) != 0]

        case "SetAutoExport":
            // `upstream/src/lobster_impl.cpp:511-514`: html must be 0, 1, or 2.
            guard (0...2).contains(x) else {
                throw TreeSheetsError.scriptError("ts.set_autoexport: html must be 0, 1 or 2, not \(x)")
            }
            let val = UInt8(x & 3) | (boolArg(args, 1) ? 4 : 0)
            d.setAutoExport(val)
            return nil

        case "SetPassword":
            let pw = stringArg(args, 0) ?? ""
            try workbench.setDocumentPassword(pw, for: d)
            return true

        case "NewDocument":
            let maxNewGridCells: Int64 = 256 * 256
            let cols = max(1, x)
            let rows = max(1, y)
            guard Int64(cols) <= maxNewGridCells && Int64(rows) <= maxNewGridCells && Int64(cols) * Int64(rows) <= maxNewGridCells else {
                throw TreeSheetsError.scriptError("ts.new_document: a \(x) x \(y) grid is invalid, cols and rows must be at least 1 and cols * rows at most \(maxNewGridCells)")
            }
            drawnState = nil
            let newDoc = SheetDocument(
                doc: Sheet.makeEmpty(cols: cols, rows: rows, defaultWidth: workbench.settings.defaultColumnWidth),
                name: ""
            )
            workbench.addDocument(newDoc, insertFirst: true, activate: true)
            currentPath = []
            cursorDocumentID = newDoc.id
            return nil

        case "LoadDocument":
            guard let rawFile = stringArg(args, 0), !rawFile.isEmpty else { return false }
            let fileURL = resolveFilePath(rawFile)
            let explicitPW: String? = (args.count >= 2) ? stringArg(args, 1) : nil
            do {
                guard let opened = try workbench.openDocument(
                    at: fileURL,
                    password: explicitPW,
                    allowPasswordPrompt: !workbench.launchConfig.headless && explicitPW == nil
                ) else {
                    return false
                }
                drawnState = nil
                currentPath = []
                cursorDocumentID = opened.id
                // `upstream/src/lobster_impl.cpp:462-463`: match canonical resolved paths so macOS `/tmp` vs `/private/tmp` symlinks succeed.
                let openedCanonical = opened.fileURL?.resolvingSymlinksInPath().standardizedFileURL.path
                let targetCanonical = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
                return openedCanonical == targetCanonical
            } catch {
                return false
            }

        case "SaveDocument", "SaveDocumentAs":
            commitPendingSnapshot(for: d)
            if method == "SaveDocumentAs" {
                guard let rawTarget = stringArg(args, 0), !rawTarget.isEmpty else { return false }
                let destURL = resolveFilePath(rawTarget, defaultExtension: "cts")
                return workbench.saveDocument(d, saveAs: false, explicitURL: destURL)
            } else {
                return workbench.saveDocument(d, saveAs: flag)
            }

        case "Undo", "Redo":
            commitPendingSnapshot(for: d)
            let isUndo = (method == "Undo")
            guard isUndo ? d.canUndo : d.canRedo else { return false }
            drawnState = nil
            if isUndo { d.undo() } else { d.redo() }
            currentPath = []
            rollbackSnapshots.removeValue(forKey: d.id)
            return true

        case "CopyCurrent":
            let colW = (parentGrid != nil && currentCol < parentGrid!.widths.count) ? parentGrid!.widths[currentCol] : 0
            scriptClipboard = (cell: currentCell, width: colW, images: d.doc.images)
            return nil

        case "PasteIntoCurrent":
            guard let clip = scriptClipboard, parentGrid != nil else { return false }
            var sourceCopy = clip.cell
            var slot = d.doc.selectionFor(path: currentPath)
            try mutateGrid(d) { doc, tracker in
                func remapImages(_ cell: inout Cell) {
                    if cell.image >= 0 && cell.image < clip.images.count {
                        cell.image = TreeSheetsPictures.pictureIndex(in: &doc.doc, picture: clip.images[cell.image])
                    }
                    if cell.grid != nil {
                        for idx in cell.grid!.cells.indices {
                            remapImages(&cell.grid!.cells[idx])
                        }
                    }
                }
                remapImages(&sourceCopy)
                _ = try TreeSheetsGrids.pasteCell(
                    in: &doc.doc,
                    source: sourceCopy,
                    selection: &slot,
                    width: clip.width,
                    tracker: &tracker
                )
            }
            if let updatedParentGrid = d.doc.cell(at: slot.grid)?.grid {
                currentPath = slot.grid + [slot.y * updatedParentGrid.cols + slot.x]
            }
            return true

        case "GetSubtreeText":
            let evalResults = d.evaluatedFormulas(variables: workbench.variables(for: d))
            return TreeSheetsExchange.subtreeText(currentCell, format: x, path: currentPath, evaluated: evalResults)

        case "Evaluate":
            var value = ""
            let targetPath = currentPath
            mutateGrid(d) { doc, _ in
                let currentVars = workbench.variables(for: doc)
                let evalResult = TreeSheetsProgram.evaluate(in: &doc.doc, previous: currentVars, rootPath: targetPath)
                if let resCell = evalResult.result {
                    value = TreeSheetsExchange.subtreeText(resCell, format: x)
                }
            }
            return value

        case "GridNumbers":
            return d.gridNumbers(at: currentPath, variables: workbench.variables(for: d))

        case "SetStatusMessage":
            workbench.statusMessage = str
            return nil

        case "ScreenRect", "ExportImage":
            drawnState = nil
            guard Self.isCellDrawn(path: currentPath, in: d.doc) else {
                return (method == "ScreenRect") ? [[0, 0], [0, 0]] : false
            }
            if method == "ScreenRect" {
                return computeScreenRect(for: currentPath, in: d)
            }
            let evalResults = d.evaluatedFormulas(variables: workbench.variables(for: d))
            let layoutRoot = TreeSheetsLayout.layout(
                sheet: d.doc,
                options: workbench.settings.viewOptions,
                filter: d.filtered,
                formulaResults: evalResults
            )
            let box = TreeSheetsLayout.box(for: currentPath, in: layoutRoot)
            guard let box else {
                return false
            }
            let outURL = resolveFilePath(str, defaultExtension: "png")
            do {
                let crop: CellPath? = (box.path == layoutRoot.path) ? nil : currentPath
                let imgData = try workbench.renderExportImageData(
                    for: d,
                    destinationURL: outURL,
                    scale: 2.0,
                    cropPath: crop
                )
                try WorkbenchState.writeDataAtomically(imgData, to: outURL)
                return true
            } catch {
                return false
            }

        default:
            throw TreeSheetsError.scriptError("Unknown script method \(method)")
        }
    }

    /// Computes exact screen-space `[[x, y], [w, h]]` for `path` in top-left macOS screen coordinates
    /// (`upstream/src/treesheets_impl.h:666-678`):
    /// - Uses the live `MetalCanvasView` + `controller.presentedCamera` (`zoom`, scroll, centering, overscroll)
    ///   and converts via `topLeftScreenRect(forDocumentRect:)` when a live canvas is attached.
    /// - Falls back deterministically in headless mode using `layoutRoot` + `viewOptions.centered` +
    ///   `viewOptions.scaled` + `(0, 0)` scroll.
    private func computeScreenRect(for path: CellPath, in d: SheetDocument) -> [[Int]] {
        guard Self.isCellDrawn(path: path, in: d.doc) else {
            return [[0, 0], [0, 0]]
        }

        if let canvas = WorkbenchFocusHelper.activeMetalCanvas(in: workbench.mainWindow, activeDocumentID: d.id),
           canvas.document.id == d.id {
            canvas.controller.refreshViewportForScriptQuery(viewOptions: workbench.settings.viewOptions)
            let liveLayout = canvas.controller.currentLayout()
            guard let liveBox = TreeSheetsLayout.box(for: path, in: liveLayout) else {
                return [[0, 0], [0, 0]]
            }
            let screenRect = canvas.topLeftScreenRect(forDocumentRect: liveBox.frame)
            return [
                [Int(screenRect.origin.x.rounded()), Int(screenRect.origin.y.rounded())],
                [Int(screenRect.width.rounded()), Int(screenRect.height.rounded())]
            ]
        }

        let evalResults = d.evaluatedFormulas(variables: workbench.variables(for: d))
        let layoutRoot = TreeSheetsLayout.layout(
            sheet: d.doc,
            options: workbench.settings.viewOptions,
            filter: d.filtered,
            formulaResults: evalResults
        )
        guard let box = TreeSheetsLayout.box(for: path, in: layoutRoot) else {
            return [[0, 0], [0, 0]]
        }

        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let docW = max(1.0, Double(docSize.width))
        let docH = max(1.0, Double(docSize.height))
        let fallbackViewportSize: CGSize = {
            if let win = workbench.mainWindow, win.contentLayoutRect.width > 0, win.contentLayoutRect.height > 0 {
                return win.contentLayoutRect.size
            }
            return CGSize(width: 1280, height: 820)
        }()
        let vpW = max(1.0, Double(fallbackViewportSize.width))
        let vpH = max(1.0, Double(fallbackViewportSize.height))
        let opts = workbench.settings.viewOptions
        let zoom = opts.scaled ? max(0.05, min(64.0, min(vpW / docW, vpH / docH))) : 1.0
        let baseOriginX = opts.centered ? max(0.0, floor((vpW - docW * zoom) * 0.5)) : 0.0
        let baseOriginY = opts.centered ? max(0.0, floor((vpH - docH * zoom) * 0.5)) : 0.0
        let cam = CanvasCamera(panX: baseOriginX, panY: baseOriginY, zoom: zoom)
        let topLeftViewRect = cam.documentToScreen(box.frame)

        let originX: Double
        let originY: Double
        if let win = workbench.mainWindow {
            let contentRect = win.contentLayoutRect
            let localAppKitRect = NSRect(
                x: topLeftViewRect.origin.x,
                y: contentRect.height - topLeftViewRect.origin.y - topLeftViewRect.height,
                width: topLeftViewRect.width,
                height: topLeftViewRect.height
            )
            let cocoaScreenRect = win.convertToScreen(localAppKitRect)
            originX = Double(cocoaScreenRect.minX)
            if let primaryMaxY = NSScreen.screens.first?.frame.maxY ?? win.screen?.frame.maxY {
                originY = Double(primaryMaxY - cocoaScreenRect.maxY)
            } else {
                originY = Double(topLeftViewRect.origin.y)
            }
        } else {
            originX = Double(topLeftViewRect.origin.x)
            originY = Double(topLeftViewRect.origin.y)
        }
        return [
            [Int(originX.rounded()), Int(originY.rounded())],
            [Int(topLeftViewRect.width.rounded()), Int(topLeftViewRect.height.rounded())]
        ]
    }
}

// MARK: - Agent Unix Domain Socket Server (`/tmp/TreeSheets-agent-<username>-<pid>.sock`)

@MainActor
final class AgentSocketServer {
    private unowned let workbench: WorkbenchState
    private(set) var socketPath: String? = nil
    private(set) var tokenPath: String? = nil
    private var authToken: String = ""
    private var listenFD: Int32 = -1
    private var acceptSource: DispatchSourceRead? = nil
    private let socketQueue = DispatchQueue(label: "org.treesheets.swift.agent-socket", qos: .userInitiated)
    private var clientSources: [Int32: DispatchSourceRead] = [:]
    private var activeClientRequests: Int = 0
    private var closeAfterReplyRequested: Bool = false

    func requestCloseAfterReply() {
        if activeClientRequests > 0 {
            closeAfterReplyRequested = true
        } else {
            stop()
            workbench.agentServerRunning = false
        }
    }

    func finishDeferredCloseIfRequested() {
        guard closeAfterReplyRequested && activeClientRequests == 0 else { return }
        closeAfterReplyRequested = false
        stop()
        workbench.agentServerRunning = false
    }

    init(workbench: WorkbenchState) {
        self.workbench = workbench
    }

    func start(endpointMarker: URL? = nil) throws {
        if listenFD >= 0 {
            if let endpointMarker, let existingSock = socketPath {
                try? WorkbenchState.writeDataAtomically(Data(existingSock.utf8), to: endpointMarker)
            }
            return
        }

        let username = NSUserName()
        let pid = ProcessInfo.processInfo.processIdentifier
        let endpoint = "/tmp/TreeSheets-agent-\(username)-\(pid).sock"
        let tokFile = endpoint + ".token"

        // Clean up any stale socket at this exact PID path
        unlink(endpoint)
        unlink(tokFile)

        var randomBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes)
        let token = randomBytes.map { String(format: "%02x", $0) }.joined()

        // `upstream/src/agent_server.h:213-220`: write `.sock.token` with strict `0600` permissions BEFORE
        // binding/listening on `.sock` so any client observing the socket can immediately read its token.
        let tokenFD = open(tokFile, O_WRONLY | O_CREAT | O_EXCL, mode_t(0o600))
        guard tokenFD >= 0 else {
            let err = errno
            throw TreeSheetsError.scriptError("Failed to create token file \(tokFile) (errno \(err)).")
        }
        let tokenBytes = Array(token.utf8)
        var tokenWritten = 0
        var writeErrno: Int32 = 0
        tokenBytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while tokenWritten < tokenBytes.count {
                let n = Darwin.write(tokenFD, base.advanced(by: tokenWritten), tokenBytes.count - tokenWritten)
                if n > 0 {
                    tokenWritten += n
                } else if errno == EINTR {
                    continue
                } else {
                    writeErrno = errno
                    break
                }
            }
        }
        _ = fchmod(tokenFD, mode_t(0o600))
        close(tokenFD)
        guard tokenWritten == tokenBytes.count else {
            unlink(tokFile)
            throw TreeSheetsError.scriptError("Failed to write token file \(tokFile) (errno \(writeErrno)).")
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            unlink(tokFile)
            throw TreeSheetsError.scriptError("Failed to create AF_UNIX socket (errno \(errno)).")
        }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(endpoint.utf8CString)
        let maxSunLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathUTF8.count <= maxSunLen else {
            close(fd)
            unlink(tokFile)
            throw TreeSheetsError.scriptError("Agent socket path exceeds sun_path capacity.")
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxSunLen) { dst in
                for (idx, ch) in pathUTF8.enumerated() {
                    dst[idx] = ch
                }
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            unlink(tokFile)
            throw TreeSheetsError.scriptError("Failed to bind agent socket at \(endpoint) (errno \(err)).")
        }

        _ = chmod(endpoint, mode_t(0o600))
        // `upstream/src/agent_server.h:253`: listen with SOMAXCONN backlog.
        guard listen(fd, SOMAXCONN) == 0 else {
            let err = errno
            close(fd)
            unlink(endpoint)
            unlink(tokFile)
            throw TreeSheetsError.scriptError("Failed to listen on agent socket (errno \(err)).")
        }

        self.listenFD = fd
        self.socketPath = endpoint
        self.tokenPath = tokFile
        self.authToken = token

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: socketQueue)
        let expectedToken = token
        let serverRef = self
        source.setEventHandler {
            while true {
                var clientAddr = sockaddr_un()
                var clientLen = socklen_t(MemoryLayout<sockaddr_un>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        accept(fd, saPtr, &clientLen)
                    }
                }
                if clientFD < 0 { break }
                var noSigPipe: Int32 = 1
                _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                var sendBufSize: Int32 = 262_144
                _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDBUF, &sendBufSize, socklen_t(MemoryLayout<Int32>.size))
                let cFlags = fcntl(clientFD, F_GETFL, 0)
                if cFlags >= 0 {
                    _ = fcntl(clientFD, F_SETFL, cFlags | O_NONBLOCK)
                }
                Self.attachClientReader(
                    clientFD: clientFD,
                    expectedToken: expectedToken,
                    queue: serverRef.socketQueue,
                    server: serverRef
                )
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        self.acceptSource = source
        source.resume()

        // Write endpoint marker ONLY AFTER the fresh 32-hex `.token` (`0600`), `bind`, `listen`,
        // and accept dispatch source are all live so observing the marker strictly guarantees readiness.
        if let endpointMarker {
            try? WorkbenchState.writeDataAtomically(Data(endpoint.utf8), to: endpointMarker)
        }
    }

    func stop() {
        let sock = socketPath
        let tok = tokenPath
        socketPath = nil
        tokenPath = nil
        authToken = ""

        if let src = acceptSource {
            acceptSource = nil
            src.cancel()
        } else if listenFD >= 0 {
            close(listenFD)
        }
        listenFD = -1

        for (_, cSrc) in clientSources {
            cSrc.cancel()
        }
        clientSources.removeAll()

        if let tok { unlink(tok) }
        if let sock { unlink(sock) }
    }

    private final class OnceFDCloser: @unchecked Sendable {
        private let lock = NSLock()
        private var closed = false
        private let fd: Int32

        init(fd: Int32) {
            self.fd = fd
        }

        func closeIfNeeded() {
            lock.lock()
            defer { lock.unlock() }
            if !closed {
                closed = true
                Darwin.close(fd)
            }
        }
    }

    nonisolated private static func attachClientReader(
        clientFD: Int32,
        expectedToken: String,
        queue: DispatchQueue,
        server: AgentSocketServer
    ) {
        var buffer = Data()
        let readSource = DispatchSource.makeReadSource(fileDescriptor: clientFD, queue: queue)
        let (lineStream, lineContinuation) = AsyncStream<Data>.makeStream()
        let closer = OnceFDCloser(fd: clientFD)

        Task { @MainActor in
            server.clientSources[clientFD] = readSource
        }

        Task {
            for await lineData in lineStream {
                let responseData = await server.processClientLine(lineData, expectedToken: expectedToken)
                Self.writeAll(fd: clientFD, data: responseData)
                await server.finishDeferredCloseIfRequested()
            }
            closer.closeIfNeeded()
            _ = await MainActor.run {
                server.clientSources.removeValue(forKey: clientFD)
            }
        }

        readSource.setEventHandler {
            var temp = [UInt8](repeating: 0, count: 16384)
            while true {
                let n = Darwin.read(clientFD, &temp, temp.count)
                if n > 0 {
                    buffer.append(temp, count: n)
                    if buffer.count > 4 * 1024 * 1024 {
                        lineContinuation.finish()
                        readSource.cancel()
                        return
                    }
                    while let nl = buffer.firstIndex(of: 0x0a) {
                        let lineData = Data(buffer[buffer.startIndex..<nl])
                        buffer.removeSubrange(buffer.startIndex...nl)
                        if !lineData.isEmpty {
                            lineContinuation.yield(lineData)
                        }
                    }
                } else if n == 0 {
                    lineContinuation.finish()
                    readSource.cancel()
                    return
                } else {
                    if errno == EAGAIN || errno == EWOULDBLOCK {
                        break
                    }
                    lineContinuation.finish()
                    readSource.cancel()
                    return
                }
            }
        }

        readSource.setCancelHandler {
            lineContinuation.finish()
        }
        readSource.resume()
    }

    nonisolated private static func writeAll(fd: Int32, data: Data) {
        var framed = data
        framed.append(0x0a)
        framed.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < framed.count {
                let chunkLen = min(4096, framed.count - sent)
                let written = Darwin.write(fd, base.advanced(by: sent), chunkLen)
                if written > 0 {
                    sent += written
                } else if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR || errno == ENOBUFS) {
                    usleep(1000)
                } else {
                    break
                }
            }
        }
    }

    // MARK: - Agent JSON Command Execution & State Inspection

    func processClientLine(_ lineData: Data, expectedToken: String) async -> Data {
        activeClientRequests += 1
        defer { activeClientRequests = max(0, activeClientRequests - 1) }

        var replyID = ""
        var preserveAgentResult = false
        do {
            guard let req = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any] else {
                // `upstream/src/agent_server.h:330`
                throw TreeSheetsError.scriptError("malformed request")
            }
            if let rawID = req["id"] {
                replyID = "\(rawID)"
            }
            let providedToken = (req["token"] as? String) ?? ""
            guard providedToken == expectedToken else {
                throw TreeSheetsError.scriptError("bad token")
            }

            let cmd = (req["cmd"] as? String) ?? ""
            let resultValue: Any

            switch cmd {
            case "ping":
                resultValue = "pong"

            case "eval":
                // `upstream/src/agent_server.h:340-353`
                guard workbench.activeDocument != nil else {
                    throw TreeSheetsError.scriptError("no document open")
                }
                let code = (req["code"] as? String) ?? ""
                let hasFile = (req["file"] as? String) != nil
                guard !code.isEmpty || hasFile else {
                    throw TreeSheetsError.scriptError("eval needs 'code' or 'file'")
                }
                let rawFile = (req["file"] as? String) ?? "agent"
                let resolvedFile: String
                if code.isEmpty,
                   !FileManager.default.fileExists(atPath: rawFile),
                   let bundledURL = AppResources.bundledScriptURL(named: rawFile) {
                    resolvedFile = bundledURL.path
                } else {
                    resolvedFile = rawFile
                }
                preserveAgentResult = true
                resultValue = try await workbench.lobsterEngine.runScript(file: resolvedFile, code: code)
                _ = workbench.lobsterEngine.takeLastAgentResult()

            case "command":
                let name = (req["name"] as? String) ?? ""
                let args = (req["args"] as? [String: Any]) ?? [:]
                resultValue = try await executeAutomationCommand(name: name, args: args)

            default:
                // `upstream/src/agent_server.h:355`
                throw TreeSheetsError.scriptError("unknown cmd")
            }

            let okPayload: [String: Any] = [
                "id": replyID,
                "ok": true,
                "error": "",
                "result": resultValue
            ]
            return (try? JSONSerialization.data(withJSONObject: okPayload)) ?? Data("{\"ok\":false}".utf8)
        } catch {
            // `upstream/src/agent_server.h:350-352`: preserve `ts.agent_result()` even when `eval` fails.
            let partialResult = preserveAgentResult ? workbench.lobsterEngine.takeLastAgentResult() : ""
            let errPayload: [String: Any] = [
                "id": replyID,
                "ok": false,
                "error": error.localizedDescription,
                "result": partialResult
            ]
            return (try? JSONSerialization.data(withJSONObject: errPayload)) ?? Data("{\"ok\":false}".utf8)
        }
    }

    private static func parseCellPath(_ raw: Any?) -> CellPath? {
        guard let raw else { return nil }
        if let arr = raw as? [Any] {
            let ints = arr.compactMap { ($0 as? NSNumber)?.intValue }
            return ints.count == arr.count ? ints : nil
        }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return [] }
            let parts = trimmed.split(separator: ".")
            let ints = parts.compactMap { Int($0) }
            return ints.count == parts.count ? ints : nil
        }
        return nil
    }

    private func executeAutomationCommand(name: String, args: [String: Any]) async throws -> [String: Any] {
        var inspectedPath = Self.parseCellPath(args["path"])

        switch name {
        case "getState", "inspect":
            break

        case "queueFileDialog", "setScriptFileName":
            if (args["clear"] as? Bool) == true {
                workbench.lobsterEngine.clearQueuedUserFileNames()
            }
            if let path = args["path"] as? String {
                workbench.lobsterEngine.queueUserFileName(path)
            }
            if let paths = args["paths"] as? [String] {
                for p in paths {
                    workbench.lobsterEngine.queueUserFileName(p)
                }
            }

        case "queueRecoveryChoice":
            if (args["clear"] as? Bool) == true {
                workbench.clearQueuedRecoveryChoices()
            }
            if let choice = args["choice"] as? String {
                workbench.queueRecoveryChoice(choice)
            }
            if let choices = args["choices"] as? [String] {
                for c in choices {
                    workbench.queueRecoveryChoice(c)
                }
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["queuedRecoveryChoices"] = workbench.queuedRecoveryChoices
            return state

        case "queueFileDropCTSChoice":
            if (args["clear"] as? Bool) == true {
                workbench.clearQueuedFileDropCTSChoices()
            }
            func enqueueChoice(_ raw: String) {
                switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "open", "openfile", "0":
                    workbench.queueFileDropCTSChoice(.openFile)
                case "paste", "pastepath", "1":
                    workbench.queueFileDropCTSChoice(.pastePath)
                case "cancel", "2":
                    workbench.queueFileDropCTSChoice(.cancel)
                default:
                    break
                }
            }
            if let choice = args["choice"] as? String {
                enqueueChoice(choice)
            }
            if let choices = args["choices"] as? [String] {
                for c in choices {
                    enqueueChoice(c)
                }
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["queuedFileDropCTSChoices"] = workbench.queuedFileDropCTSChoices.map(\.rawValue)
            return state

        case "queueExternalConflictChoice":
            if (args["clear"] as? Bool) == true {
                workbench.clearQueuedExternalConflictChoices()
            }
            if let reload = args["reload"] as? Bool {
                workbench.queueExternalConflictChoice(reload: reload)
            } else if let choice = (args["choice"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                workbench.queueExternalConflictChoice(reload: choice == "yes" || choice == "reload" || choice == "true")
            }
            if let choices = args["choices"] as? [Bool] {
                for c in choices {
                    workbench.queueExternalConflictChoice(reload: c)
                }
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["queuedExternalConflictChoices"] = workbench.queuedExternalConflictChoices
            return state

        case "dropFiles":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let rawPaths = (args["paths"] as? [String]) ?? []
            let urls = rawPaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
            inspectedPath = nil
            workbench.handleDroppedFiles(urls, on: doc)

        case "setDocsDirectoryOverride":
            if let dirPath = args["path"] as? String, !dirPath.isEmpty {
                workbench.docsDirectoryOverride = URL(fileURLWithPath: dirPath, isDirectory: true).standardizedFileURL
            } else {
                workbench.docsDirectoryOverride = nil
            }
            inspectedPath = nil

        case "dumpBuiltins":
            let outURL = (args["path"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            let dumped = try LobsterScriptEngine.dumpBuiltinDoc(to: outURL)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["dumpedBuiltinCount"] = LobsterScriptEngine.treesheetsBuiltinDocs.count
            state["dumpedBuiltinPath"] = dumped.url.path
            return state

        case "runBundledScript":
            guard let scriptName = (args["name"] as? String), !scriptName.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing bundled script name.")
            }
            guard let scriptURL = AppResources.bundledScriptURL(named: scriptName) else {
                throw TreeSheetsError.scriptError("Bundled script not found: \(scriptName)")
            }
            if let dialogPath = args["dialogPath"] as? String {
                workbench.lobsterEngine.queueUserFileName(dialogPath)
            }
            let scriptCode = try String(contentsOf: scriptURL, encoding: .utf8)
            let scriptRes = try await workbench.lobsterEngine.runScript(file: scriptURL.path, code: scriptCode)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["scriptResult"] = scriptRes
            return state

        case "newDocument":
            let cols = (args["cols"] as? NSNumber)?.intValue ?? 10
            let rows = (args["rows"] as? NSNumber)?.intValue ?? 10
            inspectedPath = nil
            _ = workbench.createNewDocument(cols: cols, rows: rows)

        case "checkMaintenance":
            let forceInactive = args["forceInactive"] as? Bool
            workbench.handlePeriodicMaintenance(forceInactive: forceInactive)

        case "checkAutoSaveRecovery":
            let forceInactive = (args["forceInactive"] as? Bool) ?? true
            let respectSetting = (args["respectSetting"] as? Bool) ?? false
            workbench.performAutoSaveRecoveryCheck(
                forceInactive: forceInactive,
                ignoreAutoSaveSetting: !respectSetting
            )

        case "checkAutoReload":
            workbench.performAutoReloadCheck()

        case "open", "openFile":
            guard let filePath = args["path"] as? String, !filePath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing file path.")
            }
            inspectedPath = nil
            let pw = args["password"] as? String
            let asTemplate = (args["asTemplate"] as? Bool) ?? false
            let allowPrompt = (args["allowPasswordPrompt"] as? Bool) ?? true
            let openedDoc = try workbench.openDocument(
                at: URL(fileURLWithPath: filePath),
                password: pw,
                asTemplate: asTemplate,
                allowPasswordPrompt: allowPrompt
            )
            var state = buildStateInspection(inspectedPath: nil)
            state["opened"] = (openedDoc != nil)
            state["openedDocumentID"] = openedDoc?.id ?? NSNull()
            return state

        case "openExample":
            guard let exName = args["name"] as? String, !exName.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing example name.")
            }
            _ = try workbench.openExample(named: exName)

        case "openExamples":
            if let names = args["names"] as? [String] {
                _ = try workbench.openExamples(named: names)
            } else if let paths = args["paths"] as? [String] {
                let urls = paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
                _ = try workbench.openExamples(at: urls)
            } else {
                throw TreeSheetsError.invalidDimensions("Missing example names or paths.")
            }

        case "save", "saveFile":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let explicitURL = (args["path"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            let isSaveAs = (args["saveAs"] as? Bool) ?? false
            if explicitURL != nil { inspectedPath = nil }
            guard workbench.saveDocument(doc, saveAs: isSaveAs, explicitURL: explicitURL) else {
                throw TreeSheetsError.corruptedFile("Save failed.")
            }

        case "zoom":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let dir = (args["dir"] as? NSNumber)?.intValue ?? (args["levels"] as? NSNumber)?.intValue ?? 1
            let fromRoot = (args["fromRoot"] as? Bool) ?? false
            _ = doc.zoom(dir, fromRoot: fromRoot)
            workbench.bumpRevision(persistSession: true)

        case "select", "selectCell":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if (args["clear"] as? Bool) == true {
                doc.choose(nil)
            } else if let path = inspectedPath, !path.isEmpty {
                doc.reveal(path)
            } else {
                let gridPath = Self.parseCellPath(args["grid"]) ?? []
                let x = (args["x"] as? NSNumber)?.intValue ?? 0
                let y = (args["y"] as? NSNumber)?.intValue ?? 0
                let w = (args["w"] as? NSNumber)?.intValue ?? 1
                let h = (args["h"] as? NSNumber)?.intValue ?? 1
                doc.choose(GridSelection(grid: gridPath, x: x, y: y, w: w, h: h))
            }
            workbench.bumpRevision()

        case "editText", "setCellText":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let path = inspectedPath, !path.isEmpty {
                doc.reveal(path)
            }
            let newText = (args["text"] as? String) ?? ""
            let keepEditing = (args["keepEditing"] as? Bool) ?? false
            let cancel = (args["cancel"] as? Bool) ?? false
            if doc.editing == nil {
                doc.begin(.end)
            }
            doc.edit(newText)
            if !keepEditing {
                doc.finish(cancel: cancel)
                workbench.syncLinkedViews(from: doc)
            }
            workbench.bumpRevision()

        case "find":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let term = (args["term"] as? String) ?? workbench.settings.viewOptions.search
            workbench.updateSearch(term)
            let caseSensitive = (args["caseSensitive"] as? Bool) ?? workbench.settings.viewOptions.caseSensitive
            let restrictToView = (args["restrictToView"] as? Bool) ?? workbench.settings.restrictSearchToView
            let reverse = (args["reverse"] as? Bool) ?? false
            let matched = doc.findNext(
                term: term,
                caseSensitive: caseSensitive,
                restrictToView: restrictToView,
                reverse: reverse,
                viewOptions: workbench.settings.viewOptions,
                variables: workbench.variables(for: doc)
            )
            if (args["clearHighlight"] as? Bool) == true {
                workbench.clearSearch()
            }
            inspectedPath = matched ?? doc.onePath
            workbench.bumpRevision()

        case "replace":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let term = (args["term"] as? String) ?? workbench.settings.viewOptions.search
            let replacement = (args["replacement"] as? String) ?? workbench.replaceText
            let modeRaw = (args["mode"] as? String) ?? "REPLACEALL"
            let mode = ReplaceMode(rawValue: modeRaw) ?? .all
            _ = doc.replace(
                mode: mode,
                term: term,
                replacement: replacement,
                caseSensitive: (args["caseSensitive"] as? Bool) ?? workbench.settings.viewOptions.caseSensitive,
                restrictToView: (args["restrictToView"] as? Bool) ?? workbench.settings.restrictSearchToView,
                viewOptions: workbench.settings.viewOptions,
                variables: workbench.variables(for: doc)
            )
            workbench.bumpRevision()

        case "resizePhotoInView":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let path = inspectedPath, !path.isEmpty {
                doc.choose(doc.doc.selectionFor(path: path))
            }
            guard let targetWidth = (args["width"] as? NSNumber)?.doubleValue, targetWidth > 0 else {
                throw TreeSheetsError.invalidDimensions("Missing target width.")
            }
            doc.resizePictureInView(toPixelWidth: targetWidth)
            workbench.bumpRevision()

        case "exportSVG", "exportPNG", "exportPDF", "exportHTML", "exportFile", "exportDocument":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            guard let outPath = args["path"] as? String, !outPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing export destination path.")
            }
            inspectedPath = nil
            let cmdID: String
            if name == "exportSVG" {
                cmdID = "EXPSVG"
            } else if name == "exportPNG" {
                cmdID = "EXPIMAGE"
            } else if name == "exportPDF" {
                cmdID = "EXPPDF"
            } else if name == "exportFile" || name == "exportDocument" {
                cmdID = (args["format"] as? String) ?? (args["commandID"] as? String) ?? "EXPHTMLTE"
            } else {
                cmdID = (args["mode"] as? String) ?? "EXPHTMLTE"
            }
            let writtenURL = try workbench.exportDocument(doc, commandID: cmdID, destinationURL: URL(fileURLWithPath: outPath))
            var state = buildStateInspection(inspectedPath: nil)
            state["exportedPath"] = writtenURL?.path ?? NSNull()
            return state

        case "cancelExport":
            workbench.cancelPendingExport()

        case "cancelOpen":
            workbench.cancelPendingOpen()

        case "setLanguage":
            let lang = (args["lang"] as? String) ?? ""
            workbench.runCommand("lang:\(lang)")

        case "SETLANG":
            if let lang = args["lang"] as? String {
                workbench.runCommand("lang:\(lang)")
            } else {
                workbench.runCommand("SETLANG")
            }

        case "submitLanguage":
            let lang = (args["lang"] as? String) ?? ""
            workbench.activeDialog = nil
            workbench.runCommand("lang:\(lang)")

        case "TAGSET":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let tag = args["tag"] as? String {
                try workbench.applyTagToSelection(tag, in: doc)
                workbench.syncLinkedViews(from: doc)
                workbench.bumpRevision()
            } else if let idx = (args["index"] as? NSNumber)?.intValue {
                workbench.runCommand("TAGSET:\(idx)")
            } else {
                workbench.runCommand("TAGSET")
            }

        case "EXPSVG":
            if let outPath = args["path"] as? String, !outPath.isEmpty {
                guard let doc = workbench.activeDocument else {
                    throw TreeSheetsError.scriptError("No document open.")
                }
                inspectedPath = nil
                _ = try workbench.exportDocument(doc, commandID: "EXPSVG", destinationURL: URL(fileURLWithPath: outPath))
            } else {
                workbench.runCommand("EXPSVG")
            }

        case "NEW":
            inspectedPath = nil
            if (args["prompt"] as? Bool) == true {
                workbench.openGridSizePrompt(isSubgrid: false)
                workbench.bumpRevision()
            } else if args["rows"] != nil || args["columns"] != nil {
                var draft = GridSizePromptState()
                if let r = (args["rows"] as? NSNumber)?.intValue {
                    draft.updateRows("\(r)")
                } else if let rStr = args["rows"] as? String {
                    draft.updateRows(rStr)
                }
                if let c = (args["columns"] as? NSNumber)?.intValue {
                    draft.updateColumns("\(c)")
                } else if let cStr = args["columns"] as? String {
                    draft.updateColumns(cStr)
                }
                guard let dims = draft.parsedDimensions else {
                    throw TreeSheetsError.invalidDimensions("Invalid grid dimensions.")
                }
                workbench.createNewDocument(cols: dims.cols, rows: dims.rows)
            } else {
                workbench.runCommand("NEW")
            }

        case "openNewSheetDialog":
            let isSubgrid = (args["isSubgrid"] as? Bool) ?? false
            workbench.openGridSizePrompt(isSubgrid: isSubgrid)
            workbench.bumpRevision()

        case "editGridSizeDialog":
            if let r = (args["rows"] as? NSNumber)?.intValue {
                workbench.gridSizePromptDraft.updateRows("\(r)")
            } else if let rStr = args["rows"] as? String {
                workbench.gridSizePromptDraft.updateRows(rStr)
            }
            if let c = (args["columns"] as? NSNumber)?.intValue {
                workbench.gridSizePromptDraft.updateColumns("\(c)")
            } else if let cStr = args["columns"] as? String {
                workbench.gridSizePromptDraft.updateColumns(cStr)
            }
            workbench.bumpRevision()

        case "submitGridSizeDialog":
            inspectedPath = nil
            let isSubgrid: Bool
            if case .gridSizePrompt(let sub) = workbench.activeDialog {
                isSubgrid = sub
            } else {
                isSubgrid = (args["isSubgrid"] as? Bool) ?? false
            }
            try workbench.submitGridSizePrompt(isSubgrid: isSubgrid)

        case "cancelGridSizeDialog":
            let isSubgrid: Bool
            if case .gridSizePrompt(let sub) = workbench.activeDialog {
                isSubgrid = sub
            } else {
                isSubgrid = (args["isSubgrid"] as? Bool) ?? true
            }
            workbench.cancelGridSizePrompt(isSubgrid: isSubgrid)

        case "setFullScreen":
            let enabled = (args["enabled"] as? Bool) ?? true
            workbench.simulatedFullScreen = enabled
            workbench.bumpRevision()

        case "setDarkMode":
            if args["enabled"] is NSNull || args["enabled"] == nil {
                workbench.simulatedDarkMode = nil
            } else {
                workbench.simulatedDarkMode = (args["enabled"] as? Bool) ?? false
            }
            workbench.handleSystemAppearanceDidChange()

        case "insertImageFile":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let path = args["path"] as? String
            let fileURL = (path?.isEmpty == false) ? URL(fileURLWithPath: path!) : nil
            do {
                try workbench.insertImageFromFile(at: fileURL, into: doc)
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
            }
            workbench.syncLinkedViews(from: doc)
            workbench.bumpRevision()

        case "macOpenFiles":
            let rawPaths = (args["paths"] as? [String]) ?? []
            let urls = rawPaths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
            _ = workbench.handleExternalOpenURLs(urls)

        case "dockReopen":
            let hasVisible = (args["hasVisibleWindows"] as? Bool) ?? false
            _ = workbench.handleDockReopen(hasVisibleWindows: hasVisible)

        case "minimizeWindow":
            workbench.minimizeWindow()

        case "setPassword":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let pw = (args["password"] as? String) ?? ""
            try workbench.setDocumentPassword(pw, for: doc)
            workbench.bumpRevision()

        case "submitSetPasswordDialog":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let pw = (args["password"] as? String) ?? ""
            let confirm = (args["confirm"] as? String) ?? ""
            let err = workbench.applySetPasswordDialog(password: pw, confirm: confirm, for: doc)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["setPasswordError"] = err ?? NSNull()
            return state

        case "cancelSetPasswordDialog":
            workbench.cancelSetPasswordDialog()

        case "setDefaultFontSize":
            guard let raw = (args["size"] as? NSNumber)?.doubleValue, raw.isFinite else {
                throw TreeSheetsError.invalidDimensions("Missing numeric size.")
            }
            let minBase = Double(TreeSheetsConstants.minDefaultTextSize)
            let maxBase = Double(TreeSheetsConstants.maxDefaultTextSize)
            let clamped = max(minBase, min(maxBase, raw))
            workbench.settings.defaultBaseSize = clamped
            workbench.settings.viewOptions.baseSize = clamped
            workbench.savePreferences()
            workbench.bumpRevision()

        case "setDefaultColumnWidth":
            guard let w = (args["width"] as? NSNumber)?.intValue else {
                throw TreeSheetsError.invalidDimensions("Missing numeric width.")
            }
            workbench.setDefaultColumnWidth(w)

        case "cancelCustomizeShortcuts":
            workbench.cancelCustomizeShortcuts()

        case "addScript":
            var urls: [URL] = []
            if let path = args["path"] as? String, !path.isEmpty {
                urls.append(URL(fileURLWithPath: path))
            }
            if let paths = args["paths"] as? [String] {
                urls.append(contentsOf: paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) })
            }
            _ = workbench.addUserScripts(at: urls)
            workbench.bumpRevision()

        case "removeScript":
            if let path = args["path"] as? String, !path.isEmpty {
                _ = workbench.removeUserScript(at: path)
            } else if let last = workbench.settings.userScripts.last {
                _ = workbench.removeUserScript(at: last)
            }
            workbench.bumpRevision()

        case "getMenus":
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["menus"] = AppMenuController.inspectMenuHierarchy(for: workbench)
            return state

        case "getCanvasContextMenu", "invokeCanvasContextMenuItem":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let eventKind = (args["eventType"] as? String) ?? "rightMouseDown"
            let hasCmd = (args["command"] as? Bool) ?? ((args["tagPopup"] as? Bool) ?? false)
            let hasCtrl = (args["control"] as? Bool) ?? false
            var mods: NSEvent.ModifierFlags = []
            if hasCmd { mods.insert(.command) }
            if hasCtrl { mods.insert(.control) }
            let evType: NSEvent.EventType = (eventKind == "leftMouseDown") ? .leftMouseDown : .rightMouseDown

            let offWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            offWindow.isReleasedWhenClosed = false
            defer { offWindow.close() }

            let proxy = ClosureMetalCanvasDelegate(
                onActivate: { [weak workbench] activated in
                    if workbench?.activeDocument?.id != activated.id {
                        workbench?.activateDocument(activated, focusCanvas: false)
                    }
                },
                onMutate: { [weak workbench] mutated in
                    workbench?.syncLinkedViews(from: mutated)
                    workbench?.bumpRevision()
                },
                onCommand: { [weak workbench] targetDoc, cmdID, recursive in
                    if workbench?.activeDocument?.id != targetDoc.id {
                        workbench?.activateDocument(targetDoc, focusCanvas: false)
                    }
                    workbench?.runCommand(cmdID, recursive: recursive)
                },
                onContextMenu: { [weak workbench] targetDoc, tagPopup in
                    if workbench?.activeDocument?.id != targetDoc.id {
                        workbench?.activateDocument(targetDoc, focusCanvas: false)
                    }
                    return workbench?.makeCanvasContextMenu(tagPopup: tagPopup)
                }
            )
            let canvasView = MetalCanvasView(
                frame: NSRect(x: 0, y: 0, width: 900, height: 600),
                document: doc,
                configuration: workbench.canvasConfiguration(for: doc),
                delegate: proxy
            )
            offWindow.contentView = canvasView
            offWindow.layoutIfNeeded()
            canvasView.controller.stopCameraAnimationImmediately()

            let targetCellPath: CellPath
            if let rawClickPath = args["clickCellPath"] as? String, !rawClickPath.isEmpty {
                targetCellPath = rawClickPath.split(separator: ".").compactMap { Int($0) }
            } else if let onePath = doc.onePath {
                targetCellPath = onePath
            } else if let sel = doc.doc.selection, let g = doc.doc.cell(at: sel.grid)?.grid, sel.w > 0, sel.h > 0 {
                targetCellPath = sel.grid + [sel.y * g.cols + sel.x]
            } else {
                targetCellPath = [0]
            }

            let clickWinPt: NSPoint
            if (args["clickMargin"] as? Bool) == true {
                clickWinPt = canvasView.windowPoint(fromTopLeftViewPoint: CGPoint(x: 880, y: 580))
            } else if let box = TreeSheetsLayout.box(for: targetCellPath, in: canvasView.controller.currentLayout()) {
                clickWinPt = canvasView.windowPoint(forDocumentPoint: CGPoint(x: box.frame.midX, y: box.frame.midY))
            } else {
                clickWinPt = canvasView.windowPoint(fromTopLeftViewPoint: CGPoint(x: 40, y: 40))
            }

            guard let mouseEv = NSEvent.mouseEvent(
                with: evType,
                location: clickWinPt,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: offWindow.windowNumber,
                context: nil,
                eventNumber: 1,
                clickCount: 1,
                pressure: 1.0
            ), let builtMenu = canvasView.menu(for: mouseEv) else {
                throw TreeSheetsError.scriptError("Failed to construct context menu event.")
            }

            func serializeBuilt(_ m: NSMenu) -> [[String: Any]] {
                m.items.map { mi in
                    if mi.isSeparatorItem {
                        return ["id": "-", "separator": true]
                    }
                    let itemCmd = (mi.representedObject as? String) ?? ""
                    var entry: [String: Any] = [
                        "id": itemCmd,
                        "title": mi.title,
                        "enabled": mi.isEnabled,
                        "checked": mi.state == .on,
                        "mixed": mi.state == .mixed
                    ]
                    if let sub = mi.submenu {
                        entry["items"] = serializeBuilt(sub)
                    }
                    return entry
                }
            }

            func findMenuItem(id targetID: String, in m: NSMenu) -> NSMenuItem? {
                for mi in m.items where !mi.isSeparatorItem {
                    if (mi.representedObject as? String) == targetID {
                        return mi
                    }
                    if let sub = mi.submenu, let hit = findMenuItem(id: targetID, in: sub) {
                        return hit
                    }
                }
                return nil
            }

            if name == "invokeCanvasContextMenuItem" {
                guard let invokeID = args["itemId"] as? String, !invokeID.isEmpty else {
                    throw TreeSheetsError.invalidDimensions("Missing itemId.")
                }
                guard let targetItem = findMenuItem(id: invokeID, in: builtMenu) else {
                    throw TreeSheetsError.invalidDimensions("Menu item '\(invokeID)' not found in context menu.")
                }
                guard targetItem.isEnabled, let action = targetItem.action, let target = targetItem.target else {
                    throw TreeSheetsError.invalidDimensions("Menu item '\(invokeID)' is disabled or missing target/action.")
                }
                _ = (target as AnyObject).perform(action, with: targetItem)
            }

            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["isQuickTagPopup"] = MetalCanvasView.isQuickTagPopupEvent(mouseEv)
            state["contextMenu"] = serializeBuilt(builtMenu)
            return state

        case "testFindAndFormulaKeyboard":
            let report = await MainWindowView.exerciseFindAndFormulaKeyboard(for: workbench, args: args)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["keyboardReport"] = report
            return state

        case "testMicroUXAudit":
            let report = await MainWindowView.exerciseMicroUXAudit(for: workbench, args: args)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["microUXReport"] = report
            return state

        case "testFormulaAutocomplete":
            let report = await MainWindowView.exerciseFormulaAutocomplete(for: workbench, args: args)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["formulaAutocompleteReport"] = report
            return state

        case "testClearSearchReplaceFocus":
            let report = await MainWindowView.exerciseClearSearchReplaceFocus(for: workbench)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["clearSearchReplaceFocusReport"] = report
            return state

        case "setPreference":
            guard let prefID = args["id"] as? String, !prefID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing preference id.")
            }
            if let desired = args["value"] as? Bool {
                if workbench.isCommandChecked(prefID) != desired {
                    workbench.runCommand(prefID)
                }
            } else {
                workbench.runCommand(prefID)
            }

        case "setShortcut":
            guard let cmdID = args["id"] as? String, !cmdID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing command id.")
            }
            let shortcutStr = (args["shortcut"] as? String) ?? ""
            workbench.setCustomShortcut(commandID: cmdID, shortcut: shortcutStr)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["effectiveShortcut"] = workbench.effectiveShortcut(for: cmdID)
            return state

        case "testShortcutEngine":
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["defaultShortcuts"] = workbench.activePresetShortcuts
            state["keymapPreset"] = workbench.settings.keymapPreset.rawValue
            state["customizableCommands"] = AppMenuController.customizableCommands(
                localization: workbench.localization,
                scriptPlugins: workbench.enabledScriptPlugins,
                transitionPlugins: HierarchyTransitionRegistry.shared.allPlugins,
                themePlugins: workbench.allThemePlugins
            ).map { entry -> [String: Any] in
                let shortcut = workbench.effectiveShortcut(for: entry.id)
                return [
                    "id": entry.id,
                    "title": entry.title,
                    "shortcut": shortcut,
                    "shortcutDisplay": ShortcutManager.displayString(for: shortcut)
                ]
            }
            if let rawCombo = args["combo"] as? String {
                state["normalizedCombo"] = ShortcutManager.combo(rawCombo)
            }
            if let rawKey = args["key"] as? String {
                let code: String?
                if let explicitCode = args["code"] as? String {
                    code = explicitCode
                } else if let kc = (args["keyCode"] as? NSNumber)?.uint16Value {
                    code = ShortcutManager.physicalCode(forMacKeyCode: kc).w3cCode
                } else {
                    code = nil
                }
                let cmd = (args["cmd"] as? Bool) ?? false
                let opt = (args["opt"] as? Bool) ?? false
                let shift = (args["shift"] as? Bool) ?? false
                let computed = ShortcutManager.shortcut(
                    key: rawKey,
                    physicalCode: code,
                    commandOrControl: cmd,
                    option: opt,
                    shift: shift
                )
                state["computedShortcut"] = computed
                state["resolvedCommand"] = workbench.resolveCommand(forNormalizedShortcut: computed) ?? NSNull()
            }
            return state

        case "insertSymbolIcon":
            guard let iconName = args["name"] as? String, !iconName.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing Nuvola icon name.")
            }
            workbench.insertSymbolIcon(named: iconName)

        case "applyColor":
            let targetRaw = (args["target"] as? String)?.lowercased() ?? "cell"
            let colorVal = UInt32((args["color"] as? NSNumber)?.intValue ?? 0xffffff) & 0xffffff
            let recursive = (args["recursive"] as? Bool) ?? false
            let colorTarget: ColorTarget
            switch targetRaw {
            case "text": colorTarget = .text
            case "border": colorTarget = .border
            default: colorTarget = .cell
            }
            workbench.applyColor(colorVal, target: colorTarget, recursive: recursive)

        case "applyDocumentBackgroundColor":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let colorVal = UInt32((args["color"] as? NSNumber)?.intValue ?? 0xffffff) & 0xffffff
            workbench.applyDocumentBackgroundColor(colorVal, to: doc)

        case "applyColorPreferences":
            var draft = ColorPreferencesDraft(from: workbench.settings)
            func argColor(_ key: String) -> UInt32? {
                guard let n = args[key] as? NSNumber else { return nil }
                return n.uint32Value & 0xffffff
            }
            if let v = argColor("cursorColor") { draft.cursorColor = v }
            if let v = argColor("hoverShadowColor") { draft.hoverShadowColor = v }
            if let v = argColor("searchColor") { draft.searchColor = v }
            if let v = argColor("linkColor") { draft.linkColor = v }
            if let v = argColor("operationColor") { draft.operationColor = v }
            if let v = argColor("varAssignColor") { draft.varAssignColor = v }
            if let v = argColor("varReadColor") { draft.varReadColor = v }
            if let v = argColor("viewColor") { draft.viewColor = v }
            if let v = argColor("customColor") { draft.customColor = v }
            workbench.applyColorPreferences(draft)
            if case .colorsPreferences = workbench.activeDialog {
                workbench.activeDialog = nil
            }

        case "resetColorPreferencesDefaults":
            workbench.resetColorPreferencesToDefaults()
            if case .colorsPreferences = workbench.activeDialog {
                workbench.activeDialog = nil
            }

        case "sendCanvasKeyDown":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let chars = (args["characters"] as? String) ?? ""
            let charsIgnoring = (args["charactersIgnoringModifiers"] as? String) ?? chars
            let keyCode = UInt16((args["keyCode"] as? NSNumber)?.intValue ?? 0)
            var mods: NSEvent.ModifierFlags = []
            if (args["cmd"] as? Bool) == true { mods.insert(.command) }
            if (args["ctrl"] as? Bool) == true { mods.insert(.control) }
            if (args["opt"] as? Bool) == true { mods.insert(.option) }
            if (args["shift"] as? Bool) == true { mods.insert(.shift) }
            let useMonitor = (args["useLocalMonitor"] as? Bool) ?? true

            let offWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            offWindow.isReleasedWhenClosed = false
            defer { offWindow.close() }

            let delegate = ClosureMetalCanvasDelegate(
                onActivate: { activated in
                    if self.workbench.activeDocument?.id != activated.id {
                        self.workbench.activateDocument(activated, focusCanvas: false)
                    }
                },
                onMutate: { mutated in
                    self.workbench.syncLinkedViews(from: mutated)
                    self.workbench.bumpRevision()
                },
                onCommand: { targetDoc, cmdID, recursive in
                    if self.workbench.activeDocument?.id != targetDoc.id {
                        self.workbench.activateDocument(targetDoc, focusCanvas: false)
                    }
                    self.workbench.runCommand(cmdID, recursive: recursive)
                },
                onOpenExternalLink: { targetDoc, urlStr in
                    self.workbench.openLinkTarget(urlStr, internalLink: false, in: targetDoc)
                },
                onDropFiles: { targetDoc, urls in
                    self.workbench.handleDroppedFiles(urls, on: targetDoc)
                },
                onInsertPicture: { _, picture in
                    self.workbench.lastPicture = picture
                },
                onContextMenu: { targetDoc, tagPopup in
                    if self.workbench.activeDocument?.id != targetDoc.id {
                        self.workbench.activateDocument(targetDoc, focusCanvas: false)
                    }
                    return self.workbench.makeCanvasContextMenu(tagPopup: tagPopup)
                }
            )
            let canvas = MetalCanvasView(
                frame: NSRect(x: 0, y: 0, width: 960, height: 640),
                document: doc,
                configuration: workbench.canvasConfiguration(for: doc),
                delegate: delegate
            )
            offWindow.contentView = canvas
            offWindow.layoutIfNeeded()
            _ = offWindow.makeFirstResponder(canvas)

            guard let keyEvent = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: mods,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: offWindow.windowNumber,
                context: nil,
                characters: chars,
                charactersIgnoringModifiers: charsIgnoring,
                isARepeat: false,
                keyCode: keyCode
            ) else {
                throw TreeSheetsError.invalidDimensions("Failed to synthesize NSEvent.")
            }

            let previousScriptTask = workbench.activeScriptPluginTask
            if useMonitor {
                if let forwarded = TreeSheetsApplicationDelegate.handleMonitoredKeyDown(
                    keyEvent,
                    workbench: workbench,
                    mainWindow: offWindow
                ) {
                    canvas.keyDown(with: forwarded)
                }
            } else {
                canvas.keyDown(with: keyEvent)
            }
            if let spawnedTask = workbench.activeScriptPluginTask, spawnedTask != previousScriptTask {
                await spawnedTask.value
            }
            inspectedPath = nil

        case "saveTemplate":
            inspectedPath = nil
            let templateURL: URL
            if let existingFile = args["path"] as? String, !existingFile.isEmpty {
                let u = WorkbenchState.canonicalFileURL(URL(fileURLWithPath: existingFile))
                workbench.addTemplateFile(at: u)
                templateURL = u
            } else {
                let nameArg = args["name"] as? String
                templateURL = try workbench.saveCurrentDocumentAsTemplate(named: nameArg)
            }
            var state = buildStateInspection(inspectedPath: nil)
            state["templatePath"] = templateURL.path
            return state

        case "addTemplates":
            inspectedPath = nil
            var urls: [URL] = []
            if let path = args["path"] as? String, !path.isEmpty {
                urls.append(URL(fileURLWithPath: path))
            }
            if let paths = args["paths"] as? [String] {
                urls.append(contentsOf: paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) })
            }
            let added = workbench.addTemplateFiles(at: urls)
            var state = buildStateInspection(inspectedPath: nil)
            state["addedCount"] = added
            return state

        case "openTemplates":
            inspectedPath = nil
            guard let paths = args["paths"] as? [String], !paths.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing template paths.")
            }
            let urls = paths.filter { !$0.isEmpty }.map { URL(fileURLWithPath: $0) }
            let opened = try workbench.openTemplates(at: urls)
            var state = buildStateInspection(inspectedPath: nil)
            state["openedTemplateCount"] = opened.count
            return state

        case "testAgentServerToggleCycle":
            inspectedPath = nil
            func findMenuChecked(_ menus: [[String: Any]], id targetID: String) -> Bool? {
                for entry in menus {
                    if (entry["id"] as? String) == targetID {
                        return entry["checked"] as? Bool
                    }
                    if let sub = entry["items"] as? [[String: Any]], let hit = findMenuChecked(sub, id: targetID) {
                        return hit
                    }
                }
                return nil
            }
            let beforeRunning = workbench.agentServerRunning
            let beforeChecked = findMenuChecked(AppMenuController.inspectMenuHierarchy(for: workbench), id: "AGENTSERVER") ?? false
            workbench.runCommand("AGENTSERVER")
            let afterStopStatus = workbench.statusMessage
            let afterStopRunning = workbench.agentServerRunning
            let afterStopChecked = findMenuChecked(AppMenuController.inspectMenuHierarchy(for: workbench), id: "AGENTSERVER") ?? false
            workbench.runCommand("AGENTSERVER")
            let afterStartStatus = workbench.statusMessage
            let afterStartRunning = workbench.agentServerRunning
            let afterStartChecked = findMenuChecked(AppMenuController.inspectMenuHierarchy(for: workbench), id: "AGENTSERVER") ?? false
            let newSocketPath = workbench.agentServer.socketPath ?? ""
            let newTokenPath = workbench.agentServer.tokenPath ?? ""
            let newToken = workbench.agentServer.authToken
            var state = buildStateInspection(inspectedPath: nil)
            state["agentToggleAudit"] = [
                "beforeRunning": beforeRunning,
                "beforeChecked": beforeChecked,
                "afterStopStatus": afterStopStatus,
                "afterStopRunning": afterStopRunning,
                "afterStopChecked": afterStopChecked,
                "afterStartStatus": afterStartStatus,
                "afterStartRunning": afterStartRunning,
                "afterStartChecked": afterStartChecked,
                "socketPath": newSocketPath,
                "tokenPath": newTokenPath,
                "token": newToken
            ] as [String: Any]
            return state

        case "instantiateTemplate":
            guard let tplPath = args["path"] as? String, !tplPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing template path.")
            }
            inspectedPath = nil
            workbench.runCommand("template:\(tplPath)")

        case "removeTemplate":
            guard let tplPath = args["path"] as? String, !tplPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing template path.")
            }
            inspectedPath = nil
            workbench.removeTemplate(path: tplPath)

        case "moveTab":
            guard let rawSource = args["source"] as? String,
                  let rawTarget = args["target"] as? String else {
                throw TreeSheetsError.invalidDimensions("Missing source or target tab.")
            }
            let posRaw = (args["position"] as? String) ?? "end"
            guard let pos = TabDropPosition(rawValue: posRaw) else {
                throw TreeSheetsError.invalidDimensions("Invalid TabDropPosition '\(posRaw)'.")
            }
            guard let srcDoc = resolveDocument(matching: rawSource),
                  let dstDoc = resolveDocument(matching: rawTarget) else {
                throw TreeSheetsError.invalidDimensions("Could not resolve source or target tab.")
            }
            workbench.moveTab(srcDoc.id, to: dstDoc.id, position: pos)

        case "nudgeSplit":
            let splitPath = (args["splitPath"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            let delta = (args["delta"] as? NSNumber)?.doubleValue ?? 0.05
            workbench.nudgeSplit(at: splitPath, delta: delta)

        case "resizeSplit":
            let splitPath = (args["splitPath"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
            let fraction = (args["fraction"] as? NSNumber)?.doubleValue ?? 0.5
            workbench.resizeSplit(at: splitPath, fraction: fraction, persist: true)

        case "activateTab":
            inspectedPath = nil
            if let idx = (args["index"] as? NSNumber)?.intValue, idx >= 0, idx < workbench.documents.count {
                workbench.activateDocument(workbench.documents[idx], focusCanvas: false)
            } else if let ref = (args["id"] as? String) ?? (args["path"] as? String),
                      let targetDoc = resolveDocument(matching: ref) {
                workbench.activateDocument(targetDoc, focusCanvas: false)
            }

        case "closeTab":
            inspectedPath = nil
            let ref = (args["id"] as? String) ?? (args["path"] as? String)
            let targetDoc = ref.flatMap { resolveDocument(matching: $0) } ?? workbench.activeDocument
            guard let docToClose = targetDoc else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let fromCloseBox = (args["fromCloseBox"] as? Bool) ?? false
            if fromCloseBox {
                let responses = (args["responses"] as? [String])
                    ?? (args["response"] as? String).map { [$0] }
                workbench.closeTabFromTabBar(docToClose, scriptedQuitResponses: responses)
            } else {
                let response = args["response"] as? String
                let allowFallback = (args["allowFallback"] as? Bool) ?? true
                _ = workbench.closeDocument(
                    docToClose,
                    allowQuitOrTutorialFallback: allowFallback,
                    scriptedResponse: response
                )
            }

        case "beginEdit":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let path = inspectedPath, !path.isEmpty {
                doc.reveal(path)
            }
            if doc.editing == nil {
                doc.begin(.end)
            }
            let maxLen = doc.one?.text.utf16.count ?? 0
            if let cPos = (args["caret"] as? NSNumber)?.intValue {
                let lo = max(0, min(maxLen, cPos))
                let hi = max(lo, min(maxLen, (args["caretEnd"] as? NSNumber)?.intValue ?? lo))
                let backward = (args["backward"] as? Bool) ?? false
                let leading = (args["leading"] as? Bool) ?? false
                doc.editing?.caret = Caret(start: lo, end: hi, backward: backward, leading: leading)
            }
            workbench.bumpRevision()

        case "setInlineEdit":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let path = inspectedPath, !path.isEmpty {
                doc.reveal(path)
            }
            let text = (args["text"] as? String) ?? ""
            if doc.editing == nil {
                doc.begin(.all)
            }
            doc.edit(text)
            let utf16Len = doc.one?.text.utf16.count ?? 0
            if let cStart = (args["caretStart"] as? NSNumber)?.intValue {
                let lo = max(0, min(utf16Len, cStart))
                let hi = max(lo, min(utf16Len, (args["caretEnd"] as? NSNumber)?.intValue ?? lo))
                doc.editing?.caret = Caret(start: lo, end: hi, backward: false)
            }
            workbench.bumpRevision()

        case "windowCloseButton":
            let responses = args["responses"] as? [String]
            let closed = workbench.handleWindowCloseButton(scriptedQuitResponses: responses)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["windowClosed"] = closed
            return state

        case "windowMinimize":
            workbench.minimizeWindow()

        case "windowRestore":
            workbench.restoreWindowFromMinimized()

        case "triggerGlobalHotKey":
            workbench.toggleWindowViaGlobalHotKey()

        case "triggerTrayClick":
            let clicks = (args["clickCount"] as? Int) ?? 1
            _ = workbench.trayIconController.handleTrayClick(clickCount: clicks)

        case "requestQuit":
            let responses = (args["responses"] as? [String]) ?? []
            let shouldTerminate = (args["terminate"] as? Bool) ?? false
            let confirmed = workbench.confirmCloseAllDirtyDocuments(scriptedResponses: responses)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["quitConfirmed"] = confirmed
            if confirmed && shouldTerminate {
                DispatchQueue.main.async {
                    NSApp.terminate(nil)
                }
            }
            return state

        case "generatePrintPreview":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            inspectedPath = nil
            if let paperRaw = args["paper"] as? String, let paper = PrintPaperSize(rawValue: paperRaw) {
                doc.printing.paper = paper
            }
            if let landscape = args["landscape"] as? Bool {
                doc.printing.landscape = landscape
            }
            if let margin = (args["marginMM"] as? NSNumber)?.doubleValue {
                doc.printing.marginMM = max(0.0, margin)
            }
            if let marginTop = (args["marginTopMM"] as? NSNumber)?.doubleValue {
                doc.printing.marginTopMM = max(0.0, marginTop)
            }
            if let marginBottom = (args["marginBottomMM"] as? NSNumber)?.doubleValue {
                doc.printing.marginBottomMM = max(0.0, marginBottom)
            }
            if let marginLeft = (args["marginLeftMM"] as? NSNumber)?.doubleValue {
                doc.printing.marginLeftMM = max(0.0, marginLeft)
            }
            if let marginRight = (args["marginRightMM"] as? NSNumber)?.doubleValue {
                doc.printing.marginRightMM = max(0.0, marginRight)
            }
            if let scalePx = (args["scaleWidthPixels"] as? NSNumber)?.doubleValue {
                doc.printing.scaleWidthPixels = max(0.0, scalePx)
            }
            if let hPages = (args["printHorizontalPages"] as? NSNumber)?.intValue {
                doc.printing.printHorizontalPages = max(1, hPages)
            }
            if let vPages = (args["printVerticalPages"] as? NSNumber)?.intValue {
                doc.printing.printVerticalPages = max(1, vPages)
            }
            workbench.showPrintPreview = true
            let pdfData = try workbench.renderVectorPDFData(for: doc, usePrintSettings: true)
            if let outPath = args["saveToPath"] as? String, !outPath.isEmpty {
                try WorkbenchState.writeDataAtomically(pdfData, to: URL(fileURLWithPath: outPath))
            }
            var pageCount = 0
            var pageWidth = 0.0
            var pageHeight = 0.0
            if let provider = CGDataProvider(data: pdfData as CFData),
               let cgPDF = CGPDFDocument(provider),
               let firstPage = cgPDF.page(at: 1) {
                pageCount = cgPDF.numberOfPages
                let box = firstPage.getBoxRect(.mediaBox)
                pageWidth = Double(box.width)
                pageHeight = Double(box.height)
            }
            if (args["closeAfter"] as? Bool) == true {
                workbench.closePrintPreview()
            } else {
                workbench.bumpRevision()
            }
            var state = buildStateInspection(inspectedPath: nil)
            state["printPreviewPDF"] = [
                "byteCount": pdfData.count,
                "pageCount": pageCount,
                "pageWidth": pageWidth,
                "pageHeight": pageHeight,
                "paper": doc.printing.paper.rawValue,
                "landscape": doc.printing.landscape,
                "marginMM": doc.printing.marginMM,
                "scaleWidthPixels": doc.printing.scaleWidthPixels
            ] as [String: Any]
            return state

        case "runCommand":
            let cmdID = (args["id"] as? String) ?? ""
            let recursive = (args["recursive"] as? Bool) ?? false
            workbench.runCommand(cmdID, recursive: recursive)

        case "resolveReloadConflict":
            let reloadFromDisk: Bool
            if let b = args["reloadFromDisk"] as? Bool {
                reloadFromDisk = b
            } else if let choice = (args["choice"] as? String)?.lowercased() {
                reloadFromDisk = (choice == "yes" || choice == "reload")
            } else {
                reloadFromDisk = false
            }
            workbench.resolveActiveReloadConflict(reloadFromDisk: reloadFromDisk)

        case "submitEncryptedPassword", "attemptUnlockPendingEncryptedDialog", "attemptUnlockEncryptedDialog":
            let pw = (args["password"] as? String) ?? ""
            guard case .openEncryptedPassword = workbench.activeDialog else {
                throw TreeSheetsError.scriptError("No encrypted password prompt is active.")
            }
            inspectedPath = nil
            let unlocked = workbench.attemptUnlockPendingEncryptedDialog(password: pw)
            var state = buildStateInspection(inspectedPath: nil)
            state["unlocked"] = unlocked
            state["dialogError"] = workbench.encryptedDialogErrorMessage
            return state

        case "cancelPendingEncryptedDialog":
            let cancelled = workbench.cancelPendingEncryptedDialog()
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["cancelled"] = cancelled
            return state

        case "dismissDialog":
            if case .openEncryptedPassword = workbench.activeDialog {
                _ = workbench.cancelPendingEncryptedDialog()
            } else if case .dirtyReloadConflict = workbench.activeDialog {
                workbench.resolveActiveReloadConflict(reloadFromDisk: false)
            } else if case .fontPrompt = workbench.activeDialog {
                workbench.cancelFontDialog()
            } else {
                workbench.encryptedDialogErrorMessage = ""
                workbench.activeDialog = nil
                workbench.bumpRevision()
                workbench.focusActiveCanvas()
            }

        case "beginSaveAs":
            guard workbench.beginPendingSaveAs() else {
                throw TreeSheetsError.scriptError("No document open.")
            }

        case "cancelSaveAs":
            workbench.cancelPendingSaveAs()

        case "completeSaveAs":
            guard let destPath = args["path"] as? String, !destPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing Save As target path.")
            }
            inspectedPath = nil
            guard workbench.completePendingSaveAs(to: URL(fileURLWithPath: destPath)) else {
                throw TreeSheetsError.corruptedFile("No pending Save As snapshot or save failed.")
            }

        case "saveSelectedImages":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let cancelled = (args["cancel"] as? Bool) ?? false
            let destinationURL: URL?
            if cancelled {
                destinationURL = nil
            } else {
                guard let outPath = args["path"] as? String, !outPath.isEmpty else {
                    throw TreeSheetsError.invalidDimensions("Missing destination image path.")
                }
                destinationURL = URL(fileURLWithPath: outPath)
            }
            let written = try workbench.saveSelectedPicturesToDisk(in: doc, destinationURL: destinationURL)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["savedImageFiles"] = written.map(\.lastPathComponent)
            state["savedImagePaths"] = written.map(\.path)
            return state

        case "resampleImages":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let width = (args["width"] as? NSNumber)?.intValue {
                try workbench.resampleSelectedImages(in: doc, targetWidth: width)
            } else if let pct = (args["percent"] as? NSNumber)?.doubleValue {
                try workbench.resampleSelectedImages(in: doc, percent: pct)
            }
            workbench.syncLinkedViews(from: doc)
            workbench.bumpRevision()

        case "filterDateRange":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let fromStr = (args["from"] as? String) ?? ""
            let toStr = (args["to"] as? String) ?? ""
            let tzID = args["timeZone"] as? String
            let tz = tzID.flatMap { TimeZone(identifier: $0) } ?? .current
            let fOpts = FilterOptions(
                union: workbench.settings.filterUnion,
                showSubgrids: workbench.settings.filterShowSubgrids,
                showRows: workbench.settings.filterShowRows
            )
            do {
                try doc.applyFilter(
                    .dateRange(from: fromStr, to: toStr, timeZone: tz),
                    options: fOpts,
                    variables: workbench.variables(for: doc)
                )
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
            }
            workbench.bumpRevision()

        case "filterByTag":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let fOpts = FilterOptions(
                union: workbench.settings.filterUnion,
                showSubgrids: workbench.settings.filterShowSubgrids,
                showRows: workbench.settings.filterShowRows
            )
            do {
                if let tagList = args["tags"] as? [String] {
                    try doc.applyFilter(
                        .tags(Set(tagList)),
                        options: fOpts,
                        viewOptions: workbench.settings.viewOptions,
                        variables: workbench.variables(for: doc)
                    )
                } else {
                    let tag = (args["tag"] as? String) ?? ""
                    try doc.applyFilter(
                        .tag(tag),
                        options: fOpts,
                        viewOptions: workbench.settings.viewOptions,
                        variables: workbench.variables(for: doc)
                    )
                }
                workbench.syncLinkedViews(from: doc)
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
            }
            workbench.bumpRevision()

        case "submitFilterByTagsDialog":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let tagList = (args["tags"] as? [String]) ?? []
            do {
                _ = try workbench.applyFilterByTagsDialog(selectedTags: Set(tagList), for: doc)
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
                workbench.bumpRevision()
            }

        case "cancelFilterByTagsDialog":
            workbench.cancelFilterByTagsDialog()

        case "submitScaleOrResampleImageDialog":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let mode: ImageSizePromptMode
            if let modeStr = args["mode"] as? String, let parsed = ImageSizePromptMode(rawValue: modeStr) {
                mode = parsed
            } else if case .scaleOrResampleImage(let activeMode, _) = workbench.activeDialog {
                mode = activeMode
            } else {
                throw TreeSheetsError.scriptError("No scaleOrResampleImage dialog active.")
            }
            guard let value = (args["value"] as? NSNumber)?.intValue else {
                throw TreeSheetsError.scriptError("Missing integer value.")
            }
            do {
                try workbench.applyScaleOrResampleImageDialog(mode: mode, value: value, for: doc)
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
                workbench.bumpRevision()
            }

        case "submitPrintScaleDialog":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            guard let value = (args["value"] as? NSNumber)?.intValue else {
                throw TreeSheetsError.scriptError("Missing integer value.")
            }
            do {
                try workbench.applyPrintScaleDialog(value: value, for: doc)
            } catch {
                workbench.statusMessage = workbench.localization.tr(error.localizedDescription)
                workbench.bumpRevision()
            }

        case "cancelActiveDialog":
            workbench.activeDialog = nil
            workbench.bumpRevision()

        case "setHoverSelection":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let clear = args["clear"] as? Bool, clear {
                workbench.updateHoverStatus(for: doc, selection: nil)
            } else {
                let gridPath = (args["grid"] as? [Any])?.compactMap { ($0 as? NSNumber)?.intValue } ?? []
                let x = (args["x"] as? NSNumber)?.intValue ?? 0
                let y = (args["y"] as? NSNumber)?.intValue ?? 0
                let w = (args["w"] as? NSNumber)?.intValue ?? 1
                let h = (args["h"] as? NSNumber)?.intValue ?? 1
                workbench.updateHoverStatus(for: doc, selection: GridSelection(grid: gridPath, x: x, y: y, w: w, h: h))
            }

        case "setStatusMessage":
            workbench.statusMessage = (args["text"] as? String) ?? ""

        case "setSearch":
            workbench.updateSearch((args["text"] as? String) ?? "")

        case "setReplace":
            workbench.replaceText = (args["text"] as? String) ?? ""

        case "editNote":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let note = (args["note"] as? String) ?? ""
            try doc.setNote(note)
            workbench.syncLinkedViews(from: doc)
            workbench.bumpRevision()

        case "editHyperlink":
            guard workbench.activeDocument != nil else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let target = (args["target"] as? String) ?? ""
            let isInternal = (args["internal"] as? Bool) ?? false
            _ = try workbench.commitHyperlink(target: target, internalLink: isInternal)

        case "updateHyperlinkDialog":
            if let nextInternal = args["internal"] as? Bool {
                workbench.hyperlinkDialogDraft.internalLink = nextInternal
            }
            if let nextTarget = args["target"] as? String {
                workbench.hyperlinkDialogDraft.updateTarget(nextTarget)
            }
            workbench.bumpRevision()

        case "tabBarKey":
            let key = (args["key"] as? String) ?? ""
            switch key {
            case "ArrowLeft", "LEFT":
                workbench.selectNeighborTabInActiveGroup(delta: -1)
            case "ArrowRight", "RIGHT":
                workbench.selectNeighborTabInActiveGroup(delta: 1)
            case "Home", "HOME":
                workbench.selectNeighborTabInActiveGroup(delta: Int.min)
            case "End", "END":
                workbench.selectNeighborTabInActiveGroup(delta: Int.max)
            default:
                break
            }
            inspectedPath = nil

        case "importFile":
            guard let filePath = args["path"] as? String, !filePath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing import file path.")
            }
            inspectedPath = nil
            let cmdID = args["commandID"] as? String
            _ = try workbench.importExchangeFile(at: URL(fileURLWithPath: filePath), commandID: cmdID)

        case "importFiles":
            guard let paths = args["paths"] as? [String], !paths.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing import file paths.")
            }
            inspectedPath = nil
            let cmdID = args["commandID"] as? String
            let urls = paths.map { URL(fileURLWithPath: $0) }
            _ = try workbench.importExchangeFiles(at: urls, commandID: cmdID)

        case "addExtraSelection":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let gridPath = Self.parseCellPath(args["grid"]) ?? []
            let x = (args["x"] as? NSNumber)?.intValue ?? 0
            let y = (args["y"] as? NSNumber)?.intValue ?? 0
            let w = (args["w"] as? NSNumber)?.intValue ?? 1
            let h = (args["h"] as? NSNumber)?.intValue ?? 1
            doc.extraSelections.append(GridSelection(grid: gridPath, x: x, y: y, w: w, h: h))
            workbench.bumpRevision()

        case "configurePasteboard":
            let mode = (args["mode"] as? String) ?? "simulated"
            if mode == "live" {
                if let pbName = args["pasteboardName"] as? String, !pbName.isEmpty {
                    workbench.pasteboard = LiveNSPasteboardAdapter(pasteboard: NSPasteboard(name: NSPasteboard.Name(pbName)))
                } else {
                    workbench.pasteboard = LiveNSPasteboardAdapter()
                }
            } else {
                let sim = (workbench.pasteboard as? SimulatedPasteboardAdapter) ?? SimulatedPasteboardAdapter()
                if let behRaw = args["behavior"] as? String,
                   let beh = SimulatedPasteboardAdapter.WriteBehavior(rawValue: behRaw) {
                    sim.behavior = beh
                }
                let extScale = (args["externalImageScale"] as? NSNumber)?.doubleValue ?? 1.0
                if args["clearExternal"] as? Bool == true {
                    sim.setExternalContent()
                } else if let extFilePaths = args["externalFilePaths"] as? [String] {
                    let extText = args["externalText"] as? String
                    let urls = extFilePaths.map { URL(fileURLWithPath: $0).standardizedFileURL }
                    sim.setExternalContent(string: extText, fileURLs: urls)
                } else if let extPNGPath = args["externalPNGPath"] as? String,
                          let pngBytes = try? Data(contentsOf: URL(fileURLWithPath: extPNGPath)) {
                    let extText = args["externalText"] as? String
                    sim.setExternalContent(string: extText, imageData: pngBytes, imageScale: extScale)
                } else if let b64 = args["externalPNGBase64"] as? String,
                          let pngBytes = Data(base64Encoded: b64) {
                    let extText = args["externalText"] as? String
                    sim.setExternalContent(string: extText, imageData: pngBytes, imageScale: extScale)
                } else if let extText = args["externalText"] as? String {
                    sim.setExternalContent(string: extText)
                }
                workbench.pasteboard = sim
            }

        case "testAsyncPictureSelectionRace":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            guard let imgPath = args["imagePath"] as? String,
                  let imgBytes = try? Data(contentsOf: URL(fileURLWithPath: imgPath)) else {
                throw TreeSheetsError.invalidDimensions("Missing readable imagePath.")
            }
            let initialPath = Self.parseCellPath(args["initialPath"]) ?? [0]
            let switchToPath = Self.parseCellPath(args["switchToPath"]) ?? [1]
            doc.reveal(initialPath)
            try await workbench.insertPictureAsync(on: doc) {
                doc.reveal(switchToPath)
                return imgBytes
            }
            inspectedPath = initialPath

        case "scriptEditorSetCode":
            if let code = args["code"] as? String {
                workbench.lobsterScriptEditorDraft.code = code
                workbench.bumpRevision()
            }

        case "scriptEditorOpen":
            guard let path = args["path"] as? String, !path.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script path.")
            }
            _ = workbench.openLobsterScriptIntoEditor(at: URL(fileURLWithPath: path))

        case "scriptEditorOpenFromMenu":
            let target = (args["target"] as? String) ?? (args["path"] as? String) ?? ""
            _ = workbench.openLobsterScriptFromMenu(target)

        case "scriptEditorSave":
            let code = (args["code"] as? String) ?? workbench.lobsterScriptEditorDraft.code
            let explicitURL = (args["path"] as? String).flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
            let addToMenu = (args["addToMenu"] as? Bool) ?? false
            _ = workbench.saveLobsterScriptFromEditor(code: code, to: explicitURL, addToMenu: addToMenu)

        case "scriptEditorCancel":
            let code = (args["code"] as? String) ?? workbench.lobsterScriptEditorDraft.code
            workbench.cancelLobsterScriptEditor(code: code)

        case "scriptEditorRun":
            let code = (args["code"] as? String) ?? workbench.lobsterScriptEditorDraft.code
            _ = try await workbench.runLobsterScriptFromEditor(code: code)

        case "setBundledScriptsOverride":
            if let arr = args["scripts"] as? [String] {
                workbench.bundledScriptsOverride = arr
            } else {
                workbench.bundledScriptsOverride = nil
            }
            workbench.bumpRevision()

        case "testConcurrentOpens":
            guard let filePath = args["path"] as? String, !filePath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing file path.")
            }
            inspectedPath = nil
            let targetURL = URL(fileURLWithPath: filePath)
            let symlinkAlias = args["aliasPath"] as? String
            _ = try workbench.openDocument(at: targetURL)
            if let symlinkAlias, !symlinkAlias.isEmpty {
                _ = try workbench.openDocument(at: URL(fileURLWithPath: symlinkAlias))
            } else {
                _ = try workbench.openDocument(at: targetURL)
            }

        case "testLanguageRaceAndFallback":
            // 1. R055: Start a slow async load for `zh_CN`, immediately switch to `en`, let slow load finish -> must remain `en` & `&File`!
            let loc = workbench.localization
            let slowTask = Task { @MainActor in
                try? await loc.setLanguageAsync("zh-Hans") { _ in
                    try await Task.sleep(nanoseconds: 40_000_000)
                    if let moURL = AppResources.translationMOFileURL(for: "zh_CN"),
                       let data = try? Data(contentsOf: moURL) {
                        return data
                    }
                    return Data()
                }
            }
            try await Task.sleep(nanoseconds: 5_000_000)
            try loc.trySetLanguage("en")
            await slowTask.value
            let afterRaceLang = loc.resolvedCatalog
            let afterRaceFileLabel = loc.tr("&File")

            // 2. R056: Missing/404 translation catalog (`fr_FR` with failing loader) leaves BOTH `resolvedCatalog` and labels in `"en"`!
            var missingThrew = false
            do {
                try loc.trySetLanguage("fr_FR") { _ in
                    throw NSError(domain: "Test404", code: 404, userInfo: [NSLocalizedDescriptionKey: "404 Not Found"])
                }
            } catch {
                missingThrew = true
            }
            let afterMissingLang = loc.resolvedCatalog
            let afterMissingFileLabel = loc.tr("&File")

            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["languageAudit"] = [
                "zhHantHKCode": AppLocalization.resolveCatalogCode(preference: "zh-Hant-HK"),
                "afterRaceLang": afterRaceLang,
                "afterRaceFileLabel": afterRaceFileLabel,
                "missingThrew": missingThrew,
                "afterMissingLang": afterMissingLang,
                "afterMissingFileLabel": afterMissingFileLabel
            ] as [String: Any]
            return state

        case "testTabMiddleClick":
            // Verify `TabMiddleClickMonitorView` handles middle mouse button (button 2) inside bounds,
            // ignores outside clicks & drag-outs, and routes through `closeTabFromTabBar`!
            let targetDoc: SheetDocument
            if let docID = args["documentID"] as? String,
               let resolved = workbench.documents.first(where: { $0.id == docID }) {
                targetDoc = resolved
            } else if let active = workbench.activeDocument {
                targetDoc = active
            } else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 240, height: 80),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            win.isReleasedWhenClosed = false
            var closeInvocations = 0
            let monitorView = TabMiddleClickMonitorView { [weak self] in
                closeInvocations += 1
                self?.workbench.closeTabFromTabBar(targetDoc)
            }
            monitorView.frame = NSRect(x: 20, y: 20, width: 100, height: 28)
            win.contentView?.addSubview(monitorView)
            let hitPassThrough = (monitorView.hitTest(NSPoint(x: 50, y: 14)) == nil)
            // Side button (button 3) inside bounds -> ignored
            _ = monitorView.handleOtherMouse(type: .otherMouseDown, buttonNumber: 3, locationInWindow: NSPoint(x: 60, y: 34), eventWindow: win)
            _ = monitorView.handleOtherMouse(type: .otherMouseUp, buttonNumber: 3, locationInWindow: NSPoint(x: 60, y: 34), eventWindow: win)
            let closedAfterButton3 = closeInvocations
            // Middle button (button 2) outside bounds -> ignored
            _ = monitorView.handleOtherMouse(type: .otherMouseDown, buttonNumber: 2, locationInWindow: NSPoint(x: 180, y: 34), eventWindow: win)
            _ = monitorView.handleOtherMouse(type: .otherMouseUp, buttonNumber: 2, locationInWindow: NSPoint(x: 180, y: 34), eventWindow: win)
            let closedAfterOutside = closeInvocations
            // Middle button press inside, release outside -> ignored
            _ = monitorView.handleOtherMouse(type: .otherMouseDown, buttonNumber: 2, locationInWindow: NSPoint(x: 60, y: 34), eventWindow: win)
            _ = monitorView.handleOtherMouse(type: .otherMouseUp, buttonNumber: 2, locationInWindow: NSPoint(x: 200, y: 34), eventWindow: win)
            let closedAfterDragOut = closeInvocations
            // Middle button (button 2) press inside + release inside -> closes tab via `closeTabFromTabBar`!
            let consumedDown = monitorView.handleOtherMouse(type: .otherMouseDown, buttonNumber: 2, locationInWindow: NSPoint(x: 60, y: 34), eventWindow: win)
            let consumedUp = monitorView.handleOtherMouse(type: .otherMouseUp, buttonNumber: 2, locationInWindow: NSPoint(x: 60, y: 34), eventWindow: win)
            monitorView.removeFromSuperview()
            monitorView.removeMonitor()
            win.close()

            var state = buildStateInspection(inspectedPath: nil)
            state["middleClickAudit"] = [
                "hitPassThrough": hitPassThrough,
                "closedAfterButton3": closedAfterButton3,
                "closedAfterOutside": closedAfterOutside,
                "closedAfterDragOut": closedAfterDragOut,
                "closeInvocations": closeInvocations,
                "consumedDown": consumedDown,
                "consumedUp": consumedUp
            ] as [String: Any]
            return state

        case "testScreenRectLiveCanvas":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let winX = (args["windowX"] as? NSNumber)?.doubleValue ?? 160.0
            let winY = (args["windowY"] as? NSNumber)?.doubleValue ?? 180.0
            let winW = (args["windowWidth"] as? NSNumber)?.doubleValue ?? 900.0
            let winH = (args["windowHeight"] as? NSNumber)?.doubleValue ?? 600.0
            let scrollDX = (args["scrollX"] as? NSNumber)?.doubleValue ?? 0.0
            let scrollDY = (args["scrollY"] as? NSNumber)?.doubleValue ?? 0.0
            if let scaled = args["scaled"] as? Bool {
                workbench.settings.viewOptions.scaled = scaled
            }
            if let centered = args["centered"] as? Bool {
                workbench.settings.viewOptions.centered = centered
            }
            let offWindow = NSWindow(
                contentRect: NSRect(x: winX, y: winY, width: winW, height: winH),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            offWindow.isReleasedWhenClosed = false
            let prevMainWindow = workbench.mainWindow
            let canvasView = MetalCanvasView(
                frame: NSRect(x: 0, y: 0, width: winW, height: winH),
                document: doc,
                configuration: workbench.canvasConfiguration(for: doc),
                delegate: nil
            )
            offWindow.contentView = canvasView
            offWindow.layoutIfNeeded()
            canvasView.controller.stopCameraAnimationImmediately()
            if scrollDX != 0.0 || scrollDY != 0.0 {
                canvasView.controller.scrollBy(dx: scrollDX, dy: scrollDY, animated: false)
            }
            workbench.mainWindow = offWindow
            defer {
                workbench.mainWindow = prevMainWindow
                offWindow.close()
            }

            let cam = canvasView.controller.presentedCamera
            let layoutRoot = canvasView.controller.currentLayout()
            var scriptOutput = ""
            if let code = args["code"] as? String, !code.isEmpty {
                scriptOutput = try await workbench.lobsterEngine.runScript(file: "agent", code: code)
                _ = workbench.lobsterEngine.takeLastAgentResult()
            }

            var rects: [String: Any] = [:]
            var boxes: [String: Any] = [:]
            let rawPaths = (args["paths"] as? [[Any]]) ?? []
            for rawP in rawPaths {
                let path = rawP.compactMap { ($0 as? NSNumber)?.intValue }
                let key = path.isEmpty ? "root" : path.map(String.init).joined(separator: ".")
                _ = try workbench.lobsterEngine.handleRPC(method: "GoToPath", args: [path])
                if let rectVal = try workbench.lobsterEngine.handleRPC(method: "ScreenRect", args: []) {
                    rects[key] = rectVal
                }
                if let b = TreeSheetsLayout.box(for: path, in: layoutRoot) {
                    boxes[key] = ["x": b.x, "y": b.y, "w": b.w, "h": b.h]
                }
            }

            let afterCam = canvasView.controller.presentedCamera
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["screenRectLiveAudit"] = [
                "scriptOutput": scriptOutput,
                "rects": rects,
                "boxes": boxes,
                "camera": ["zoom": afterCam.zoom, "panX": afterCam.panX, "panY": afterCam.panY],
                "initialCamera": ["zoom": cam.zoom, "panX": cam.panX, "panY": cam.panY],
                "windowCocoaFrame": [
                    "x": Double(offWindow.frame.origin.x),
                    "y": Double(offWindow.frame.origin.y),
                    "w": Double(offWindow.frame.size.width),
                    "h": Double(offWindow.frame.size.height)
                ],
                "primaryScreenMaxY": NSScreen.screens.first.map { Double($0.frame.maxY) } ?? NSNull()
            ] as [String: Any]
            return state

        case "testLobsterSpanRPC":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            if let targetPath = Self.parseCellPath(args["path"]) {
                _ = try workbench.lobsterEngine.handleRPC(method: "GoToPath", args: [targetPath])
                inspectedPath = targetPath
            }
            let rpcMethod = (args["method"] as? String) ?? ""
            let rpcArgs = (args["rpcArgs"] as? [Any]) ?? []
            let rpcResult = try workbench.lobsterEngine.handleRPC(method: rpcMethod, args: rpcArgs)
            let checkPath = inspectedPath ?? []
            let cell = doc.doc.cell(at: checkPath)
            var state = buildStateInspection(inspectedPath: checkPath)
            state["rpcResult"] = rpcResult ?? NSNull()
            state["edited"] = cell?.edited ?? 0
            state["validRuns"] = cell.map { TreeSheetsRichText.validRuns($0) } ?? false
            state["validLinks"] = cell.map { TreeSheetsRichText.validLinks($0) } ?? false
            return state

        case "testBypassMacMenuForFunctionKeys":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let offWindow = NSWindow(
                contentRect: NSRect(x: 80, y: 80, width: 800, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            offWindow.isReleasedWhenClosed = false
            defer { offWindow.close() }

            var delegatedCommands: [String] = []
            let proxy = ClosureMetalCanvasDelegate(
                onActivate: { [weak workbench] activated in
                    if workbench?.activeDocument?.id != activated.id {
                        workbench?.activateDocument(activated, focusCanvas: false)
                    }
                },
                onMutate: { [weak workbench] mutated in
                    workbench?.syncLinkedViews(from: mutated)
                    workbench?.bumpRevision()
                },
                onCommand: { [weak workbench] targetDoc, cmdID, recursive in
                    delegatedCommands.append(cmdID)
                    if workbench?.activeDocument?.id != targetDoc.id {
                        workbench?.activateDocument(targetDoc, focusCanvas: false)
                    }
                    // Avoid spawning external macOS Finder/browser apps for BROWSE/BROWSEF during headless test
                    if cmdID != "BROWSE" && cmdID != "BROWSEF" {
                        workbench?.runCommand(cmdID, recursive: recursive)
                    }
                }
            )
            let canvasView = MetalCanvasView(
                frame: NSRect(x: 0, y: 0, width: 800, height: 600),
                document: doc,
                configuration: workbench.canvasConfiguration(for: doc),
                delegate: proxy
            )
            let textField = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
            let container = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            container.addSubview(canvasView)
            container.addSubview(textField)
            offWindow.contentView = container
            offWindow.makeFirstResponder(canvasView)

            func makeKeyEvent(
                keyCode: UInt16,
                chars: String,
                modifiers: NSEvent.ModifierFlags
            ) -> NSEvent {
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: NSPoint(x: 20, y: 20),
                    modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: offWindow.windowNumber,
                    context: nil,
                    characters: chars,
                    charactersIgnoringModifiers: chars,
                    isARepeat: false,
                    keyCode: keyCode
                )!
            }

            func describe(_ d: TreeSheetsApplicationDelegate.MonitoredKeyDownDisposition) -> String {
                switch d {
                case .passToAppKit: return "passToAppKit"
                case .handledByCustomOrFallbackCommand(let c): return "custom:\(c)"
                case .bypassedMacMenuToCanvas: return "bypassedMacMenuToCanvas"
                case .consumedByModalOrInspector: return "consumedByModalOrInspector"
                }
            }

            // 1. ArrowRight (`.function`, no `.command`) -> bypasses NSMenu & steps across thin border to `[1]`
            doc.reveal([0])
            let arrowRightEv = makeKeyEvent(
                keyCode: 124,
                chars: String(UnicodeScalar(NSRightArrowFunctionKey)!),
                modifiers: [.function, .numericPad]
            )
            let arrowRightShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(arrowRightEv, workbench: workbench)
            let arrowRightRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(arrowRightEv, workbench: workbench, mainWindow: offWindow)
            let afterFirstArrowThinW = doc.doc.selection?.w ?? -1
            let arrowRightRes2 = TreeSheetsApplicationDelegate.processMonitoredKeyDown(arrowRightEv, workbench: workbench, mainWindow: offWindow)
            let afterArrowRightPath = doc.onePath ?? []

            // 2. Home / End / PageUp / PageDown -> all bypass NSMenu
            let homeEv = makeKeyEvent(keyCode: 115, chars: String(UnicodeScalar(NSHomeFunctionKey)!), modifiers: [.function])
            let homeRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(homeEv, workbench: workbench, mainWindow: offWindow)
            let endEv = makeKeyEvent(keyCode: 119, chars: String(UnicodeScalar(NSEndFunctionKey)!), modifiers: [.function])
            let endRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(endEv, workbench: workbench, mainWindow: offWindow)
            let pgUpEv = makeKeyEvent(keyCode: 116, chars: String(UnicodeScalar(NSPageUpFunctionKey)!), modifiers: [.function])
            let pgUpRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(pgUpEv, workbench: workbench, mainWindow: offWindow)
            let pgDnEv = makeKeyEvent(keyCode: 121, chars: String(UnicodeScalar(NSPageDownFunctionKey)!), modifiers: [.function])
            let pgDnRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(pgDnEv, workbench: workbench, mainWindow: offWindow)

            // 3. F2 (`.function`, no `.command`) -> bypasses NSMenu & enters inline editing
            doc.reveal([0])
            let f2Ev = makeKeyEvent(keyCode: 120, chars: String(UnicodeScalar(NSF2FunctionKey)!), modifiers: [.function])
            let f2Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f2Ev, workbench: workbench, mainWindow: offWindow)
            let f2EnteredEdit = (doc.editing != nil)
            doc.finish(cancel: true)

            // 4. F4 & F5 (`.function`, no `.command`) -> bypass NSMenu & route BROWSEF/BROWSE through MetalCanvasView
            let f4Ev = makeKeyEvent(keyCode: 118, chars: String(UnicodeScalar(NSF4FunctionKey)!), modifiers: [.function])
            let f4Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f4Ev, workbench: workbench, mainWindow: offWindow)
            let f5Ev = makeKeyEvent(keyCode: 96, chars: String(UnicodeScalar(NSF5FunctionKey)!), modifiers: [.function])
            let f5Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f5Ev, workbench: workbench, mainWindow: offWindow)

            // 5. F9 (`.function`, no `.command`) -> bypasses NSMenu & wraps cell `[0]` in a new subgrid!
            doc.reveal([0])
            let f9Ev = makeKeyEvent(keyCode: 101, chars: String(UnicodeScalar(NSF9FunctionKey)!), modifiers: [.function])
            let f9Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f9Ev, workbench: workbench, mainWindow: offWindow)
            let f9WrappedHasGrid = (doc.doc.cell(at: [0])?.grid != nil)

            // 6. F10 (`.function`, no `.command`) -> bypasses NSMenu & folds cell `[0]`'s subgrid!
            doc.reveal([0])
            let f10Ev = makeKeyEvent(keyCode: 109, chars: String(UnicodeScalar(NSF10FunctionKey)!), modifiers: [.function])
            let f10Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f10Ev, workbench: workbench, mainWindow: offWindow)
            let f10Folded = (doc.doc.cell(at: [0])?.grid?.folded == true)

            // 7. Command shortcuts (`⌘B` and `⌘F12`) -> do NOT bypass NSMenu!
            let cmdBEv = makeKeyEvent(keyCode: 11, chars: "b", modifiers: [.command])
            let cmdBShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(cmdBEv, workbench: workbench)
            let cmdBRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(cmdBEv, workbench: workbench, mainWindow: offWindow)

            let cmdF12Ev = makeKeyEvent(keyCode: 111, chars: String(UnicodeScalar(NSF12FunctionKey)!), modifiers: [.function, .command])
            let cmdF12ShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(cmdF12Ev, workbench: workbench)
            let cmdF12Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(cmdF12Ev, workbench: workbench, mainWindow: offWindow)

            // 8. Custom user shortcut override (`settings.shortcuts["BOLD"] = "F9"`):
            //    F9 must NOT bypass to default WRAP — it must dispatch the user's custom `BOLD` binding!
            doc.reveal([1])
            let savedShortcuts = workbench.settings.shortcuts
            workbench.settings.shortcuts["BOLD"] = "F9"
            let customF9ShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(f9Ev, workbench: workbench)
            let customF9Res = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f9Ev, workbench: workbench, mainWindow: offWindow)
            let customF9Style = Int(doc.doc.cell(at: [1])?.style ?? 0)
            let customF9Wrapped = (doc.doc.cell(at: [1])?.grid != nil)
            workbench.settings.shortcuts = savedShortcuts

            // 9. Guards: modal dialog, Print Preview, and native `NSTextView` firstResponder all disable bypass!
            workbench.activeDialog = .editNote(initialNote: "guard")
            let modalShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(f2Ev, workbench: workbench)
            let modalRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f2Ev, workbench: workbench, mainWindow: offWindow)
            workbench.activeDialog = nil

            workbench.showPrintPreview = true
            let previewShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(f2Ev, workbench: workbench)
            workbench.showPrintPreview = false

            offWindow.makeFirstResponder(textField)
            let textFieldShouldBypass = TreeSheetsApplicationDelegate.shouldBypassMacMenuForFunctionKey(f2Ev, workbench: workbench)
            let textFieldRes = TreeSheetsApplicationDelegate.processMonitoredKeyDown(f2Ev, workbench: workbench, mainWindow: offWindow)

            var state = buildStateInspection(inspectedPath: nil)
            state["bypassAudit"] = [
                "arrowRightShouldBypass": arrowRightShouldBypass,
                "arrowRightDisposition": describe(arrowRightRes.disposition),
                "arrowRightReturnedNil": arrowRightRes.event == nil,
                "afterFirstArrowThinW": afterFirstArrowThinW,
                "arrowRight2Disposition": describe(arrowRightRes2.disposition),
                "afterArrowRightPath": afterArrowRightPath,
                "homeDisposition": describe(homeRes.disposition),
                "endDisposition": describe(endRes.disposition),
                "pgUpDisposition": describe(pgUpRes.disposition),
                "pgDnDisposition": describe(pgDnRes.disposition),
                "f2Disposition": describe(f2Res.disposition),
                "f2EnteredEdit": f2EnteredEdit,
                "f4Disposition": describe(f4Res.disposition),
                "f5Disposition": describe(f5Res.disposition),
                "delegatedCommands": delegatedCommands,
                "f9Disposition": describe(f9Res.disposition),
                "f9WrappedHasGrid": f9WrappedHasGrid,
                "f10Disposition": describe(f10Res.disposition),
                "f10Folded": f10Folded,
                "cmdBShouldBypass": cmdBShouldBypass,
                "cmdBDisposition": describe(cmdBRes.disposition),
                "cmdBReturnedNonNil": cmdBRes.event != nil,
                "cmdF12ShouldBypass": cmdF12ShouldBypass,
                "cmdF12Disposition": describe(cmdF12Res.disposition),
                "cmdF12ReturnedNonNil": cmdF12Res.event != nil,
                "customF9ShouldBypass": customF9ShouldBypass,
                "customF9Disposition": describe(customF9Res.disposition),
                "customF9Style": customF9Style,
                "customF9Wrapped": customF9Wrapped,
                "modalShouldBypass": modalShouldBypass,
                "modalDisposition": describe(modalRes.disposition),
                "previewShouldBypass": previewShouldBypass,
                "textFieldShouldBypass": textFieldShouldBypass,
                "textFieldDisposition": describe(textFieldRes.disposition)
            ] as [String: Any]
            return state

        case "setTransitionDurationScale":
            let requestedScale: Double
            if let num = args["scale"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID(), num.doubleValue.isFinite {
                requestedScale = num.doubleValue
            } else if let presetRaw = (args["preset"] as? String) ?? (args["scale"] as? String),
                      let preset = HierarchyTransitionSpeedPreset(rawValue: presetRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                requestedScale = preset.durationScale
            } else {
                throw TreeSheetsError.invalidDimensions("Missing numeric 'scale' or preset ('fast'|'smooth'|'cinematic').")
            }
            let applied = workbench.setHierarchyTransitionDurationScale(requestedScale)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["appliedTransitionDurationScale"] = applied
            return state

        case "applyThemePlugin":
            guard let themeID = args["id"] as? String, !themeID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing theme plugin 'id'.")
            }
            let applied = workbench.applyThemePlugin(id: themeID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["appliedTheme"] = applied
            return state

        case "updateUserThemeColors":
            let themeID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !themeID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing theme plugin 'id'.")
            }
            let applyImmediately = (args["applyImmediately"] as? Bool) ?? true
            let colorSource = (args["colors"] as? [String: Any]) ?? args
            var draft = workbench.allThemePlugins.first(where: { $0.id == themeID })?.colors ?? .defaults

            func parseColorArg(_ key: String) throws -> UInt32? {
                guard let raw = colorSource[key] else { return nil }
                if let hex = raw as? String {
                    let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let parsed = TreeSheetsColor.fromCSSHex(trimmed) else {
                        throw TreeSheetsError.invalidDimensions("Invalid CSS hex color '\(hex)' for '\(key)'.")
                    }
                    return parsed
                }
                if let num = raw as? NSNumber {
                    return num.uint32Value & 0xffffff
                }
                throw TreeSheetsError.invalidDimensions("Invalid color value for '\(key)'.")
            }

            if let v = try parseColorArg("cursorColor") { draft.cursorColor = v }
            if let v = try parseColorArg("hoverShadowColor") { draft.hoverShadowColor = v }
            if let v = try parseColorArg("searchColor") { draft.searchColor = v }
            if let v = try parseColorArg("linkColor") { draft.linkColor = v }
            if let v = try parseColorArg("operationColor") { draft.operationColor = v }
            if let v = try parseColorArg("varAssignColor") { draft.varAssignColor = v }
            if let v = try parseColorArg("varReadColor") { draft.varReadColor = v }
            if let v = try parseColorArg("viewColor") { draft.viewColor = v }
            if let v = try parseColorArg("customColor") { draft.customColor = v }

            let updated = try workbench.updateUserThemePluginColors(
                pluginID: themeID,
                colors: draft,
                applyImmediately: applyImmediately
            )
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["updatedTheme"] = [
                "id": updated.id,
                "displayName": updated.displayName,
                "manifestURL": updated.manifestURL?.path ?? NSNull(),
                "colorsHex": [
                    "cursorColor": TreeSheetsColor.cssHex(updated.colors.cursorColor),
                    "hoverShadowColor": TreeSheetsColor.cssHex(updated.colors.hoverShadowColor),
                    "searchColor": TreeSheetsColor.cssHex(updated.colors.searchColor),
                    "linkColor": TreeSheetsColor.cssHex(updated.colors.linkColor),
                    "operationColor": TreeSheetsColor.cssHex(updated.colors.operationColor),
                    "varAssignColor": TreeSheetsColor.cssHex(updated.colors.varAssignColor),
                    "varReadColor": TreeSheetsColor.cssHex(updated.colors.varReadColor),
                    "viewColor": TreeSheetsColor.cssHex(updated.colors.viewColor),
                    "customColor": TreeSheetsColor.cssHex(updated.colors.customColor)
                ]
            ] as [String: Any]
            return state

        case "updateUserTransitionSettings":
            let transitionID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transitionID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing transition plugin 'id'.")
            }
            let currentPlugin = HierarchyTransitionRegistry.shared.allPlugins.first { $0.id == transitionID }
            let displayName: String
            if let explicitName = args["displayName"] as? String {
                displayName = explicitName
            } else if args["displayName"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'displayName' value.")
            } else {
                displayName = currentPlugin?.displayName ?? transitionID
            }

            let duration: TimeInterval
            if let num = args["duration"] as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
                duration = num.doubleValue
            } else if args["duration"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid numeric 'duration' value.")
            } else {
                duration = currentPlugin?.defaultDuration ?? 0.30
            }

            let basePreset: String
            if let explicitPreset = args["basePreset"] as? String {
                basePreset = explicitPreset
            } else if args["basePreset"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'basePreset' value.")
            } else {
                basePreset = (currentPlugin as? CustomMetalTransitionPlugin)?.basePlugin.id ?? SmoothCameraZoomTransitionPlugin.pluginID
            }

            let respectsReduceMotion: Bool
            if let explicitBool = args["respectsReduceMotion"] as? Bool {
                respectsReduceMotion = explicitBool
            } else if args["respectsReduceMotion"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid boolean 'respectsReduceMotion' value.")
            } else {
                respectsReduceMotion = currentPlugin?.respectsReduceMotionByFallingBackToCrossfade ?? true
            }

            let updated = try workbench.updateUserTransitionPluginSettings(
                pluginID: transitionID,
                displayName: displayName,
                duration: duration,
                basePreset: basePreset,
                respectsReduceMotion: respectsReduceMotion
            )
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["updatedTransition"] = [
                "id": updated.id,
                "displayName": updated.displayName,
                "duration": updated.duration,
                "durationMs": Int((updated.duration * 1000.0).rounded()),
                "basePreset": updated.basePreset,
                "respectsReduceMotion": updated.respectsReduceMotion,
                "manifestURL": updated.manifestURL.path
            ] as [String: Any]
            return state

        case "updateUserScriptMetadata":
            let scriptID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script plugin 'id'.")
            }
            let currentPlugin = workbench.loadedScriptPlugins.first { $0.id == scriptID }
            let displayName: String
            if let explicitName = args["displayName"] as? String {
                displayName = explicitName
            } else if args["displayName"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'displayName' value.")
            } else {
                displayName = currentPlugin?.displayName ?? scriptID
            }

            let description: String
            if let explicitDesc = args["description"] as? String {
                description = explicitDesc
            } else if args["description"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'description' value.")
            } else {
                description = currentPlugin?.descriptionText ?? ""
            }

            let author: String
            if let explicitAuthor = args["author"] as? String {
                author = explicitAuthor
            } else if args["author"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'author' value.")
            } else {
                author = currentPlugin?.author ?? ""
            }

            let version: String
            if let explicitVersion = args["version"] as? String {
                version = explicitVersion
            } else if args["version"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid 'version' value.")
            } else {
                version = currentPlugin?.version ?? ""
            }

            let updated = try workbench.updateUserScriptPluginMetadata(
                pluginID: scriptID,
                displayName: displayName,
                description: description,
                author: author,
                version: version
            )
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["updatedScript"] = [
                "id": updated.id,
                "displayName": updated.displayName,
                "description": updated.description,
                "author": updated.author,
                "version": updated.version,
                "manifestURL": updated.manifestURL.path
            ] as [String: Any]
            return state

        case "readUserTransitionShaderSource":
            let transitionID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transitionID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing transition plugin 'id'.")
            }
            let loaded = try workbench.readUserTransitionShaderSource(pluginID: transitionID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["shaderSource"] = [
                "id": transitionID,
                "url": loaded.url.path,
                "entryPoint": loaded.entryPoint,
                "source": loaded.source,
                "compileError": workbench.pluginShaderErrorsByID[transitionID] ?? NSNull()
            ] as [String: Any]
            return state

        case "updateUserTransitionShaderSource":
            let transitionID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !transitionID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing transition plugin 'id'.")
            }
            guard let source = args["source"] as? String else {
                throw TreeSheetsError.invalidDimensions("Missing string 'source' for transition shader.")
            }
            let compileError = try workbench.updateUserTransitionShaderSource(
                pluginID: transitionID,
                source: source
            )
            let resolvedURL = (try? workbench.readUserTransitionShaderSource(pluginID: transitionID).url.path)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["updatedShader"] = [
                "id": transitionID,
                "url": resolvedURL ?? NSNull(),
                "compileError": compileError ?? NSNull(),
                "ok": compileError == nil
            ] as [String: Any]
            return state

        case "readUserScriptSource":
            let scriptID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script plugin 'id'.")
            }
            let loaded = try workbench.readUserScriptSource(pluginID: scriptID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["scriptSource"] = [
                "id": scriptID,
                "url": loaded.url.path,
                "source": loaded.source
            ] as [String: Any]
            return state

        case "updateUserScriptSource":
            let scriptID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !scriptID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script plugin 'id'.")
            }
            guard let source = args["source"] as? String else {
                throw TreeSheetsError.invalidDimensions("Missing string 'source' for script plugin.")
            }
            let runImmediately: Bool
            if let explicitRun = args["runImmediately"] as? Bool {
                runImmediately = explicitRun
            } else if args["runImmediately"] != nil {
                throw TreeSheetsError.invalidDimensions("Invalid boolean 'runImmediately' value.")
            } else {
                runImmediately = false
            }
            let savedURL = try workbench.updateUserScriptSource(
                pluginID: scriptID,
                source: source,
                runImmediately: false
            )
            var scriptOutput: String? = nil
            if runImmediately {
                scriptOutput = try await workbench.runScriptPlugin(id: scriptID)
                workbench.bumpRevision()
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["updatedScriptSource"] = [
                "id": scriptID,
                "url": savedURL.path,
                "ranImmediately": runImmediately,
                "scriptResult": scriptOutput ?? NSNull()
            ] as [String: Any]
            return state

        case "openCustomizeShortcutsForPlugin":
            let resolvedCommandID: String?
            if let explicitCmd = (args["commandID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !explicitCmd.isEmpty {
                if explicitCmd.hasPrefix("pluginscript:") {
                    let scriptID = String(explicitCmd.dropFirst("pluginscript:".count))
                    if !workbench.isScriptPluginEnabled(scriptID) {
                        throw TreeSheetsError.invalidDimensions("Script plugin '\(scriptID)' is disabled.")
                    }
                }
                resolvedCommandID = explicitCmd
            } else if let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      let rawID = ((args["id"] as? String) ?? (args["pluginID"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !rawID.isEmpty {
                switch rawKind {
                case "transition":
                    resolvedCommandID = "transition:\(rawID)"
                case "script":
                    guard workbench.isScriptPluginEnabled(rawID) else {
                        throw TreeSheetsError.invalidDimensions("Script plugin '\(rawID)' is disabled.")
                    }
                    resolvedCommandID = "pluginscript:\(rawID)"
                case "theme":
                    resolvedCommandID = "theme:\(rawID)"
                default:
                    throw TreeSheetsError.invalidDimensions("Unsupported plugin kind '\(rawKind)'.")
                }
            } else {
                resolvedCommandID = nil
            }
            workbench.openCustomizeShortcuts(forCommandID: resolvedCommandID)
            return buildStateInspection(inspectedPath: inspectedPath)

        case "resetThemeColors":
            workbench.resetThemeColorsToClassic()
            return buildStateInspection(inspectedPath: inspectedPath)

        case "installStarterPlugins":
            let report = workbench.installStarterSamplePlugins()
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["starterCreatedFiles"] = report.createdFiles
            state["starterSkippedFiles"] = report.skippedFiles
            return state

        case "createUserPlugin":
            guard let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = UserPluginKind(rawValue: rawKind) else {
                throw TreeSheetsError.invalidDimensions("Missing or invalid plugin 'kind' ('transition'|'script'|'theme').")
            }
            let displayName = (args["displayName"] as? String) ?? ""
            let pluginIDArg: String?
            if let explicitID = args["pluginID"] as? String {
                pluginIDArg = explicitID
            } else if let explicitID = args["id"] as? String {
                pluginIDArg = explicitID
            } else {
                pluginIDArg = nil
            }
            let description = (args["description"] as? String) ?? ""
            let author = (args["author"] as? String) ?? ""
            let activateImmediately = (args["activateImmediately"] as? Bool) ?? false

            let created = try workbench.createUserPlugin(
                kind: kind,
                displayName: displayName,
                pluginID: pluginIDArg,
                description: description,
                author: author,
                activateImmediately: activateImmediately
            )

            var directShaderValidationError: Any = NSNull()
            if created.kind == .transition,
               let shaderURL = created.assetURL,
               let shaderSource = try? String(contentsOf: shaderURL, encoding: .utf8) {
                if let err = TreeSheetsMetalShaders.validateCustomTransitionShader(
                    source: shaderSource,
                    entryPoint: HierarchyTransitionPluginLoader.scaffoldTransitionFragmentFunctionName
                ) {
                    directShaderValidationError = err
                }
            }

            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["createdPlugin"] = [
                "kind": created.kind.rawValue,
                "id": created.id,
                "displayName": created.displayName,
                "directoryPath": created.directoryURL.path,
                "manifestPath": created.manifestURL.path,
                "assetPath": created.assetURL?.path ?? NSNull(),
                "createdFiles": created.createdFiles,
                "directShaderValidationError": directShaderValidationError
            ] as [String: Any]
            return state

        case "duplicateBuiltInPlugin":
            guard let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = UserPluginKind(rawValue: rawKind) else {
                throw TreeSheetsError.invalidDimensions("Missing or invalid plugin 'kind' ('transition'|'theme').")
            }
            let sourceID = ((args["sourceID"] as? String) ?? (args["id"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sourceID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing built-in plugin 'sourceID'.")
            }
            let duplicated = try workbench.duplicateBuiltInPlugin(kind: kind, sourceID: sourceID)
            var directShaderValidationError: Any = NSNull()
            if duplicated.kind == .transition,
               let shaderURL = duplicated.assetURL,
               let shaderSource = try? String(contentsOf: shaderURL, encoding: .utf8) {
                let plugin = HierarchyTransitionRegistry.shared.plugin(for: duplicated.id)
                if let err = TreeSheetsMetalShaders.validateCustomTransitionShader(
                    source: shaderSource,
                    entryPoint: plugin.customFragmentFunctionName
                ) {
                    directShaderValidationError = err
                }
            }
            let primaryEditableURL = workbench.primaryEditableFileURL(for: duplicated.id, kind: duplicated.kind)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["duplicatedPlugin"] = [
                "kind": duplicated.kind.rawValue,
                "id": duplicated.id,
                "displayName": duplicated.displayName,
                "directoryPath": duplicated.directoryURL.path,
                "manifestPath": duplicated.manifestURL.path,
                "assetPath": duplicated.assetURL?.path ?? NSNull(),
                "createdFiles": duplicated.createdFiles,
                "primaryEditableFilePath": primaryEditableURL?.path ?? NSNull(),
                "directShaderValidationError": directShaderValidationError
            ] as [String: Any]
            return state

        case "duplicateUserPlugin":
            guard let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = UserPluginKind(rawValue: rawKind) else {
                throw TreeSheetsError.invalidDimensions("Missing or invalid plugin 'kind' ('transition'|'script'|'theme').")
            }
            let sourceID = ((args["sourceID"] as? String) ?? (args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sourceID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing user plugin 'sourceID'.")
            }
            let duplicated = try workbench.duplicateUserPlugin(kind: kind, sourceID: sourceID)
            var directShaderValidationError: Any = NSNull()
            if duplicated.kind == .transition,
               let shaderURL = duplicated.assetURL,
               let shaderSource = try? String(contentsOf: shaderURL, encoding: .utf8) {
                let plugin = HierarchyTransitionRegistry.shared.plugin(for: duplicated.id)
                if let err = TreeSheetsMetalShaders.validateCustomTransitionShader(
                    source: shaderSource,
                    entryPoint: plugin.customFragmentFunctionName
                ) {
                    directShaderValidationError = err
                }
            }
            let primaryEditableURL = workbench.primaryEditableFileURL(for: duplicated.id, kind: duplicated.kind)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["duplicatedPlugin"] = [
                "kind": duplicated.kind.rawValue,
                "id": duplicated.id,
                "displayName": duplicated.displayName,
                "directoryPath": duplicated.directoryURL.path,
                "manifestPath": duplicated.manifestURL.path,
                "assetPath": duplicated.assetURL?.path ?? NSNull(),
                "createdFiles": duplicated.createdFiles,
                "primaryEditableFilePath": primaryEditableURL?.path ?? NSNull(),
                "directShaderValidationError": directShaderValidationError
            ] as [String: Any]
            return state

        case "inspectLaunchConfiguration":
            let cliArgs = (args["arguments"] as? [String]) ?? []
            let execURL: URL?
            if let execPath = args["executablePath"] as? String, !execPath.isEmpty {
                execURL = URL(fileURLWithPath: execPath)
            } else if args["executablePath"] is NSNull {
                execURL = nil
            } else {
                execURL = Bundle.main.executableURL ?? CommandLine.arguments.first.map { URL(fileURLWithPath: $0) }
            }
            let cwdURL: URL?
            if let cwdPath = args["currentDirectoryPath"] as? String, !cwdPath.isEmpty {
                cwdURL = URL(fileURLWithPath: cwdPath, isDirectory: true)
            } else {
                cwdURL = nil
            }
            let parsed = LaunchConfiguration.parse(
                arguments: cliArgs,
                executableURL: execURL,
                currentDirectoryURL: cwdURL
            )
            let defaultPortable = LaunchConfiguration.defaultPortableDirectory(
                executableURL: execURL,
                currentDirectoryURL: cwdURL
            )
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["parsedLaunchConfiguration"] = [
                "portable": parsed.portable,
                "isolated": parsed.isolated,
                "minimized": parsed.minimized,
                "headless": parsed.headless,
                "showVersion": parsed.showVersion,
                "showHelp": parsed.showHelp,
                "dumpBuiltins": parsed.dumpBuiltins,
                "userDataDirectory": parsed.userDataDirectory.path,
                "defaultPortableDirectory": defaultPortable.path
            ] as [String: Any]
            return state

        case "resolvePluginSourceFile":
            guard let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = UserPluginKind(rawValue: rawKind) else {
                throw TreeSheetsError.invalidDimensions("Missing or invalid plugin 'kind' ('transition'|'script'|'theme').")
            }
            let pluginID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let resolved = workbench.primaryEditableFileURL(for: pluginID, kind: kind)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["primaryEditableFilePath"] = resolved?.path ?? NSNull()
            return state

        case "openPluginSourceFileInEditor":
            guard let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  let kind = UserPluginKind(rawValue: rawKind) else {
                throw TreeSheetsError.invalidDimensions("Missing or invalid plugin 'kind' ('transition'|'script'|'theme').")
            }
            let pluginID = ((args["id"] as? String) ?? (args["pluginID"] as? String) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pluginID.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let opened = workbench.openPluginSourceFileInEditor(pluginID: pluginID, kind: kind)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["openedFilePath"] = opened?.path ?? NSNull()
            state["lastEditedPluginSourceFilePath"] = workbench.lastEditedPluginSourceFileURL?.path ?? NSNull()
            return state

        case "sanitizedPluginID":
            var state = buildStateInspection(inspectedPath: inspectedPath)
            if let inputs = args["inputs"] as? [String] {
                state["sanitizedIDs"] = inputs.map { PluginScaffolder.sanitizedPluginID(from: $0) }
            }
            if let single = args["displayName"] as? String {
                state["sanitizedID"] = PluginScaffolder.sanitizedPluginID(from: single)
            }
            return state

        case "importPanelAllowedContentTypes":
            let commands = (args["commands"] as? [String])
                ?? [(args["commandID"] as? String) ?? "IMPXML"]
            var typesByCommand: [String: [String]] = [:]
            for cmd in commands {
                typesByCommand[cmd] = WorkbenchState.importPanelAllowedContentTypes(for: cmd).map(\.identifier)
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["allowedContentTypesByCommand"] = typesByCommand
            state["importPrompt"] = workbench.localization.tr("Please select file(s) to import:")
            return state

        case "inspectSpatialMinimap":
            guard let doc = workbench.activeDocument else {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let viewPath = doc.doc.view
            guard let currentChildIdx = viewPath.last else {
                throw TreeSheetsError.invalidDimensions("Spatial minimap requires zoomed view (depth > 0).")
            }
            let parentPath = Array(viewPath.dropLast())
            guard let parentGrid = doc.doc.cell(at: parentPath)?.grid,
                  parentGrid.cols > 0,
                  parentGrid.rows > 0 else {
                throw TreeSheetsError.invalidDimensions("Parent grid unavailable.")
            }
            let hoveredIdx = (args["hoveredCellIndex"] as? NSNumber)?.intValue
            let evaluated = doc.evaluatedFormulas(variables: workbench.variables(for: doc))
            let cellFallbackTemplate = workbench.localization.tr("Cell (%c, %r)")
            let parentTitle: String = {
                if parentPath.isEmpty {
                    return workbench.localization.tr("Overview")
                }
                let rawText = (evaluated[parentPath] ?? doc.doc.cell(at: parentPath)?.text ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let firstLine = rawText.components(separatedBy: .newlines).first ?? ""
                return firstLine.isEmpty ? workbench.localization.tr("Overview") : firstLine
            }()
            let curCol = currentChildIdx % parentGrid.cols
            let curRow = currentChildIdx / parentGrid.cols
            let header = SpatialMinimapHelper.headerState(
                parentTitle: parentTitle,
                currentRow: curRow,
                currentCol: curCol,
                hoveredCellIndex: hoveredIdx,
                parentGrid: parentGrid,
                parentPath: parentPath,
                evaluatedFormulas: evaluated,
                cellFallbackTemplate: cellFallbackTemplate
            )
            let docBG = doc.doc.root.background
            let tiles: [[String: Any]] = parentGrid.cells.enumerated().map { idx, cell in
                let isCurrent = (idx == currentChildIdx)
                let hasSubgrid = (cell.grid != nil && !(cell.grid?.cells.isEmpty ?? true))
                let isHovered = (hoveredIdx == idx)
                let tint = SpatialMinimapHelper.tileTint(
                    cellBackground: cell.background,
                    documentBackground: docBG,
                    isCurrent: isCurrent,
                    hasSubgrid: hasSubgrid,
                    isHovered: isHovered
                )
                let tintDict: Any = tint.map {
                    [
                        "red": $0.red,
                        "green": $0.green,
                        "blue": $0.blue,
                        "opacity": $0.opacity
                    ] as [String: Any]
                } ?? NSNull()
                let title = SpatialMinimapHelper.singleLineTitle(
                    forCellIndex: idx,
                    in: parentGrid,
                    parentPath: parentPath,
                    evaluatedFormulas: evaluated,
                    cellFallbackTemplate: cellFallbackTemplate
                )
                return [
                    "index": idx,
                    "title": title,
                    "isCurrent": isCurrent,
                    "hasSubgrid": hasSubgrid,
                    "isHovered": isHovered,
                    "background": Int(cell.background & 0xFFFFFF),
                    "tint": tintDict
                ]
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["spatialMinimap"] = [
                "documentBackground": Int(docBG & 0xFFFFFF),
                "header": [
                    "symbol": header.symbol,
                    "title": header.title,
                    "coordText": header.coordText,
                    "isHoverPreview": header.isHoverPreview
                ] as [String: Any],
                "tiles": tiles
            ] as [String: Any]
            return state

        case "installPlugin":
            let rawPath = (args["path"] as? String) ?? (args["from"] as? String) ?? (args["url"] as? String) ?? ""
            let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin source 'path'.")
            }
            let sourceURL = URL(fileURLWithPath: trimmedPath).standardizedFileURL
            do {
                let report = try workbench.installPluginBundle(from: sourceURL, emitStatus: true)
                var state = buildStateInspection(inspectedPath: inspectedPath)
                if let first = report.restoredPlugins.first, report.restoredPlugins.count == 1 {
                    state["installedPlugin"] = [
                        "kind": first.kind.rawValue,
                        "id": first.id,
                        "displayName": first.displayName,
                        "destinationDirectory": first.destinationDirectory.path,
                        "manifestPath": first.manifestURL.path,
                        "copiedFiles": first.copiedFiles,
                        "didOverwriteExisting": first.didOverwriteExisting
                    ] as [String: Any]
                }
                state["restoredPluginPack"] = [
                    "restoredCount": report.restoredPlugins.count,
                    "installedCount": report.installedCount,
                    "upgradedCount": report.upgradedCount,
                    "restoredPlugins": report.restoredPlugins.map { installed -> [String: Any] in
                        [
                            "kind": installed.kind.rawValue,
                            "id": installed.id,
                            "displayName": installed.displayName,
                            "destinationDirectory": installed.destinationDirectory.path,
                            "manifestPath": installed.manifestURL.path,
                            "copiedFiles": installed.copiedFiles,
                            "didOverwriteExisting": installed.didOverwriteExisting
                        ]
                    }
                ] as [String: Any]
                return state
            } catch {
                workbench.statusMessage = workbench.localization.tr("Plugin install failed: %s")
                    .replacingOccurrences(of: "%s", with: error.localizedDescription)
                workbench.bumpRevision()
                throw error
            }

        case "restoreUserPluginsBackup":
            let rawPath = (args["path"] as? String) ?? (args["from"] as? String) ?? (args["url"] as? String) ?? ""
            let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing backup archive 'path'.")
            }
            let archiveURL = URL(fileURLWithPath: trimmedPath).standardizedFileURL
            do {
                guard let report = try workbench.restoreUserPluginsBackup(from: archiveURL, emitStatus: true) else {
                    throw TreeSheetsError.scriptError("Plugin backup restore cancelled.")
                }
                var state = buildStateInspection(inspectedPath: inspectedPath)
                state["restoredPluginPack"] = [
                    "restoredCount": report.restoredPlugins.count,
                    "installedCount": report.installedCount,
                    "upgradedCount": report.upgradedCount,
                    "restoredPlugins": report.restoredPlugins.map { installed -> [String: Any] in
                        [
                            "kind": installed.kind.rawValue,
                            "id": installed.id,
                            "displayName": installed.displayName,
                            "destinationDirectory": installed.destinationDirectory.path,
                            "manifestPath": installed.manifestURL.path,
                            "copiedFiles": installed.copiedFiles,
                            "didOverwriteExisting": installed.didOverwriteExisting
                        ]
                    }
                ] as [String: Any]
                return state
            } catch {
                workbench.statusMessage = workbench.localization.tr("Plugin install failed: %s")
                    .replacingOccurrences(of: "%s", with: error.localizedDescription)
                workbench.bumpRevision()
                throw error
            }

        case "exportUserPlugin":
            guard let kind = args["kind"] as? String, !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'kind' ('transition'|'script'|'theme').")
            }
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let rawPath = (args["path"] as? String) ?? (args["to"] as? String) ?? ""
            let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing destination archive 'path'.")
            }
            let destURL = URL(fileURLWithPath: trimmedPath).standardizedFileURL
            let exported = try workbench.exportUserPlugin(kind: kind, id: pluginID, to: destURL)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["exportedPlugin"] = [
                "kind": exported.kind.rawValue,
                "id": exported.pluginID,
                "displayName": exported.displayName,
                "archivePath": exported.archiveURL.path,
                "archivedFiles": exported.archivedFiles
            ] as [String: Any]
            return state

        case "exportAllUserPlugins":
            let rawPath = (args["path"] as? String) ?? (args["to"] as? String) ?? ""
            let trimmedPath = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing destination backup archive 'path'.")
            }
            let destURL = URL(fileURLWithPath: trimmedPath).standardizedFileURL
            guard let report = try workbench.exportAllUserPlugins(to: destURL) else {
                throw TreeSheetsError.scriptError("Plugin backup cancelled.")
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["exportedPluginPack"] = [
                "archivePath": report.archiveURL.path,
                "pluginCount": report.pluginCount,
                "archivedFiles": report.archivedFiles,
                "skippedEntries": report.skippedEntries
            ] as [String: Any]
            return state

        case "filterPluginManager":
            let rawCat = ((args["category"] as? String) ?? "all")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let selectedCategory = PluginManagerFilterCategory(rawValue: rawCat) ?? .all
            let query = (args["query"] as? String) ?? ""
            let eval = workbench.pluginManagerFilterEvaluation(category: selectedCategory, query: query)
            let visibleCats = PluginManagerFilterCategory.visibleCategories(errorCount: eval.totalCounts.errors)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["selectedCategory"] = selectedCategory.rawValue
            state["effectiveCategory"] = eval.effectiveCategory.rawValue
            state["query"] = query
            state["counts"] = [
                "all": eval.totalCounts.all,
                "transitions": eval.totalCounts.transitions,
                "scripts": eval.totalCounts.scripts,
                "themes": eval.totalCounts.themes,
                "errors": eval.totalCounts.errors
            ] as [String: Any]
            state["visibleCategories"] = visibleCats.map { cat -> [String: Any] in
                [
                    "id": cat.rawValue,
                    "label": workbench.localization.tr(cat.titleKey),
                    "count": eval.totalCounts.count(for: cat)
                ]
            }
            state["transitionIDs"] = eval.filteredTransitions.map(\.id)
            state["scriptIDs"] = eval.filteredScripts.map(\.id)
            state["themeIDs"] = eval.filteredThemes.map(\.id)
            state["diagnostics"] = eval.filteredDiagnostics
            state["showsTransitionsSection"] = eval.showsTransitionsSection
            state["showsScriptsSection"] = eval.showsScriptsSection
            state["showsThemesSection"] = eval.showsThemesSection
            state["showsDiagnosticsSection"] = eval.showsDiagnosticsSection
            state["isEmptyResult"] = eval.isEmptyResult
            return state

        case "isCommandChecked":
            guard let cmdID = args["id"] as? String, !cmdID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing command 'id'.")
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["commandID"] = cmdID
            state["checked"] = workbench.isCommandChecked(cmdID)
            return state

        case "uninstallUserPlugin":
            if let rawManifestPath = (args["manifestPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawManifestPath.isEmpty {
                let targetURL = URL(fileURLWithPath: rawManifestPath)
                let kindArg = (args["kind"] as? String).flatMap { PluginKind(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
                let idArg = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let result = try workbench.uninstallUserPlugin(
                    manifestURL: targetURL,
                    kind: kindArg,
                    pluginID: idArg
                )
                var state = buildStateInspection(inspectedPath: inspectedPath)
                state["removedPaths"] = result.removedURLs.map(\.path)
                state["removedContainingDirectory"] = result.removedContainingDirectory
                return state
            }
            guard let kind = args["kind"] as? String, !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'kind' ('transition'|'script'|'theme').")
            }
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let result = try workbench.uninstallUserPlugin(kind: kind, id: pluginID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["removedPaths"] = result.removedURLs.map(\.path)
            state["removedContainingDirectory"] = result.removedContainingDirectory
            return state

        case "userPluginManifestURL":
            guard let kind = args["kind"] as? String, !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'kind' ('transition'|'script'|'theme').")
            }
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let manifestURL = workbench.userPluginManifestURL(kind: kind, id: pluginID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["manifestURL"] = manifestURL?.path ?? NSNull()
            return state

        case "revealUserPluginInFinder":
            guard let kind = args["kind"] as? String, !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'kind' ('transition'|'script'|'theme').")
            }
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing plugin 'id'.")
            }
            let revealed = workbench.revealUserPluginInFinder(kind: kind, id: pluginID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["revealedManifestURL"] = revealed?.path ?? NSNull()
            return state

        case "previewTransitionPlugin":
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing transition plugin 'id'.")
            }
            let started = workbench.previewTransitionPlugin(id: pluginID)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["previewStarted"] = started
            return state

        case "startPluginWatcher":
            let debounceMs: Double
            if let ms = args["debounceMs"] as? NSNumber, CFGetTypeID(ms) != CFBooleanGetTypeID(), ms.doubleValue.isFinite {
                debounceMs = max(20.0, ms.doubleValue)
            } else {
                debounceMs = 150.0
            }
            workbench.startPluginDirectoryWatcher(debounceInterval: debounceMs / 1000.0)
            return buildStateInspection(inspectedPath: inspectedPath)

        case "stopPluginWatcher":
            workbench.stopPluginDirectoryWatcher()
            return buildStateInspection(inspectedPath: inspectedPath)

        case "triggerPluginWatcherScan":
            let changed = workbench.triggerPluginWatcherScanNow()
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["watcherDetectedChange"] = changed
            return state

        case "applyFontDialog":
            let defaultFixed: Bool
            if case .fontPrompt(let activeFixed) = workbench.activeDialog {
                defaultFixed = activeFixed
            } else {
                defaultFixed = false
            }
            let isFixed = (args["isFixedFont"] as? Bool) ?? (args["fixed"] as? Bool) ?? defaultFixed
            let family = (args["font"] as? String) ?? (args["fontFamily"] as? String)
            let pointSize: Int
            if let num = (args["size"] as? NSNumber) ?? (args["pointSize"] as? NSNumber),
               CFGetTypeID(num) != CFBooleanGetTypeID(),
               num.doubleValue.isFinite {
                pointSize = Int(num.doubleValue.rounded())
            } else {
                pointSize = Int(workbench.settings.viewOptions.baseSize.rounded())
            }
            let didChange = workbench.applyFontSettings(isFixedFont: isFixed, fontFamily: family, pointSize: pointSize)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["didChangeFont"] = didChange
            return state

        case "cancelFontDialog":
            workbench.cancelFontDialog()
            return buildStateInspection(inspectedPath: inspectedPath)

        case "toggleScriptPlugin":
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script plugin 'id'.")
            }
            let trimmedID = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
            let nextEnabled: Bool
            if let explicit = args["enabled"] as? Bool {
                workbench.setScriptPluginEnabled(trimmedID, enabled: explicit)
                nextEnabled = explicit
            } else {
                nextEnabled = workbench.toggleScriptPlugin(id: trimmedID)
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["toggledPluginID"] = trimmedID
            state["enabled"] = nextEnabled
            return state

        case "jumpToSiblingInMinimap":
            let childIdx = (args["childIndex"] as? NSNumber)?.intValue
                ?? (args["index"] as? NSNumber)?.intValue
                ?? -1
            let jumped = workbench.jumpToSiblingCellInParentGrid(childIndex: childIdx)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["jumped"] = jumped
            return state

        case "stepSiblingSubgrid":
            let delta = (args["delta"] as? NSNumber)?.intValue ?? 1
            let stepped = workbench.stepSiblingSubgrid(delta: delta)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["stepped"] = stepped
            return state

        case "quickJumpEntries":
            let query = (args["query"] as? String) ?? ""
            let isCommandQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
            let doc = workbench.activeDocument
            if !isCommandQuery && doc == nil {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let maxEntries = (args["maxEntries"] as? NSNumber)?.intValue ?? WorkbenchState.quickJumpMaxEntries
            let start = CFAbsoluteTimeGetCurrent()
            let entries = workbench.quickJumpEntries(for: doc, query: query, maxEntries: maxEntries)
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["query"] = query
            state["isCommandMode"] = isCommandQuery
            state["elapsedMs"] = elapsedMs
            state["entryCount"] = entries.count
            state["entries"] = Self.serializeQuickJumpEntries(entries)
            return state

        case "executeQuickJumpEntry":
            let query = (args["query"] as? String) ?? ">"
            let isCommandQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
            let doc = workbench.activeDocument
            if !isCommandQuery && doc == nil {
                throw TreeSheetsError.scriptError("No document open.")
            }
            let maxEntries = (args["maxEntries"] as? NSNumber)?.intValue ?? WorkbenchState.quickJumpMaxEntries
            let entries = workbench.quickJumpEntries(for: doc, query: query, maxEntries: maxEntries)
            let targetEntry: QuickJumpOutlineEntry?
            if let cmdID = (args["commandID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !cmdID.isEmpty {
                targetEntry = entries.first(where: { $0.commandID == cmdID })
            } else if let entryID = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !entryID.isEmpty {
                targetEntry = entries.first(where: { $0.id == entryID })
            } else {
                let idx = (args["index"] as? NSNumber)?.intValue ?? 0
                targetEntry = (idx >= 0 && idx < entries.count) ? entries[idx] : nil
            }
            let previousScriptTask = workbench.activeScriptPluginTask
            let executed: Bool
            if let entry = targetEntry {
                executed = workbench.executeQuickJumpEntry(entry, in: doc)
            } else {
                executed = false
            }
            if let spawnedTask = workbench.activeScriptPluginTask, spawnedTask != previousScriptTask {
                await spawnedTask.value
            }
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["executed"] = executed
            if let entry = targetEntry {
                state["entry"] = Self.serializeQuickJumpEntries([entry]).first ?? [:]
            }
            return state

        case "pruneMissingTemplates":
            let beforeCount = workbench.settings.templates.count
            let remaining = workbench.pruneMissingTemplates()
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["prunedCount"] = max(0, beforeCount - remaining.count)
            state["templates"] = remaining
            return state

        case "jumpToOutlinePath":
            func parseCellPathArg(_ value: Any?) -> CellPath? {
                if let rawArray = value as? [Any] {
                    return rawArray.compactMap { ($0 as? NSNumber)?.intValue ?? ($0 as? Int) }
                } else if let pathStr = value as? String {
                    let trimmed = pathStr.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? [] : trimmed.split(separator: ".").compactMap { Int($0) }
                }
                return nil
            }
            let targetCellPath = parseCellPathArg(args["targetCellPath"] ?? args["cellPath"])
            let explicitViewPath = parseCellPathArg(args["path"] ?? args["targetViewPath"])
            let targetPath: CellPath
            if let explicitViewPath {
                targetPath = explicitViewPath
            } else if let targetCellPath {
                if let cell = workbench.activeDocument?.doc.cell(at: targetCellPath),
                   let g = cell.grid, g.cols > 0, g.rows > 0, !g.cells.isEmpty {
                    targetPath = targetCellPath
                } else {
                    targetPath = Array(targetCellPath.dropLast())
                }
            } else {
                targetPath = []
            }
            let jumped = workbench.jumpToOutlinePath(targetPath, selectingCell: targetCellPath)
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["jumped"] = jumped
            state["targetPath"] = targetPath
            if let targetCellPath {
                state["targetCellPath"] = targetCellPath
            }
            return state

        case "copyPluginDiagnostics":
            let copied = workbench.copyPluginDiagnosticsToClipboard()
            var state = buildStateInspection(inspectedPath: inspectedPath)
            state["copiedText"] = copied
            state["copiedCount"] = workbench.lastPluginLoadErrors.count
            return state

        case "runScriptPlugin":
            guard let pluginID = args["id"] as? String, !pluginID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw TreeSheetsError.invalidDimensions("Missing script plugin 'id'.")
            }
            let trimmedID = pluginID.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                let output = try await workbench.runScriptPlugin(id: trimmedID)
                var state = buildStateInspection(inspectedPath: inspectedPath)
                state["scriptResult"] = output
                return state
            } catch {
                workbench.statusMessage = error.localizedDescription
                workbench.bumpRevision()
                throw error
            }

        default:
            if name.hasPrefix("pluginscript:") {
                let pluginID = String(name.dropFirst("pluginscript:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                do {
                    _ = try await workbench.runScriptPlugin(id: pluginID)
                } catch {
                    workbench.statusMessage = error.localizedDescription
                    workbench.bumpRevision()
                }
            } else {
                // Treat `name` directly as a workbench command ID (e.g. "ZOOMIN", "ZOOMOUT", "ENTERCELL_JUMPTOEND", "SAVE")
                let recursive = (args["recursive"] as? Bool) ?? false
                workbench.runCommand(name, recursive: recursive)
            }
        }

        return buildStateInspection(inspectedPath: inspectedPath)
    }

    private func resolveDocument(matching identifierOrPath: String) -> SheetDocument? {
        if let byID = workbench.documents.first(where: { $0.id == identifierOrPath }) {
            return byID
        }
        let targetCanonical = WorkbenchState.canonicalFileURL(URL(fileURLWithPath: identifierOrPath)).path
        if let byPath = workbench.documents.first(where: { $0.fileURL.map { WorkbenchState.canonicalFileURL($0).path } == targetCanonical }) {
            return byPath
        }
        return workbench.documents.first(where: { $0.name == identifierOrPath || $0.name == (identifierOrPath as NSString).lastPathComponent })
    }

    private static func serializeQuickJumpEntries(_ entries: [QuickJumpOutlineEntry]) -> [[String: Any]] {
        entries.map { entry in
            var dict: [String: Any] = [
                "id": entry.id,
                "path": entry.path,
                "targetViewPath": entry.targetViewPath,
                "targetCellPath": entry.targetCellPath,
                "depth": entry.depth,
                "title": entry.title,
                "breadcrumbTrail": entry.breadcrumbTrail,
                "childCount": entry.childCount,
                "isFolded": entry.isFolded,
                "isCurrentView": entry.isCurrentView,
                "isRecentView": entry.isRecentView,
                "isTagMatch": entry.isTagMatch,
                "isCommand": entry.isCommand,
                "isEnabled": entry.isEnabled
            ]
            if let tagName = entry.tagName {
                dict["tagName"] = tagName
            }
            if let tagBg = entry.tagBg {
                dict["tagBg"] = Int(tagBg)
            }
            if let tagFg = entry.tagFg {
                dict["tagFg"] = Int(tagFg)
            }
            if let commandID = entry.commandID {
                dict["commandID"] = commandID
            }
            if let categoryLabel = entry.categoryLabel {
                dict["categoryLabel"] = categoryLabel
            }
            if let shortcutDisplay = entry.shortcutDisplay {
                dict["shortcutDisplay"] = shortcutDisplay
            }
            return dict
        }
    }

    private func buildStateInspection(inspectedPath: CellPath?) -> [String: Any] {
        let activeDialogDict: Any = {
            guard let dlg = workbench.activeDialog else { return NSNull() }
            var info: [String: Any] = [
                "id": dlg.id,
                "kind": dlg.kindName,
                "title": dlg.accessibilityTitle(using: workbench.localization)
            ]
            switch dlg {
            case .dirtyReloadConflict(let docID, let url):
                let prompt = workbench.externalReloadConflictPrompt(for: url)
                info["documentID"] = docID
                info["filePath"] = url.path
                info["message"] = prompt.message
            case .openEncryptedPassword(let url, _, _, let isReload, let isRecoveredCopy, let asTemplate, _):
                info["filePath"] = url.path
                info["isReload"] = isReload
                info["isRecoveredCopy"] = isRecoveredCopy
                info["asTemplate"] = asTemplate
                info["errorBanner"] = workbench.encryptedDialogErrorMessage
            case .editHyperlink(let initTarget, let initInternal):
                info["initialTarget"] = initTarget
                info["initialInternal"] = initInternal
                info["target"] = workbench.hyperlinkDialogDraft.targetText
                info["internal"] = workbench.hyperlinkDialogDraft.internalLink
            case .editNote(let initNote):
                info["initialNote"] = initNote
            case .gridSizePrompt(let isSubgrid):
                info["isSubgrid"] = isSubgrid
                info["rows"] = workbench.gridSizePromptDraft.rowsText
                info["columns"] = workbench.gridSizePromptDraft.columnsText
                info["syncColumnsWithRows"] = workbench.gridSizePromptDraft.syncColumnsWithRows
            case .languagePrompt(let currentPref):
                info["currentPreference"] = currentPref
                info["options"] = workbench.localization.supportedLanguageOptions().map(\.code)
            case .scaleOrResampleImage(let mode, let initialValue):
                info["mode"] = mode.rawValue
                info["initialValue"] = initialValue
                info["prompt"] = workbench.localization.tr(mode.promptKey)
                info["fieldLabel"] = workbench.localization.tr(mode.fieldLabelKey)
                info["minValue"] = mode.bounds.lowerBound
                info["maxValue"] = mode.bounds.upperBound
            case .numberPrompt(let kind, let currentValue):
                info["numberKind"] = kind.rawValue
                info["initialValue"] = currentValue
                if kind == .printScaleWidth {
                    info["prompt"] = workbench.localization.tr("How many pixels wide should a page be? (0 for auto fit)")
                    info["fieldLabel"] = workbench.localization.tr("scale:")
                    info["minValue"] = WorkbenchState.printScaleBounds.lowerBound
                    info["maxValue"] = WorkbenchState.printScaleBounds.upperBound
                }
            case .filterByTag(let tags, let preselected):
                info["tags"] = tags
                info["preselected"] = preselected
                info["prompt"] = workbench.localization.tr("Show cells with any of these tags:")
            case .applyTagPrompt(let tags):
                info["tags"] = tags
            case .openExamplePicker:
                info["prompt"] = workbench.localization.tr("Please select example file(s) to load:")
                info["examples"] = AppResources.allExampleNames()
                info["allowsMultipleSelection"] = true
                info["examplesDirectory"] = workbench.examplesDirectoryURL()?.path ?? NSNull()
            case .colorsPreferences:
                info["labels"] = [
                    workbench.localization.tr("Cursor"),
                    workbench.localization.tr("Hover shadow"),
                    workbench.localization.tr("Search results"),
                    workbench.localization.tr("Links"),
                    workbench.localization.tr("Operations"),
                    workbench.localization.tr("Variable assignments"),
                    workbench.localization.tr("Variable reads"),
                    workbench.localization.tr("Views"),
                    workbench.localization.tr("Custom dropdown color")
                ]
                info["defaultsButton"] = workbench.localization.tr("Defaults")
            case .lobsterScriptRunner:
                info["title"] = workbench.lobsterScriptEditorTitle
                info["code"] = workbench.lobsterScriptEditorDraft.code
                info["scriptFile"] = workbench.lobsterScriptEditorDraft.scriptFile
                info["canOpenFromMenu"] = workbench.canOpenLobsterScriptFromMenu
                info["canSaveAndAddToMenu"] = workbench.canSaveAndAddLobsterScriptToMenu
                info["menuScripts"] = workbench.availableMenuScriptsForEditor().map(\.path)
                info["errorMessage"] = workbench.lobsterScriptEditorDraft.errorMessage
            case .pluginManager:
                let durationScale = workbench.settings.hierarchyTransitionDurationScale
                info["activeTransitionPluginID"] = workbench.settings.hierarchyTransitionPluginID
                info["hierarchyTransitionDurationScale"] = durationScale
                info["showSpatialDepthHUD"] = workbench.settings.showSpatialDepthHUD
                info["showSpatialMinimap"] = workbench.settings.showSpatialMinimap
                info["pluginsDirectory"] = workbench.pluginsDirectoryURL().path
                info["transitionPlugins"] = HierarchyTransitionRegistry.shared.allPlugins.map { plugin -> [String: Any] in
                    let isBuiltIn = HierarchyTransitionRegistry.builtInPluginIDs.contains(plugin.id)
                    let manifestPath = isBuiltIn ? nil : HierarchyTransitionRegistry.shared.userPluginManifestURL(for: plugin.id)?.path
                    let boundShortcut = workbench.effectiveShortcut(for: "transition:\(plugin.id)")
                    let basePresetID = (plugin as? CustomMetalTransitionPlugin)?.basePlugin.id ?? plugin.id
                    return [
                        "id": plugin.id,
                        "displayName": plugin.displayName,
                        "description": plugin.descriptionText,
                        "duration": plugin.defaultDuration,
                        "durationMs": Int((plugin.defaultDuration * 1000.0).rounded()),
                        "effectiveDurationMs": Int((plugin.defaultDuration * durationScale * 1000.0).rounded()),
                        "basePreset": basePresetID,
                        "respectsReduceMotion": plugin.respectsReduceMotionByFallingBackToCrossfade,
                        "isBuiltIn": isBuiltIn,
                        "canCustomizeTransition": !isBuiltIn,
                        "canDuplicate": !isBuiltIn,
                        "canEditMetalShader": !isBuiltIn && plugin.customFragmentShaderSource != nil,
                        "hasCustomMetal": plugin.customFragmentShaderSource != nil,
                        "shaderError": workbench.pluginShaderErrorsByID[plugin.id] ?? NSNull(),
                        "active": workbench.settings.hierarchyTransitionPluginID == plugin.id,
                        "canPreview": plugin.defaultDuration > 0.001 && workbench.activeDocument != nil,
                        "manifestURL": manifestPath ?? NSNull(),
                        "shortcut": boundShortcut,
                        "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut)
                    ]
                }
                info["scriptPlugins"] = workbench.loadedScriptPlugins.map { plugin -> [String: Any] in
                    let boundShortcut = workbench.effectiveShortcut(for: "pluginscript:\(plugin.id)")
                    return [
                        "id": plugin.id,
                        "displayName": plugin.displayName,
                        "description": plugin.descriptionText,
                        "scriptFile": plugin.scriptFile,
                        "manifestURL": plugin.manifestURL.path,
                        "version": plugin.version,
                        "author": plugin.author,
                        "enabled": workbench.isScriptPluginEnabled(plugin.id),
                        "canRun": workbench.activeDocument != nil && workbench.isScriptPluginEnabled(plugin.id),
                        "canCustomizeScript": true,
                        "canDuplicate": true,
                        "canEditScriptSource": true,
                        "shortcut": boundShortcut,
                        "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut)
                    ]
                }
                let activeThemeID = workbench.activeMatchingThemePluginID
                info["activeThemePluginID"] = activeThemeID ?? NSNull()
                info["themePlugins"] = workbench.allThemePlugins.map { theme -> [String: Any] in
                    let boundShortcut = workbench.effectiveShortcut(for: "theme:\(theme.id)")
                    return [
                        "id": theme.id,
                        "displayName": theme.isBuiltIn ? workbench.localization.tr(theme.displayName) : theme.displayName,
                        "description": theme.isBuiltIn ? workbench.localization.tr(theme.descriptionText) : theme.descriptionText,
                        "isBuiltIn": theme.isBuiltIn,
                        "canCustomizeColors": !theme.isBuiltIn,
                        "canDuplicate": !theme.isBuiltIn,
                        "manifestURL": theme.manifestURL?.path ?? NSNull(),
                        "version": theme.version,
                        "author": theme.author,
                        "active": activeThemeID == theme.id,
                        "shortcut": boundShortcut,
                        "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut),
                        "colorsHex": [
                            "cursorColor": TreeSheetsColor.cssHex(theme.colors.cursorColor),
                            "hoverShadowColor": TreeSheetsColor.cssHex(theme.colors.hoverShadowColor),
                            "searchColor": TreeSheetsColor.cssHex(theme.colors.searchColor),
                            "linkColor": TreeSheetsColor.cssHex(theme.colors.linkColor),
                            "operationColor": TreeSheetsColor.cssHex(theme.colors.operationColor),
                            "varAssignColor": TreeSheetsColor.cssHex(theme.colors.varAssignColor),
                            "varReadColor": TreeSheetsColor.cssHex(theme.colors.varReadColor),
                            "viewColor": TreeSheetsColor.cssHex(theme.colors.viewColor),
                            "customColor": TreeSheetsColor.cssHex(theme.colors.customColor)
                        ]
                    ]
                }
                info["customizeColorsLabel"] = workbench.localization.tr("Customize Colors")
                info["customizeTransitionLabel"] = workbench.localization.tr("Customize Transition")
                info["customizeScriptLabel"] = workbench.localization.tr("Customize Script")
                info["editMetalShaderLabel"] = workbench.localization.tr("Edit Metal Shader")
                info["shaderOKBadge"] = workbench.localization.tr("Shader OK")
                info["saveAndCompileLabel"] = workbench.localization.tr("Save & Compile")
                info["editLobsterScriptLabel"] = workbench.localization.tr("Edit Lobster Script")
                info["saveScriptLabel"] = workbench.localization.tr("Save Script")
                info["saveAndRunLabel"] = workbench.localization.tr("Save & Run")
                info["duplicateUserPluginLabel"] = workbench.localization.tr("Duplicate")
                info["duplicateUserPluginHint"] = workbench.localization.tr("Create an editable copy of this plugin")
                info["descriptionLabel"] = workbench.localization.tr("Description")
                info["authorLabel"] = workbench.localization.tr("Author")
                info["versionLabel"] = workbench.localization.tr("Version")
                info["durationLabel"] = workbench.localization.tr("Duration")
                info["basePresetLabel"] = workbench.localization.tr("Base Preset")
                info["respectReduceMotionLabel"] = workbench.localization.tr("Respect Reduce Motion")
                info["saveAndApplyLabel"] = workbench.localization.tr("Save & Apply")
                info["assignShortcutLabel"] = workbench.localization.tr("Assign Shortcut…")
                info["disabledScriptPluginIDs"] = workbench.settings.disabledScriptPluginIDs.sorted()
                info["diagnostics"] = workbench.lastPluginLoadErrors
                info["pluginDiagnostics"] = workbench.lastPluginLoadErrors
                info["pluginShaderErrors"] = workbench.pluginShaderErrorsByID
                info["shaderErrorBadge"] = workbench.localization.tr("Shader Error")
                info["copyDiagnosticsLabel"] = workbench.localization.tr("Copy Diagnostics")
                info["copyDiagnosticsHint"] = workbench.localization.tr("Copy all plugin diagnostics to the clipboard")
                let filterEvalAll = workbench.pluginManagerFilterEvaluation(category: .all, query: "")
                let visibleFilterCats = PluginManagerFilterCategory.visibleCategories(errorCount: filterEvalAll.totalCounts.errors)
                info["pluginCategoryCounts"] = [
                    "all": filterEvalAll.totalCounts.all,
                    "transitions": filterEvalAll.totalCounts.transitions,
                    "scripts": filterEvalAll.totalCounts.scripts,
                    "themes": filterEvalAll.totalCounts.themes,
                    "errors": filterEvalAll.totalCounts.errors
                ] as [String: Any]
                info["visibleFilterCategories"] = visibleFilterCats.map { cat -> [String: Any] in
                    [
                        "id": cat.rawValue,
                        "label": workbench.localization.tr(cat.titleKey),
                        "count": filterEvalAll.totalCounts.count(for: cat)
                    ]
                }
                info["userPluginCount"] = workbench.userPluginCount
                info["canBackupPlugins"] = workbench.userPluginCount > 0
                info["backupPluginsLabel"] = workbench.localization.tr("Backup Plugins…")
                info["restoreBackupLabel"] = workbench.localization.tr("Restore Backup…")
                info["restoreBackupHint"] = workbench.localization.tr("Restore user plugins from a backup ZIP archive")
                info["lastPluginBackupArchivePath"] = workbench.lastPluginBackupArchiveURL?.path ?? NSNull()
                info["newPluginCreatorLabels"] = [
                    "newPluginButton": workbench.localization.tr("New Plugin…"),
                    "createNewPluginTitle": workbench.localization.tr("Create New Plugin"),
                    "pluginKindLabel": workbench.localization.tr("Plugin Kind"),
                    "transitionKindLabel": workbench.localization.tr("Transition (.metal)"),
                    "scriptKindLabel": workbench.localization.tr("Script (.lobster)"),
                    "themeKindLabel": workbench.localization.tr("Theme (Colors)"),
                    "displayNameLabel": workbench.localization.tr("Display Name"),
                    "pluginIDLabel": workbench.localization.tr("Plugin ID"),
                    "descriptionLabel": workbench.localization.tr("Description (optional)"),
                    "createButton": workbench.localization.tr("Create")
                ]
            case .quickJump(let initialQuery):
                let isCommandMode = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
                let entries = workbench.quickJumpEntries(for: workbench.activeDocument, query: initialQuery)
                info["initialQuery"] = initialQuery
                info["isCommandMode"] = isCommandMode
                info["placeholder"] = workbench.localization.tr("Jump to subgrid or section…")
                info["commandPlaceholder"] = workbench.localization.tr("Run command or plugin…")
                info["emptyMessage"] = workbench.localization.tr("No matching subgrids.")
                info["emptyTagsMessage"] = workbench.localization.tr("No matching tagged cells.")
                info["emptyCommandsMessage"] = workbench.localization.tr("No matching commands or plugins.")
                info["currentBadge"] = workbench.localization.tr("Current")
                info["recentBadge"] = workbench.localization.tr("Recent")
                info["tagBadge"] = workbench.localization.tr("Tag")
                info["tagHint"] = workbench.localization.tr("Type #tag to filter tagged cells")
                info["commandHint"] = workbench.localization.tr("Type #tag for tags or >cmd for commands")
                info["foldedBadge"] = workbench.localization.tr("Folded")
                info["jumpButton"] = workbench.localization.tr("Jump")
                info["runButton"] = workbench.localization.tr("Run")
                info["entryCount"] = entries.count
                info["entries"] = Self.serializeQuickJumpEntries(entries)
                info["recentCommandIDs"] = workbench.recentCommandIDs
            case .customizeShortcuts(let initialCommandID):
                let commands = AppMenuController.customizableCommands(
                    localization: workbench.localization,
                    scriptPlugins: workbench.enabledScriptPlugins,
                    transitionPlugins: HierarchyTransitionRegistry.shared.allPlugins,
                    themePlugins: workbench.allThemePlugins
                )
                let requested = initialCommandID?.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedCommandID: String
                if let requested, !requested.isEmpty, commands.contains(where: { $0.id == requested }) {
                    resolvedCommandID = requested
                } else {
                    resolvedCommandID = "NEW"
                }
                info["keymapPreset"] = workbench.settings.keymapPreset.rawValue
                info["initialCommandID"] = initialCommandID ?? NSNull()
                info["selectedCommandID"] = resolvedCommandID
                info["selectedShortcut"] = workbench.effectiveShortcut(for: resolvedCommandID)
                info["customizableCommands"] = commands.map { entry -> [String: Any] in
                    let shortcut = workbench.effectiveShortcut(for: entry.id)
                    return [
                        "id": entry.id,
                        "title": entry.title,
                        "shortcut": shortcut,
                        "shortcutDisplay": ShortcutManager.displayString(for: shortcut)
                    ]
                }
            case .about:
                let about = workbench.aboutInfo()
                info["name"] = about.name
                info["version"] = about.version
                info["copyright"] = about.copyright
                info["tagline"] = about.tagline
                info["usesLabel"] = about.usesLabel
                info["libraries"] = about.libraries
                info["iconsAttribution"] = about.iconsAttribution
                info["description"] = about.description
            case .checkUpdates:
                info["currentVersion"] = AppUpdater.currentVersion
                info["arch"] = AppUpdater.currentArch
                info["repo"] = "\(AppUpdater.repoOwner)/\(AppUpdater.repoName)"
                info["expectedAsset"] = AppUpdater.expectedAssetName
            default:
                break
            }
            return info
        }()

        let viewColorsDict: [String: Int] = [
            "cursorColor": Int(workbench.settings.viewOptions.cursorColor),
            "hoverShadowColor": Int(workbench.settings.viewOptions.hoverShadowColor),
            "searchColor": Int(workbench.settings.viewOptions.searchColor),
            "linkColor": Int(workbench.settings.viewOptions.linkColor),
            "operationColor": Int(workbench.settings.viewOptions.operationColor),
            "varAssignColor": Int(workbench.settings.viewOptions.varAssignColor),
            "varReadColor": Int(workbench.settings.viewOptions.varReadColor),
            "viewColor": Int(workbench.settings.viewOptions.viewColor),
            "customColor": Int(workbench.settings.customColor)
        ]

        let scriptPluginsInspection: [[String: Any]] = workbench.loadedScriptPlugins.map { plugin in
            let boundShortcut = workbench.effectiveShortcut(for: "pluginscript:\(plugin.id)")
            return [
                "id": plugin.id,
                "displayName": plugin.displayName,
                "description": plugin.descriptionText,
                "scriptFile": plugin.scriptFile,
                "scriptPath": plugin.scriptURL.path,
                "manifestURL": plugin.manifestURL.path,
                "version": plugin.version,
                "author": plugin.author,
                "enabled": workbench.isScriptPluginEnabled(plugin.id),
                "canCustomizeScript": true,
                "manifestLabel": plugin.manifestLabel,
                "shortcut": boundShortcut,
                "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut)
            ]
        }
        let disabledScriptPluginIDsSorted = workbench.settings.disabledScriptPluginIDs.sorted()
        let activeThemePluginID = workbench.activeMatchingThemePluginID
        let themePluginsInspection: [[String: Any]] = workbench.allThemePlugins.map { theme in
            let boundShortcut = workbench.effectiveShortcut(for: "theme:\(theme.id)")
            return [
                "id": theme.id,
                "displayName": theme.isBuiltIn ? workbench.localization.tr(theme.displayName) : theme.displayName,
                "rawDisplayName": theme.displayName,
                "description": theme.isBuiltIn ? workbench.localization.tr(theme.descriptionText) : theme.descriptionText,
                "isBuiltIn": theme.isBuiltIn,
                "version": theme.version,
                "author": theme.author,
                "manifestLabel": theme.manifestLabel,
                "manifestURL": theme.manifestURL?.path ?? NSNull(),
                "active": activeThemePluginID == theme.id,
                "shortcut": boundShortcut,
                "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut),
                "colors": [
                    "cursorColor": Int(theme.colors.cursorColor),
                    "hoverShadowColor": Int(theme.colors.hoverShadowColor),
                    "searchColor": Int(theme.colors.searchColor),
                    "linkColor": Int(theme.colors.linkColor),
                    "operationColor": Int(theme.colors.operationColor),
                    "varAssignColor": Int(theme.colors.varAssignColor),
                    "varReadColor": Int(theme.colors.varReadColor),
                    "viewColor": Int(theme.colors.viewColor),
                    "customColor": Int(theme.colors.customColor)
                ]
            ]
        }
        let loadedUserThemeIDs = workbench.loadedThemePlugins.map(\.id)
        let starterCreated = workbench.lastStarterPluginsInstallReport?.createdFiles ?? []
        let starterSkipped = workbench.lastStarterPluginsInstallReport?.skippedFiles ?? []
        let transitionPluginsInspection: [[String: Any]] = HierarchyTransitionRegistry.shared.allPlugins
            .filter { !HierarchyTransitionRegistry.builtInPluginIDs.contains($0.id) }
            .map { plugin in
                let boundShortcut = workbench.effectiveShortcut(for: "transition:\(plugin.id)")
                let basePresetID = (plugin as? CustomMetalTransitionPlugin)?.basePlugin.id ?? plugin.id
                return [
                    "id": plugin.id,
                    "displayName": plugin.displayName,
                    "description": plugin.descriptionText,
                    "duration": plugin.defaultDuration,
                    "durationMs": Int((plugin.defaultDuration * 1000.0).rounded()),
                    "basePreset": basePresetID,
                    "respectsReduceMotion": plugin.respectsReduceMotionByFallingBackToCrossfade,
                    "isBuiltIn": false,
                    "canCustomizeTransition": true,
                    "hasCustomMetal": plugin.customFragmentShaderSource != nil,
                    "shaderError": workbench.pluginShaderErrorsByID[plugin.id] ?? NSNull(),
                    "shaderSource": plugin.customFragmentShaderSource ?? NSNull(),
                    "manifestURL": HierarchyTransitionRegistry.shared.userPluginManifestURL(for: plugin.id)?.path ?? NSNull(),
                    "shortcut": boundShortcut,
                    "shortcutDisplay": ShortcutManager.displayString(for: boundShortcut)
                ]
            }

        guard let doc = workbench.activeDocument else {
            return [
                "windowTitle": workbench.windowTitle,
                "openCount": 0,
                "windowMinimized": workbench.isWindowMinimized,
                "statusMessage": workbench.statusMessage,
                "workbenchRevision": workbench.revisionToken,
                "font": workbench.settings.viewOptions.font,
                "fixedFont": workbench.settings.viewOptions.fixedFont,
                "baseSize": workbench.settings.viewOptions.baseSize,
                "defaultBaseSize": workbench.settings.defaultBaseSize,
                "fontAtlasSyncCount": workbench.fontAtlasSyncCount,
                "customColor": Int(workbench.settings.customColor),
                "lastCellColor": Int(workbench.settings.cellColor),
                "lastTextColor": Int(workbench.settings.textColor),
                "lastBorderColor": Int(workbench.settings.borderColor),
                "showToolbar": workbench.settings.showToolbar,
                "showStatusBar": workbench.settings.showStatusBar,
                "viewColors": viewColorsDict,
                "defaultColumnWidth": workbench.settings.defaultColumnWidth,
                "agentServerRunning": workbench.agentServerRunning,
                "recentFiles": workbench.settings.recentFiles,
                "templates": workbench.settings.templates,
                "userScripts": workbench.settings.userScripts,
                "templatePickerInitialDirectory": workbench.templatePickerInitialDirectoryURL()?.path ?? NSNull(),
                "keymapPreset": workbench.settings.keymapPreset.rawValue,
                "hierarchyTransitionPluginID": workbench.settings.hierarchyTransitionPluginID,
                "hierarchyTransitionDurationScale": workbench.settings.hierarchyTransitionDurationScale,
                "showSpatialDepthHUD": workbench.settings.showSpatialDepthHUD,
                "checkedSHOWDEPTHHUD": workbench.isCommandChecked("SHOWDEPTHHUD"),
                "showSpatialMinimap": workbench.settings.showSpatialMinimap,
                "checkedSHOWMINIMAP": workbench.isCommandChecked("SHOWMINIMAP"),
                "pluginsDirectory": workbench.pluginsDirectoryURL().path,
                "transitionPluginIDs": HierarchyTransitionRegistry.shared.allPlugins.map(\.id),
                "transitionPlugins": transitionPluginsInspection,
                "loadedUserTransitionPlugins": HierarchyTransitionRegistry.shared.loadedUserPluginIDs,
                "scriptPlugins": scriptPluginsInspection,
                "disabledScriptPluginIDs": disabledScriptPluginIDsSorted,
                "themePlugins": themePluginsInspection,
                "loadedUserThemePlugins": loadedUserThemeIDs,
                "activeThemePluginID": activeThemePluginID ?? NSNull(),
                "starterCreatedFiles": starterCreated,
                "starterSkippedFiles": starterSkipped,
                "pluginWatcherRunning": workbench.isPluginDirectoryWatcherRunning,
                "pluginWatcherDescriptorCount": workbench.pluginWatcherDescriptorCount,
                "pluginWatcherReloadCount": workbench.pluginWatcherReloadCount,
                "pluginPipelineCacheInvalidationCount": workbench.pluginPipelineCacheInvalidationCount,
                "lastPluginLoadErrors": workbench.lastPluginLoadErrors,
                "pluginLoadErrors": workbench.lastPluginLoadErrors,
                "pluginDiagnostics": workbench.lastPluginLoadErrors,
                "pluginShaderErrors": workbench.pluginShaderErrorsByID,
                "lastOpenedPluginsFolder": workbench.lastOpenedPluginsFolderURL?.path ?? NSNull(),
                "lastRevealedPluginManifestURL": workbench.lastRevealedPluginManifestURL?.path ?? NSNull(),
                "lastExportedPluginArchiveURL": workbench.lastExportedPluginArchiveURL?.path ?? NSNull(),
                "lastPluginBackupArchiveURL": workbench.lastPluginBackupArchiveURL?.path ?? NSNull(),
                "userPluginCount": workbench.userPluginCount,
                "recentCommandIDs": workbench.recentCommandIDs,
                "lastPreviewedTransitionPluginID": workbench.lastPreviewedTransitionPluginID ?? NSNull(),
                "activeDialog": activeDialogDict,
                "dialogError": workbench.encryptedDialogErrorMessage,
                "queuedRecoveryChoices": workbench.queuedRecoveryChoices
            ]
        }

        let evaluated = doc.evaluatedFormulas(variables: workbench.variables(for: doc))
        let selDict: Any = {
            guard let s = doc.doc.selection else { return NSNull() }
            return [
                "grid": s.grid,
                "x": s.x,
                "y": s.y,
                "w": s.w,
                "h": s.h
            ] as [String: Any]
        }()

        let targetPath = inspectedPath ?? doc.onePath
        var photoDict: Any = NSNull()
        var targetText = ""
        var targetDisplay = ""
        var targetNote = ""
        var targetImageIndex = -1
        var targetStyle = 0
        var targetType = 0
        var targetBackground = 0xffffff
        var targetColor = 0x000000
        var targetSize = 0
        var targetRunColor: Any = NSNull()
        var targetImageName: Any = NSNull()
        var targetImageFormat: Any = NSNull()
        var targetImageScale: Any = NSNull()
        var targetImageByteCount: Any = NSNull()
        var targetImageSHA256: Any = NSNull()
        var targetRuns: [[String: Any]] = []
        var targetLinks: [[String: Any]] = []
        if let p = targetPath, let c = doc.doc.cell(at: p) {
            targetText = c.text
            targetDisplay = evaluated[p] ?? c.text
            targetNote = c.note
            targetImageIndex = c.image
            targetStyle = Int(c.style)
            targetType = Int(c.type)
            targetBackground = Int(c.background)
            targetColor = Int(c.color)
            targetSize = Int(c.size)
            if let firstColoredRun = c.runs.first(where: { $0.color != nil })?.color {
                targetRunColor = Int(firstColoredRun)
            }
            if c.image >= 0 && c.image < doc.doc.images.count {
                let pic = doc.doc.images[c.image]
                targetImageName = TreeSheetsPictures.pictureName(pic)
                targetImageFormat = String(pic.format.rawValue)
                targetImageScale = pic.scale
                targetImageByteCount = pic.bytes.count
                targetImageSHA256 = WorkbenchState.sha256Hex(pic.bytes)
            }
            targetRuns = c.runs.map { run in
                var entry: [String: Any] = [
                    "start": run.start,
                    "length": run.length,
                    "style": Int(run.style)
                ]
                if let col = run.color {
                    entry["color"] = Int(col)
                }
                return entry
            }
            targetLinks = c.links.map {
                [
                    "start": $0.start,
                    "length": $0.length,
                    "target": $0.target,
                    "internal": $0.internalLink
                ]
            }
            if let pm = workbench.photoMetrics(in: doc, at: p) {
                photoDict = [
                    "path": p,
                    "shownWidth": pm.shownWidth,
                    "shownHeight": pm.shownHeight,
                    "pixelWidth": pm.pixelWidth,
                    "pixelHeight": pm.pixelHeight,
                    "viewScale": pm.viewScale
                ] as [String: Any]
            }
        }

        let simPasteboard = workbench.pasteboard as? SimulatedPasteboardAdapter

        let crumbs = TreeSheetsLayout.breadcrumbs(for: doc.doc, formulaResults: evaluated)
        let editingCaretDict: Any = {
            guard let editState = doc.editing else { return NSNull() }
            return [
                "start": editState.caret.start,
                "end": editState.caret.end,
                "backward": editState.caret.backward,
                "leading": editState.caret.leading
            ] as [String: Any]
        }()

        let panesArray: [[String: Any]] = (workbench.tabLayout?.groups ?? []).map { group in
            let tabDocs = group.tabs.compactMap { tid in workbench.documents.first(where: { $0.id == tid }) }
            let selectedDoc = workbench.documents.first(where: { $0.id == group.selected }) ?? tabDocs.first
            return [
                "tabIDs": group.tabs,
                "tabs": tabDocs.map { $0.fileURL?.standardizedFileURL.path ?? $0.name },
                "selectedID": group.selected,
                "selectedFile": selectedDoc?.fileURL?.standardizedFileURL.path ?? selectedDoc?.name ?? "",
                "view": selectedDoc?.doc.view ?? [],
                "isFocusedPane": group.selected == doc.id
            ]
        }

        let rootFraction = workbench.splitFraction(at: [])
        let s = workbench.settings
        let prefsDict: [String: Bool] = [
            "MINCLOSE": s.minimizeOnClose,
            "SAVEDISMISS": s.saveOnDeactivate,
            "STARTMINIMIZED": s.startMinimized,
            "GLOBALKEY": s.globalHotKey,
            "TOTRAY": s.minimizeToTray,
            "SINGLETRAY": s.singleClickTray,
            "AUTOSAVE": s.autoSaveRecovery,
            "FSWATCH": s.autoReloadFiles,
            "MAKEBAKS": s.backupOnSave,
            "SHOWTBAR": s.showToolbar,
            "SHOWSBAR": s.showStatusBar,
            "SHOWDEPTHHUD": s.showSpatialDepthHUD,
            "SHOWMINIMAP": s.showSpatialMinimap,
            "BOTTOMTABS": s.bottomTabs,
            "DEFAULTJPEG": s.defaultJPEG,
            "FLATCOPY": s.flatCopy
        ]

        let pasteboardSVGString: Any = {
            if let svgData = workbench.pasteboard.readSVGData(),
               let str = String(data: svgData, encoding: .utf8) {
                return str
            }
            return NSNull()
        }()
        let pasteboardPlainText: Any = workbench.pasteboard.readString() ?? NSNull()
        var pasteboardPNGSize: [Int] = []
        if let imgBytes = workbench.pasteboard.readImageData(),
           let rgba = try? TreeSheetsImageResampler.decodeRGBA(imgBytes) {
            pasteboardPNGSize = [rgba.width, rgba.height]
        }
        let activeGridBorder = Int(doc.grid?.border ?? 0xa0a0a0)

        return [
            "windowTitle": workbench.windowTitle,
            "language": workbench.localization.resolvedCatalog,
            "openCount": workbench.documents.count,
            "paneCount": workbench.tabLayout?.groups.count ?? 1,
            "panes": panesArray,
            "splitFraction": rootFraction ?? NSNull(),
            "splitPercent": rootFraction.map { Int(($0 * 100.0).rounded()) } ?? NSNull(),
            "documentID": doc.id,
            "documentName": doc.name,
            "filePath": doc.fileURL?.path ?? "",
            "dirty": doc.dirty,
            "canUndo": doc.canUndo,
            "canRedo": doc.canRedo,
            "modifiedMark": doc.modifiedMark,
            "modificationIndicator": doc.modificationIndicator,
            "hasPendingChangesSinceAutoSave": doc.hasPendingChangesSinceAutoSave,
            "hasRecoveryCopy": workbench.hasRecoveryCopy(for: doc),
            "protected": doc.protection != nil,
            "view": doc.doc.view,
            "breadcrumbs": crumbs,
            "selection": selDict,
            "selectedPath": doc.onePath ?? [],
            "inspectedPath": targetPath ?? [],
            "cellText": targetText,
            "displayText": targetDisplay,
            "note": targetNote,
            "isEditing": doc.editing != nil,
            "editingText": (doc.editing != nil) ? (doc.one?.text ?? "") : NSNull(),
            "editingCaret": editingCaretDict,
            "photo": photoDict,
            "statusMessage": workbench.statusMessage,
            "customColor": Int(workbench.settings.customColor),
            "lastCellColor": Int(workbench.settings.cellColor),
            "lastTextColor": Int(workbench.settings.textColor),
            "lastBorderColor": Int(workbench.settings.borderColor),
            "showToolbar": workbench.settings.showToolbar,
            "showStatusBar": workbench.settings.showStatusBar,
            "viewColors": viewColorsDict,
            "lastOpenedLinks": workbench.lastOpenedLinks,
            "statusBarFields": workbench.statusBarFields(for: doc),
            "revisionToken": workbench.revisionToken,
            "searchQuery": workbench.settings.viewOptions.search,
            "darkenNonMatchingCells": workbench.settings.viewOptions.darken,
            "caseSensitiveSearch": workbench.settings.viewOptions.caseSensitive,
            "replaceText": workbench.replaceText,
            "scaled": workbench.settings.viewOptions.scaled,
            "isFullScreen": workbench.isFullScreen,
            "fullScreenToggleCount": workbench.fullScreenToggleCount,
            "followDarkMode": workbench.settings.inverted,
            "isDarkMode": workbench.isSystemDarkMode,
            "effectiveInvertRender": workbench.effectiveInvertRender,
            "colorMask": Int(workbench.colorMask),
            "canvasInverted": workbench.canvasConfiguration(for: doc).inverted,
            "windowMinimized": workbench.isWindowMinimized,
            "trayVisible": workbench.trayIconController.isVisible,
            "dockReopenCount": workbench.dockReopenCount,
            "canvasFocusRequestCount": workbench.canvasFocusRequestCount,
            "tabFiles": workbench.documents.map { $0.fileURL?.standardizedFileURL.path ?? $0.name },
            "recentFiles": workbench.settings.recentFiles,
            "lastOpenDirectory": workbench.settings.lastOpenDirectory,
            "openPanelInitialDirectory": workbench.openPanelInitialDirectoryURL()?.path ?? NSNull(),
            "templatePickerInitialDirectory": workbench.templatePickerInitialDirectoryURL()?.path ?? NSNull(),
            "exportPanelInitialDirectory": workbench.exportPanelInitialDirectoryURL(for: doc)?.path ?? NSNull(),
            "agentServerRunning": workbench.agentServerRunning,
            "globalHotKeyRegistered": workbench.globalHotKeyController.isRegistered,
            "findMode": workbench.findMode?.rawValue ?? NSNull(),
            "inspectorOpen": workbench.inspectorOpen,
            "inspectorPicker": workbench.activeInspectorPicker?.rawValue ?? NSNull(),
            "activeDialog": activeDialogDict,
            "dialogError": workbench.encryptedDialogErrorMessage,
            "queuedRecoveryChoices": workbench.queuedRecoveryChoices,
            "isWaitingForExternalReloadConflictChoice": workbench.isWaitingForExternalReloadConflictChoice,
            "queuedExternalConflictChoices": workbench.queuedExternalConflictChoices,
            "lastExternalConflictTitle": workbench.lastExternalConflictPrompt?.title ?? NSNull(),
            "lastExternalConflictMessage": workbench.lastExternalConflictPrompt?.message ?? NSNull(),
            "pendingSaveAs": workbench.hasPendingSaveAs,
            "filteredPaths": (doc.filtered ?? []).map { $0.map(String.init).joined(separator: ".") }.sorted(),
            "filteredRawPaths": (doc.filteredRaw ?? []).map { $0.map(String.init).joined(separator: ".") }.sorted(),
            "filterTags": doc.filterTags.sorted(),
            "examplesDirectory": workbench.examplesDirectoryURL()?.path ?? NSNull(),
            "workbenchRevision": workbench.revisionToken,
            "font": workbench.settings.viewOptions.font,
            "fixedFont": workbench.settings.viewOptions.fixedFont,
            "baseSize": workbench.settings.viewOptions.baseSize,
            "defaultBaseSize": workbench.settings.defaultBaseSize,
            "fontAtlasSyncCount": workbench.fontAtlasSyncCount,
            "defaultColumnWidth": workbench.settings.defaultColumnWidth,
            "printScaleWidthPixels": doc.printing.scaleWidthPixels,
            "roundness": workbench.settings.viewOptions.roundness,
            "keymapPreset": workbench.settings.keymapPreset.rawValue,
            "hierarchyTransitionPluginID": workbench.settings.hierarchyTransitionPluginID,
            "hierarchyTransitionDurationScale": workbench.settings.hierarchyTransitionDurationScale,
            "showSpatialDepthHUD": workbench.settings.showSpatialDepthHUD,
            "checkedSHOWDEPTHHUD": workbench.isCommandChecked("SHOWDEPTHHUD"),
            "showSpatialMinimap": workbench.settings.showSpatialMinimap,
            "checkedSHOWMINIMAP": workbench.isCommandChecked("SHOWMINIMAP"),
            "siblingSubgridIndices": workbench.siblingSubgridIndices(in: doc),
            "canStepSiblingSubgrid": !doc.doc.view.isEmpty && workbench.siblingSubgridIndices(in: doc).count >= 2,
            "canNavigateViewBack": doc.canNavigateViewBack,
            "canNavigateViewForward": doc.canNavigateViewForward,
            "viewHistoryBackCount": doc.viewHistoryBack.count,
            "viewHistoryForwardCount": doc.viewHistoryForward.count,
            "hudShowsZoomedDepthPill": workbench.settings.showSpatialDepthHUD && !doc.doc.view.isEmpty,
            "hudShowsOverviewHistoryPill": workbench.settings.showSpatialDepthHUD && doc.doc.view.isEmpty && doc.canNavigateViewForward,
            "hudShowsViewHistoryControls": workbench.settings.showSpatialDepthHUD
                && ((!doc.doc.view.isEmpty && (doc.canNavigateViewBack || doc.canNavigateViewForward))
                    || (doc.doc.view.isEmpty && doc.canNavigateViewForward)),
            "hudHeadlessSuppressed": workbench.launchConfig.headless,
            "hudHistoryLabels": [
                "viewHistory": workbench.localization.tr("View History"),
                "backTitle": workbench.localization.tr("Back in View History"),
                "forwardTitle": workbench.localization.tr("Forward in View History"),
                "backHint": workbench.localization.tr("Return to the previous view in navigation history"),
                "forwardHint": workbench.localization.tr("Advance to the next view in navigation history"),
                "unavailable": workbench.localization.tr("Unavailable"),
                "shaderError": workbench.localization.tr("Shader Error")
            ],
            "pluginsDirectory": workbench.pluginsDirectoryURL().path,
            "transitionPluginIDs": HierarchyTransitionRegistry.shared.allPlugins.map(\.id),
            "transitionPlugins": transitionPluginsInspection,
            "loadedUserTransitionPlugins": HierarchyTransitionRegistry.shared.loadedUserPluginIDs,
            "scriptPlugins": scriptPluginsInspection,
            "disabledScriptPluginIDs": disabledScriptPluginIDsSorted,
            "themePlugins": themePluginsInspection,
            "loadedUserThemePlugins": loadedUserThemeIDs,
            "activeThemePluginID": activeThemePluginID ?? NSNull(),
            "starterCreatedFiles": starterCreated,
            "starterSkippedFiles": starterSkipped,
            "pluginWatcherRunning": workbench.isPluginDirectoryWatcherRunning,
            "pluginWatcherDescriptorCount": workbench.pluginWatcherDescriptorCount,
            "pluginWatcherReloadCount": workbench.pluginWatcherReloadCount,
            "pluginPipelineCacheInvalidationCount": workbench.pluginPipelineCacheInvalidationCount,
            "lastPluginLoadErrors": workbench.lastPluginLoadErrors,
            "pluginLoadErrors": workbench.lastPluginLoadErrors,
            "pluginDiagnostics": workbench.lastPluginLoadErrors,
            "pluginShaderErrors": workbench.pluginShaderErrorsByID,
            "lastOpenedPluginsFolder": workbench.lastOpenedPluginsFolderURL?.path ?? NSNull(),
            "lastRevealedPluginManifestURL": workbench.lastRevealedPluginManifestURL?.path ?? NSNull(),
            "lastExportedPluginArchiveURL": workbench.lastExportedPluginArchiveURL?.path ?? NSNull(),
            "lastPluginBackupArchiveURL": workbench.lastPluginBackupArchiveURL?.path ?? NSNull(),
            "userPluginCount": workbench.userPluginCount,
            "recentCommandIDs": workbench.recentCommandIDs,
            "lastPreviewedTransitionPluginID": workbench.lastPreviewedTransitionPluginID ?? NSNull(),
            "rootCols": doc.doc.root.grid?.cols ?? 0,
            "rootRows": doc.doc.root.grid?.rows ?? 0,
            "tags": doc.doc.tags.map(\.name),
            "imageCount": doc.doc.images.count,
            "cellImage": targetImageIndex,
            "cellImageName": targetImageName,
            "cellImageFormat": targetImageFormat,
            "cellImageScale": targetImageScale,
            "cellImageByteCount": targetImageByteCount,
            "cellImageSHA256": targetImageSHA256,
            "cellStyle": targetStyle,
            "cellType": targetType,
            "cellBackground": targetBackground,
            "cellColor": targetColor,
            "cellRunColor": targetRunColor,
            "cellRuns": targetRuns,
            "cellSize": targetSize,
            "gridBorder": activeGridBorder,
            "gridColWidths": doc.grid?.widths ?? [],
            "cellLinks": targetLinks,
            "portable": workbench.isPortableMode,
            "userDataDirectory": workbench.launchConfig.userDataDirectory.path,
            "lastOpenedHelpURL": workbench.lastOpenedHelpURL?.path ?? NSNull(),
            "checkedBOLD": workbench.isCommandChecked("BOLD"),
            "pasteboardText": simPasteboard?.storedString ?? pasteboardPlainText,
            "pasteboardHTML": simPasteboard?.storedHTML ?? NSNull(),
            "pasteboardSVG": pasteboardSVGString,
            "pasteboardHasSVGType": workbench.pasteboard.readSVGData() != nil,
            "pasteboardPNGSize": pasteboardPNGSize,
            "lastIconName": s.lastIconName,
            "availableLanguages": AppResources.availableTranslationCatalogs(),
            "printPreviewOpen": workbench.showPrintPreview,
            "preferences": prefsDict,
            "shortcuts": workbench.settings.shortcuts,
            "templates": workbench.settings.templates,
            "userScripts": workbench.settings.userScripts,
            "lastLobsterScript": workbench.settings.lastLobsterScript,
            "lastLobsterScriptFile": workbench.settings.lastLobsterScriptFile,
            "lastExecutedLobsterScriptFile": workbench.lastExecutedLobsterScriptFile ?? NSNull()
        ]
    }
}
