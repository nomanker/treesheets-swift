import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 24 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_SPLITCELL` rich-text/hyperlink UTF-16 CJK+Emoji slicing, image on first only,
///    existing subgrid wrapping `(0,0) -> [first, second]` / `(1,0) -> existing`,
///    `"only works in cell text mode"` guard, `filtered`/`filteredRaw` tracking, and undo (`document.h:3985-4020`).
/// 2. `A_EDITNOTE` thin-line lazy expansion, zero-undo unchanged-note hygiene, `OneCell()` multi-cell guard,
///    and `A_FILTERNOTE`/`A_FILTERBYCELLBG`/`A_FILTERBYSTYLE`/`A_FILTERBYTEXT` `filteredRaw` live expansion
///    (`document.h:3383-3416, 3952-3973`).
/// 3. `A_CASESENSITIVESEARCH` live search re-evaluation without jumping selection and
///    `A_OPENCELLCOLOR`/`A_OPENTEXTCOLOR`/`A_OPENBORDCOLOR`/`A_OPENIMGDROPDOWN` picker activation
///    (`document.h:2823-2865`).
/// 4. Notebook tab middle-click close (`EVT_AUINOTEBOOK_TAB_MIDDLE_DOWN`) and `A_OPEN` `lastOpenDirectory`
///    memory + persistence + missing-directory fallback (`document.h:2581-2591`).
final class Wave24UpstreamCppParityTests: XCTestCase {

    // MARK: - Helpers

    private final class RunningWorkbenchSession {
        let process: Process
        let socketPath: String
        let tokenPath: String
        let token: String
        private var nextRequestID: Int = 1

        init(process: Process, socketPath: String, tokenPath: String, token: String) {
            self.process = process
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: "AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
            }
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
            guard rc == 0 else {
                throw NSError(domain: "AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "connect(\(socketPath)) failed (errno \(errno))"])
            }

            var lineData = try JSONSerialization.data(withJSONObject: payload)
            lineData.append(0x0a)
            try lineData.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < lineData.count {
                    let n = Darwin.write(fd, base.advanced(by: written), lineData.count - written)
                    if n > 0 {
                        written += n
                    } else if errno == EINTR {
                        continue
                    } else {
                        throw NSError(domain: "AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
                    }
                }
            }

            var responseBytes = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    responseBytes.append(chunk, count: n)
                    if responseBytes.contains(0x0a) {
                        break
                    }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw NSError(domain: "AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
            }
            return obj
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let idStr = "\(nextRequestID)"
            nextRequestID += 1
            var dict: [String: Any] = [
                "id": idStr,
                "token": token,
                "cmd": cmd
            ]
            for (k, v) in extra {
                dict[k] = v
            }
            let reply = try sendRaw(dict)
            XCTAssertEqual(reply["id"] as? String, idStr)
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            let ok = (reply["ok"] as? Bool) ?? false
            if !ok {
                XCTFail("Agent command '\(name)' failed: \(reply["error"] ?? "unknown")", file: file, line: line)
            }
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func waitForExit(timeout: TimeInterval = 4.0) {
            let deadline = Date().addingTimeInterval(timeout)
            while process.isRunning && Date() < deadline {
                usleep(25_000)
            }
        }

        func terminateAndWait() {
            if process.isRunning {
                _ = try? sendRaw([
                    "id": "quit",
                    "token": token,
                    "cmd": "command",
                    "name": "EXIT",
                    "args": [:]
                ])
                waitForExit(timeout: 3.0)
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
        }
    }

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let directCandidate = binDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: directCandidate.path) {
            return directCandidate
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for rel in [".build/debug/TreeSheetsApp", ".build/arm64-apple-macosx/debug/TreeSheetsApp"] {
            let candidate = repoRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(userDataDir: URL, extraArgs: [String] = []) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--headless",
            "--agent",
            "--agent-endpoint=\(endpointMarker.path)",
            "--user-data-dir=\(userDataDir.path)"
        ]
        args.append(contentsOf: extraArgs)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var resolvedSockPath: String? = nil
        var resolvedToken: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave24Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
            }
            let candidateSock: String
            if let written = try? String(contentsOf: endpointMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty {
                candidateSock = written
            } else {
                candidateSock = expectedSockPath
            }
            let candidateTokPath = candidateSock + ".token"
            if FileManager.default.fileExists(atPath: candidateSock),
               let tok = try? String(contentsOfFile: candidateTokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               tok.count == 32 {
                resolvedSockPath = candidateSock
                resolvedToken = tok
                break
            }
            usleep(40_000)
        }
        guard let sock = resolvedSockPath, let tok = resolvedToken else {
            proc.terminate()
            proc.waitUntilExit()
            throw NSError(domain: "Wave24Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let cmd = (item["id"] as? String) ?? (item["command"] as? String), !cmd.isEmpty, cmd != "-" {
                    out[cmd] = item
                }
                if let subs = item["items"] as? [[String: Any]] {
                    walk(subs)
                }
                if let subs = item["submenu"] as? [[String: Any]] {
                    walk(subs)
                }
            }
        }
        walk(menus)
        return out
    }

    // MARK: - 1. A_SPLITCELL Rich-Text/Hyperlink/CJK+Emoji/Image/Subgrid/Filter Tracking & Undo

    func testSplitCellRichTextHyperlinksCJKEmojiImageSubgridFilterTrackingAndUndo() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 60)
        // Scalar layout: 0:'A'(1u16), 1:'😀'(2u16), 2:'中'(1u16), 3:'B'(1u16), 4:'🔗'(2u16), 5:'C'(1u16)
        // UTF-16 offsets: 'A'=0, '😀'=1..2, '中'=3, 'B'=4, '🔗'=5..6, 'C'=7 (total UTF-16 = 8, scalars = 6)
        let richText = "A😀中B🔗C"
        let baseStyle = TextStyleFlags([.italic]).rawValue
        let boldStyle = TextStyleFlags([.bold, .italic]).rawValue
        sheet.root.modifyCell(at: [0]) { c in
            c.text = richText
            c.style = baseStyle
            c.background = 0xe8f4ff
            c.color = 0x112233
            c.size = -2
            c.image = 0
            c.runs = [TextRun(start: 1, length: 3, style: boldStyle, color: 0xcc2200)] // "😀中B"
            c.links = [TextLink(start: 0, length: 5, internalLink: false, target: "https://treesheets.example")] // "A😀中B🔗"
        }
        sheet.root.modifyCell(at: [1]) { $0.text = "Sibling" }

        let doc = SheetDocument(doc: sheet)
        var opts = EditCommandOptions()

        // 1a. Non-edit mode rejects SPLITCELL with exact upstream C++ message (`document.h:3985`).
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("SPLITCELL", on: doc, options: &opts)) { err in
            XCTAssertEqual(err.localizedDescription, "only works in cell text mode")
        }

        // 1b. Multi-cell selection also rejects SPLITCELL with `"only works in cell text mode"`.
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("SPLITCELL", on: doc, options: &opts)) { err in
            XCTAssertEqual(err.localizedDescription, "only works in cell text mode")
        }

        // 1c. Split at UTF-16 offset 4 (scalar 3 -> between "A😀中" and "B🔗C")!
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.offset(4))
        XCTAssertTrue(try TreeSheetsEditCommands.execute("SPLITCELL", on: doc, options: &opts))

        // Selection moves to `second` at `(1, 0)` and enters inline edit at caret `0`.
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertEqual(doc.editing?.caret.start, 0)
        XCTAssertEqual(doc.editing?.caret.end, 0)

        let first = try XCTUnwrap(doc.doc.cell(at: [0, 0]))
        let second = try XCTUnwrap(doc.doc.cell(at: [0, 1]))

        XCTAssertEqual(first.text, "A😀中")
        XCTAssertEqual(second.text, "B🔗C")
        // Image kept ONLY on `first` (`document.h:4000`).
        XCTAssertEqual(first.image, 0)
        XCTAssertEqual(second.image, -1)
        // Base style, colors, and relsize preserved on both halves.
        XCTAssertEqual(first.style, baseStyle)
        XCTAssertEqual(second.style, baseStyle)
        XCTAssertEqual(first.background, 0xe8f4ff)
        XCTAssertEqual(second.background, 0xe8f4ff)
        XCTAssertEqual(first.color, 0x112233)
        XCTAssertEqual(second.color, 0x112233)
        XCTAssertEqual(first.size, -2)
        XCTAssertEqual(second.size, -2)

        // Rich-text runs sliced cleanly and valid on both halves.
        XCTAssertTrue(TreeSheetsRichText.validRuns(first))
        XCTAssertTrue(TreeSheetsRichText.validRuns(second))
        XCTAssertEqual(first.runs, [TextRun(start: 1, length: 2, style: boldStyle, color: 0xcc2200)]) // "😀中"
        XCTAssertEqual(second.runs, [TextRun(start: 0, length: 1, style: boldStyle, color: 0xcc2200)]) // "B"

        // Hyperlinks sliced cleanly and valid on both halves.
        XCTAssertTrue(TreeSheetsRichText.validLinks(first))
        XCTAssertTrue(TreeSheetsRichText.validLinks(second))
        XCTAssertEqual(first.links, [TextLink(start: 0, length: 3, internalLink: false, target: "https://treesheets.example")]) // "A😀中"
        XCTAssertEqual(second.links, [TextLink(start: 0, length: 2, internalLink: false, target: "https://treesheets.example")]) // "B🔗"

        // Undo cleanly restores original single cell!
        XCTAssertTrue(doc.canUndo)
        doc.undo()
        let restored = try XCTUnwrap(doc.doc.cell(at: [0]))
        XCTAssertNil(restored.grid)
        XCTAssertEqual(restored.text, richText)
        XCTAssertEqual(restored.image, 0)
        XCTAssertEqual(restored.runs, [TextRun(start: 1, length: 3, style: boldStyle, color: 0xcc2200)])
        XCTAssertEqual(restored.links, [TextLink(start: 0, length: 5, internalLink: false, target: "https://treesheets.example")])

        // 1d. Existing subgrid wrapping + `filtered` & `filteredRaw` path tracking (`document.h:4001-4015`)!
        var subSheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 50)
        var existingSub = try Grid(cols: 2, rows: 1)
        existingSub.cells[0].text = "SubA"
        existingSub.cells[1].text = "SubB"
        existingSub.cells[1].note = "MatchedSubNote"
        subSheet.root.modifyCell(at: [0]) { c in
            c.text = "Hello🚀World"
            c.note = "MatchedParentNote"
            c.image = 0
            c.grid = existingSub
        }
        subSheet.root.modifyCell(at: [1]) { $0.text = "UnmatchedSibling" }

        let subDoc = SheetDocument(doc: subSheet)
        try subDoc.applyFilter(.hasNote)
        XCTAssertEqual(subDoc.filteredRaw, Set([[0], [0, 1]]))
        XCTAssertEqual(subDoc.filtered, Set([[0], [0, 1]]))

        // Split `[0]` at UTF-16 offset 7 ("Hello🚀" = 5 + 2 UTF-16 code units -> scalar 6).
        subDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        subDoc.begin(.offset(7))
        XCTAssertTrue(try TreeSheetsEditCommands.execute("SPLITCELL", on: subDoc, options: &opts))

        // Verify C++ 2x1 outer grid structure: `(0,0)` -> 2x1 `[first, second]`, `(1,0)` -> `existingSub`!
        let outerGrid = try XCTUnwrap(subDoc.doc.cell(at: [0])?.grid)
        XCTAssertEqual(outerGrid.cols, 2)
        XCTAssertEqual(outerGrid.rows, 1)
        let splitPair = try XCTUnwrap(subDoc.doc.cell(at: [0, 0])?.grid)
        XCTAssertEqual(splitPair.cols, 2)
        XCTAssertEqual(splitPair.rows, 1)
        XCTAssertEqual(splitPair.cells[0].text, "Hello🚀")
        XCTAssertEqual(splitPair.cells[0].image, 0)
        XCTAssertEqual(splitPair.cells[1].text, "World")
        XCTAssertEqual(splitPair.cells[1].image, -1)
        XCTAssertEqual(subDoc.doc.cell(at: [0, 1, 0])?.text, "SubA")
        XCTAssertEqual(subDoc.doc.cell(at: [0, 1, 1])?.text, "SubB")

        // Selection must be on `second` (`[0, 0]` at `(1, 0)`) in inline edit at caret `0`.
        XCTAssertEqual(subDoc.doc.selection, GridSelection(grid: [0, 0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertEqual(subDoc.editing?.caret, Caret(start: 0, end: 0))

        // `filtered` and `filteredRaw` must preserve `[0]`, inherit onto `first` (`[0, 0, 0]`) & `second` (`[0, 0, 1]`),
        // AND remap existing subgrid match `[0, 1]` -> `[0, 1, 1]` without leaking `[0, 1, 0]`!
        let expectedFilterPaths: Set<CellPath> = [[0], [0, 0, 0], [0, 0, 1], [0, 1, 1]]
        XCTAssertEqual(subDoc.filteredRaw, expectedFilterPaths)
        XCTAssertEqual(subDoc.filtered, expectedFilterPaths)

        // Undo restores exact original structure AND filter sets!
        XCTAssertTrue(subDoc.canUndo)
        subDoc.undo()
        XCTAssertEqual(subDoc.doc.cell(at: [0])?.text, "Hello🚀World")
        XCTAssertEqual(subDoc.doc.cell(at: [0, 1])?.text, "SubB")
        XCTAssertEqual(subDoc.filteredRaw, Set([[0], [0, 1]]))
        XCTAssertEqual(subDoc.filtered, Set([[0], [0, 1]]))
    }

    // MARK: - 2. A_EDITNOTE Thin-Line Lazy Expand, Zero-Undo Unchanged-Note Hygiene & FILTER* `filteredRaw`

    func testEditNoteThinLineLazyExpansionZeroUndoHygieneAndFilterRawLiveExpansion() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.modifyCell(at: [0]) { c in
            c.text = "Alpha"
            c.note = "Original note"
            c.background = 0xffeecc
            c.style = TextStyleFlags([.bold]).rawValue
        }
        sheet.root.modifyCell(at: [1]) { $0.text = "Row0Peer" }
        sheet.root.modifyCell(at: [2]) { c in
            c.text = "Beta"
            c.background = 0xffeecc
            var sub = try! Grid(cols: 1, rows: 1)
            sub.cells[0].text = "BetaChild"
            c.grid = sub
        }
        sheet.root.modifyCell(at: [3]) { c in
            c.text = "Alpha"
            c.style = TextStyleFlags([.bold]).rawValue
        }

        let doc = SheetDocument(doc: sheet)
        doc.saved = doc.saveVersion
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)

        // 2a. Multi-cell non-thin selection throws exact C++ `OneCell()` (`document.h:3386`).
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try doc.setNote("Blocked")) { err in
            XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
        }
        XCTAssertFalse(doc.canUndo)
        XCTAssertFalse(doc.dirty)

        // Missing selection also throws `OneCell()`.
        doc.choose(nil)
        XCTAssertThrowsError(try doc.setNote("Blocked")) { err in
            XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
        }

        // 2b. Existing cell with identical note -> ZERO undo snapshot, stays clean (`document.h:3402`).
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try doc.setNote("Original note")
        XCTAssertFalse(doc.canUndo, "Unchanged note must NOT create an undo snapshot")
        XCTAssertFalse(doc.dirty, "Unchanged note must NOT mark document dirty")

        // 2c. Thin horizontal line (`w: 1, h: 0` at row 1):
        //     Committing empty note must NOT insert a row or create an undo step!
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        try doc.setNote("")
        XCTAssertEqual(doc.doc.root.grid?.rows, 2, "Empty note on thin row must NOT expand grid")
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        XCTAssertFalse(doc.canUndo)
        XCTAssertFalse(doc.dirty)

        // Committing non-empty note lazily expands thin row and sets note in ONE undoable transaction!
        try doc.setNote("Lazy row note")
        XCTAssertEqual(doc.doc.root.grid?.rows, 3)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        XCTAssertEqual(doc.one?.note, "Lazy row note")
        XCTAssertTrue(doc.canUndo)
        XCTAssertTrue(doc.dirty)

        // Single undo collapses the inserted row cleanly back to 2x2!
        XCTAssertTrue(doc.canUndo)
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        XCTAssertFalse(doc.dirty)

        // 2d. Thin vertical line (`w: 0, h: 1` at col 1):
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        try doc.setNote("")
        XCTAssertEqual(doc.doc.root.grid?.cols, 2, "Empty note on thin col must NOT expand grid")
        XCTAssertFalse(doc.dirty)

        try doc.setNote("Lazy col note")
        XCTAssertEqual(doc.doc.root.grid?.cols, 3)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertEqual(doc.one?.note, "Lazy col note")
        XCTAssertTrue(doc.canUndo)
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.cols, 2)

        // 2e. Verify all 4 filter commands (`FILTERNOTE`, `FILTERBYCELLBG`, `FILTERBYSTYLE`, `FILTERBYTEXT`)
        //     populate `filteredRaw` and support live `FILTERSHOWROWS` / `FILTERSHOWSUBGRIDS` / `FILTERUNION`!
        try doc.applyFilter(.hasNote)
        XCTAssertEqual(doc.filteredRaw, Set([[0]]))
        XCTAssertEqual(doc.filtered, Set([[0]]))
        doc.recomputeFilteredDisplay(options: FilterOptions(union: false, showSubgrids: false, showRows: true))
        XCTAssertEqual(doc.filtered, Set([[0], [1]]), "FILTERNOTE + showRows must expand row 0 live from filteredRaw")
        doc.recomputeFilteredDisplay(options: FilterOptions(union: false, showSubgrids: false, showRows: false))
        XCTAssertEqual(doc.filtered, Set([[0]]), "Turning showRows off must shrink back to filteredRaw")

        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try doc.applyFilter(.byCellBackground)
        XCTAssertEqual(doc.filteredRaw, Set([[0], [2]]))
        doc.recomputeFilteredDisplay(options: FilterOptions(union: false, showSubgrids: true, showRows: false))
        XCTAssertEqual(doc.filtered, Set([[0], [2], [2, 0]]), "FILTERBYCELLBG + showSubgrids must reveal BetaChild live")

        try doc.applyFilter(.byCellStyle)
        XCTAssertEqual(doc.filteredRaw, Set([[0], [3]]))
        doc.recomputeFilteredDisplay(options: FilterOptions(union: false, showSubgrids: false, showRows: true))
        XCTAssertEqual(doc.filtered, Set([[0], [1], [2], [3]]))

        try doc.applyFilter(.byCellText)
        XCTAssertEqual(doc.filteredRaw, Set([[0], [3]]))
        // Union with FILTERBYCELLBG (`[0], [2]`) -> `[0], [2], [3]`!
        try doc.applyFilter(.byCellBackground, options: FilterOptions(union: true, showSubgrids: false, showRows: false))
        XCTAssertEqual(doc.filteredRaw, Set([[0], [2], [3]]))
        XCTAssertEqual(doc.filtered, Set([[0], [2], [3]]))
    }

    // MARK: - 3 & 4. Full Workbench E2E (EDITNOTE Thin-Line, CASESENSITIVESEARCH Live, OPEN* Pickers, Middle-Click Close, A_OPEN Last-Dir)

    func testWorkbenchE2EEditNoteCaseSensitiveSearchPickersMiddleClickAndLastOpenDir() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave24E2E-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let dirA = tempDir.appendingPathComponent("dirA", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Pre-seed two CTS files in dirB (one template, one regular doc)
        var tmplSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        tmplSheet.root.modifyCell(at: [0]) { $0.text = "TemplateCell" }
        let tmplURL = dirB.appendingPathComponent("tmpl.cts")
        try TreeSheetsCTS.writeCTS(tmplSheet).write(to: tmplURL)

        var secondSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        secondSheet.root.modifyCell(at: [0]) { $0.text = "Alpha" }
        secondSheet.root.modifyCell(at: [1]) { $0.text = "beta" }
        secondSheet.root.modifyCell(at: [2]) { $0.text = "GAMMA" }
        secondSheet.root.modifyCell(at: [3]) { $0.text = "Delta" }
        let secondURL = dirB.appendingPathComponent("second.cts")
        try TreeSheetsCTS.writeCTS(secondSheet).write(to: secondURL)

        let session = try launchSession(userDataDir: profileDir)
        defer { session.terminateAndWait() }
        _ = try session.command("lang:en")

        // --- A. A_EDITNOTE thin-line dialog, lazy expand, cancel no-op, OneCell() & menu enablement ---
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let menusMulti = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menusMulti["EDITNOTE"]?["enabled"] as? Bool, false, "EDITNOTE menu must be disabled on multi-cell")

        let multiNoteAttempt = try session.command("EDITNOTE")
        XCTAssertTrue(multiNoteAttempt["activeDialog"] is NSNull)
        XCTAssertEqual(
            multiNoteAttempt["statusMessage"] as? String,
            "This operation works on a single selected cell only."
        )

        // Thin horizontal line at row 1 -> menu enabled, dialog opens with empty note, grid NOT expanded yet!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 0])
        let menusThin = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menusThin["EDITNOTE"]?["enabled"] as? Bool, true, "EDITNOTE menu must be enabled on thin selection")

        let thinDialogState = try session.command("EDITNOTE")
        let noteDialog = try XCTUnwrap(thinDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(noteDialog["kind"] as? String, "editNote")
        XCTAssertEqual(noteDialog["initialNote"] as? String, "")
        XCTAssertEqual(thinDialogState["rootRows"] as? Int, 2, "Opening EDITNOTE on thin line must NOT eagerly expand")

        // Cancelling dialog leaves grid unexpanded and clean
        let afterCancel = try session.command("dismissDialog")
        XCTAssertEqual(afterCancel["rootRows"] as? Int, 2)
        XCTAssertEqual(afterCancel["canUndo"] as? Bool, false)
        XCTAssertEqual(afterCancel["dirty"] as? Bool, false)

        // Committing empty note on thin line is a clean zero-undo no-op
        let afterEmptyCommit = try session.command("editNote", args: ["note": ""])
        XCTAssertEqual(afterEmptyCommit["rootRows"] as? Int, 2)
        XCTAssertEqual(afterEmptyCommit["canUndo"] as? Bool, false)
        XCTAssertEqual(afterEmptyCommit["dirty"] as? Bool, false)

        // Committing non-empty note lazily expands thin line in one undo step
        let afterNoteCommit = try session.command("editNote", args: ["note": "Thin E2E note"])
        XCTAssertEqual(afterNoteCommit["rootRows"] as? Int, 3)
        XCTAssertEqual(afterNoteCommit["note"] as? String, "Thin E2E note")
        XCTAssertEqual(afterNoteCommit["canUndo"] as? Bool, true)

        // FILTERNOTE + FILTERSHOWROWS live expansion via `filteredRaw`
        let filterNoteState = try session.command("FILTERNOTE")
        XCTAssertEqual(filterNoteState["filteredRawPaths"] as? [String], ["2"])
        XCTAssertEqual(filterNoteState["filteredPaths"] as? [String], ["2"])
        let expandedRows = try session.command("FILTERSHOWROWS")
        XCTAssertEqual(expandedRows["filteredPaths"] as? [String], ["2", "3"], "FILTERSHOWROWS must expand row live from filteredRaw")
        _ = try session.command("FILTERSHOWROWS") // restore off
        _ = try session.command("FILTEROFF")

        // --- B. A_OPEN lastOpenDirectory tracking on save & open (templates do NOT overwrite) ---
        let firstURL = dirA.appendingPathComponent("first.cts")
        let afterSaveFirst = try session.command("saveFile", args: ["path": firstURL.path])
        XCTAssertEqual(afterSaveFirst["lastOpenDirectory"] as? String, dirA.standardizedFileURL.path)
        XCTAssertEqual(afterSaveFirst["openPanelInitialDirectory"] as? String, dirA.standardizedFileURL.path)

        // Opening a file as template must NOT overwrite `lastOpenDirectory` (`system.h:555-557`).
        let afterTemplateOpen = try session.command("openFile", args: ["path": tmplURL.path, "asTemplate": true])
        XCTAssertEqual(afterTemplateOpen["lastOpenDirectory"] as? String, dirA.standardizedFileURL.path)

        // Opening a normal `.cts` file from `dirB` updates `lastOpenDirectory` to `dirB`.
        let afterOpenSecond = try session.command("openFile", args: ["path": secondURL.path])
        XCTAssertEqual(afterOpenSecond["lastOpenDirectory"] as? String, dirB.standardizedFileURL.path)
        XCTAssertEqual(afterOpenSecond["openPanelInitialDirectory"] as? String, dirB.standardizedFileURL.path)

        // --- C. A_CASESENSITIVESEARCH live search re-evaluation without jumping selection (`document.h:2823-2832`) ---
        // Active doc is `second.cts` with ["Alpha", "beta", "GAMMA", "Delta"].
        _ = try session.command("selectCell", args: ["path": [2]]) // Select "GAMMA"
        let beforeSearch = try session.command("setSearch", args: ["text": "alpha"])
        XCTAssertEqual(beforeSearch["caseSensitiveSearch"] as? Bool, true)
        XCTAssertEqual(beforeSearch["selectedPath"] as? [Int], [2])
        let revBeforeToggle = try XCTUnwrap(beforeSearch["revisionToken"] as? Int)

        // Toggle case-sensitive OFF: "alpha" matches "Alpha" -> status clears to "",
        // selection stays at [2] (no jump!), and revisionToken increments to refresh canvas highlights!
        let csOff = try session.command("CASESENSITIVESEARCH")
        XCTAssertEqual(csOff["caseSensitiveSearch"] as? Bool, false)
        XCTAssertEqual(csOff["statusMessage"] as? String, "")
        XCTAssertEqual(csOff["selectedPath"] as? [Int], [2], "CASESENSITIVESEARCH must NOT jump selection away")
        XCTAssertGreaterThan((csOff["revisionToken"] as? Int) ?? 0, revBeforeToggle)

        // Toggle case-sensitive ON: "alpha" no longer matches "Alpha" -> status immediately updates to
        // "No matches for search.", selection still stays at [2]!
        let csOn = try session.command("CASESENSITIVESEARCH")
        XCTAssertEqual(csOn["caseSensitiveSearch"] as? Bool, true)
        XCTAssertEqual(csOn["statusMessage"] as? String, "No matches for search.")
        XCTAssertEqual(csOn["selectedPath"] as? [Int], [2], "CASESENSITIVESEARCH must NOT jump selection away")

        // Toggle case-sensitive OFF again -> clears "No matches for search." immediately!
        let csOffAgain = try session.command("CASESENSITIVESEARCH")
        XCTAssertEqual(csOffAgain["caseSensitiveSearch"] as? Bool, false)
        XCTAssertEqual(csOffAgain["statusMessage"] as? String, "")
        XCTAssertEqual(csOffAgain["selectedPath"] as? [Int], [2])

        // --- D. A_OPENCELLCOLOR / A_OPENTEXTCOLOR / A_OPENBORDCOLOR / A_OPENIMGDROPDOWN (`document.h:2846-2865`) ---
        let pickerExpectations: [(cmd: String, expectedPicker: String)] = [
            ("OPENCELLCOLOR", "Cell"),
            ("OPENTEXTCOLOR", "Text"),
            ("OPENBORDCOLOR", "Border"),
            ("OPENIMGDROPDOWN", "Image")
        ]
        for (cmd, expectedPicker) in pickerExpectations {
            let cur = try session.command("inspect")
            if (cur["inspectorOpen"] as? Bool) == true {
                _ = try session.command("FORMAT")
            }
            let closed = try session.command("inspect")
            XCTAssertEqual(closed["inspectorOpen"] as? Bool, false)

            let opened = try session.command(cmd)
            XCTAssertEqual(opened["inspectorOpen"] as? Bool, true, "\(cmd) must open Format Inspector")
            XCTAssertEqual(opened["inspectorPicker"] as? String, expectedPicker, "\(cmd) must activate \(expectedPicker) picker")
        }

        // --- E. Notebook Tab Middle-Click Close (`EVT_AUINOTEBOOK_TAB_MIDDLE_DOWN`) ---
        let stateBeforeMiddleClick = try session.command("inspect")
        let openCountBefore = try XCTUnwrap(stateBeforeMiddleClick["openCount"] as? Int)
        XCTAssertGreaterThanOrEqual(openCountBefore, 2)
        let activeDocIDToMiddleClose = try XCTUnwrap(stateBeforeMiddleClick["documentID"] as? String)

        let middleClickResult = try session.command("testTabMiddleClick", args: ["documentID": activeDocIDToMiddleClose])
        let audit = try XCTUnwrap(middleClickResult["middleClickAudit"] as? [String: Any])
        XCTAssertEqual(audit["hitPassThrough"] as? Bool, true, "TabMiddleClickMonitorView must not intercept left-click/drag")
        XCTAssertEqual(audit["closedAfterButton3"] as? Int, 0, "Non-middle button 3 must not close tab")
        XCTAssertEqual(audit["closedAfterOutside"] as? Int, 0, "Middle click outside chip must not close tab")
        XCTAssertEqual(audit["closedAfterDragOut"] as? Int, 0, "Middle press inside + release outside must not close tab")
        XCTAssertEqual(audit["closeInvocations"] as? Int, 1, "Middle click inside chip must close tab once")
        XCTAssertEqual(audit["consumedDown"] as? Bool, true)
        XCTAssertEqual(audit["consumedUp"] as? Bool, true)
        XCTAssertEqual(middleClickResult["openCount"] as? Int, openCountBefore - 1, "Middle-clicked tab must be closed")

        // --- F. Persistence of `lastOpenDirectory` across app relaunch + missing-directory fallback ---
        session.terminateAndWait()

        let relaunched = try launchSession(userDataDir: profileDir)
        defer { relaunched.terminateAndWait() }
        let afterRelaunch = try relaunched.command("inspect")
        XCTAssertEqual(afterRelaunch["lastOpenDirectory"] as? String, dirB.standardizedFileURL.path)
        XCTAssertEqual(afterRelaunch["openPanelInitialDirectory"] as? String, dirB.standardizedFileURL.path)

        // Remove `dirB` from disk -> `openPanelInitialDirectory` must fall back to nil (matches `fn.DirExists()`).
        try FileManager.default.removeItem(at: dirB)
        let afterDirDeleted = try relaunched.command("inspect")
        XCTAssertTrue(afterDirDeleted["openPanelInitialDirectory"] is NSNull, "Deleted lastOpenDirectory must fall back cleanly to nil")
    }
}
