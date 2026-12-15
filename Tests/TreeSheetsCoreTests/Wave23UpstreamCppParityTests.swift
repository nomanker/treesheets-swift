import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 23 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `REPLACEONCE` / `REPLACEONCEJ` / `REPLACEALL`, `CLEARSEARCH` / `CLEARREPLACE` canvas focus,
///    and `SCALED` status messages (`document.h:2866-2906`, `grid.h:492-497, 1076-1084`,
///    `cell.h:701-710`, `text.h:24-29, 1386-1405`).
/// 2. `Grid::SetOrient()` (`grid.h:96, 140-143, 635, 713, 886, 1265`) and cyclic `Move`
///    (`MUP`/`MDOWN`/`MLEFT`/`MRIGHT`, `grid.h:876-882`) `filtered`/`filteredRaw` path tracking.
/// 3. `CSVImport` multi-line quoted fields, doubled quotes, control filtering, and ragged rows
///    (`grid.h:1086-1136`, `system.h:666-696`).
/// 4. `Document::Sort` exact guard, multi-column wrap tie-breaking, case-insensitive stability,
///    and `filtered`/`filteredRaw` path tracking (`document.h:4335-4347`, `grid.h:1272-1296`).
final class Wave23UpstreamCppParityTests: XCTestCase {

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
                throw NSError(domain: "Wave23Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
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
            throw NSError(domain: "Wave23Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
    }

    private func runEdit(_ id: String, on doc: SheetDocument, options: EditCommandOptions = EditCommandOptions()) throws {
        let handled = try TreeSheetsEditCommands.execute(id, on: doc, options: options)
        XCTAssertTrue(handled, "Expected edit command \(id) to be handled")
    }

    // MARK: - Deliverable 1: Replace (`REPLACEONCE` / `REPLACEONCEJ` / `REPLACEALL`), `CLEARSEARCH` / `CLEARREPLACE`, `SCALED`

    func testReplaceOnceNonRecursiveDirectSelectionAndReplaceAllParity() throws {
        // 1. `REPLACEONCE` replaces ONLY direct selected cells (`Grid::ReplaceStr`, `grid.h:1076-1084`),
        //    NOT nested subgrids!
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        var parentWithSub = Cell(text: "foo header", grid: try Grid(cols: 1, rows: 1))
        parentWithSub.grid!.cells[0].text = "foo nested"
        sheet.root.grid!.cells[0] = parentWithSub
        sheet.root.grid!.cells[1] = Cell(text: "foo sibling")
        sheet.root.grid!.cells[2] = Cell(text: "foo third")

        let doc = SheetDocument(doc: sheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        let countOnce = doc.replace(mode: .once, term: "foo", replacement: "bar\u{0007}\u{0001}")
        XCTAssertEqual(countOnce, 2)
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "bar   header", "FilterControls must map <0x20 1-for-1 to space")
        XCTAssertEqual(doc.doc.cell(at: [1])?.text, "bar   sibling")
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.text, "foo nested", "REPLACEONCE must NOT recurse into nested subgrids (grid.h:1078)")
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "foo third")

        // 2. `REPLACEONCEJ` replaces direct selection and jumps to the next match;
        //    on the final match, `nextMatch` is `nil`!
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let j1 = doc.replaceDetailed(mode: .onceAndNext, term: "foo", replacement: "baz")
        XCTAssertEqual(j1.replacedCount, 0)
        XCTAssertEqual(j1.nextMatch, [0, 0], "REPLACEONCEJ must jump to next matching cell")
        XCTAssertEqual(doc.onePath, [0, 0])

        let j2 = doc.replaceDetailed(mode: .onceAndNext, term: "foo", replacement: "baz")
        XCTAssertEqual(j2.replacedCount, 1)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.text, "baz nested")
        XCTAssertEqual(j2.nextMatch, [2])
        XCTAssertEqual(doc.onePath, [2])

        let j3 = doc.replaceDetailed(mode: .onceAndNext, term: "foo", replacement: "baz")
        XCTAssertEqual(j3.replacedCount, 1)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "baz third")
        XCTAssertNil(j3.nextMatch, "No more matches after replacing final occurrence")

        // 3. `REPLACEALL` with `restrictToView`:
        //    - starts at `doc.view`, skips start node's own text (`FindReplaceAllStart`, `cell.h:701-704`)
        //    - skips `folded` subgrid interiors (`cell.h:707`) while STILL replacing the folded cell's own header text
        //    - skips `tiny` cells (`grid.h:494`)
        //    - preserves rich-text `runs` & `links` via first-replaced-char inheritance (`text.h:52-58`)
        var sAll = Sheet.makeEmpty(cols: 2, rows: 1)
        sAll.root.grid!.cells[0] = Cell(text: "tok outside")

        var viewGrid = try Grid(cols: 3, rows: 1)
        // [1, 0]: rich text with bold run + hyperlink covering "tok"
        var richCell = Cell(text: "go tok end")
        TreeSheetsRichText.setStyle(&richCell, flag: .bold, on: true, range: (3, 6))
        TreeSheetsRichText.setLink(&richCell, start: 3, end: 6, target: "https://example.com", internalLink: false)
        viewGrid.cells[0] = richCell

        // [1, 1]: folded subgrid — header text SHOULD be replaced, interior SHOULD be skipped when restricted
        var foldedCell = Cell(text: "tok header", grid: try Grid(cols: 1, rows: 1))
        foldedCell.grid!.folded = true
        foldedCell.grid!.cells[0].text = "tok folded-child"
        viewGrid.cells[1] = foldedCell

        // [1, 2]: tiny cell (`size = 8`, so at baseSize=12 depth=1 rawPt = 12-1-8 = 3 <= 4 -> tiny!)
        var tinyCell = Cell(text: "tok tiny")
        tinyCell.size = 8
        viewGrid.cells[2] = tinyCell

        sAll.root.grid!.cells[1] = Cell(text: "tok view-root", grid: viewGrid)
        let dAll = SheetDocument(doc: sAll)
        dAll.doc.view = [1]

        let replacedRestricted = dAll.replace(
            mode: .all,
            term: "tok",
            replacement: "TOKEN",
            caseSensitive: true,
            restrictToView: true,
            viewOptions: ViewOptions(baseSize: 12, shrink: true)
        )
        XCTAssertEqual(replacedRestricted, 2)
        XCTAssertEqual(dAll.doc.cell(at: [0])?.text, "tok outside", "Cells outside doc.view must be untouched when restrictToView=true")
        XCTAssertEqual(dAll.doc.cell(at: [1])?.text, "tok view-root", "FindReplaceAllStart must skip start node's own text")
        XCTAssertEqual(dAll.doc.cell(at: [1, 0])?.text, "go TOKEN end")
        XCTAssertEqual(dAll.doc.cell(at: [1, 0])?.runs, [TextRun(start: 3, length: 5, style: TextStyleFlags.bold.rawValue)], "Replacement must inherit first replaced char's run style")
        XCTAssertEqual(dAll.doc.cell(at: [1, 0])?.links, [TextLink(start: 3, length: 5, internalLink: false, target: "https://example.com")], "Replacement must inherit first replaced char's hyperlink")
        XCTAssertEqual(dAll.doc.cell(at: [1, 1])?.text, "TOKEN header", "Non-tiny folded owner cell's own text must be replaced")
        XCTAssertEqual(dAll.doc.cell(at: [1, 1, 0])?.text, "tok folded-child", "Folded subgrid interior must be skipped when restrictToView=true")
        XCTAssertEqual(dAll.doc.cell(at: [1, 2])?.text, "tok tiny", "Tiny cell must be skipped when restrictToView=true")

        // Unrestricted `REPLACEALL` replaces inside folded subgrids, tiny cells, and outside view,
        // while still skipping root `[]` itself and preserving `R022` clean/redo on 0 matches.
        let replacedUnrestricted = dAll.replace(mode: .all, term: "tok", replacement: "ALL", restrictToView: false)
        XCTAssertEqual(replacedUnrestricted, 4)
        XCTAssertEqual(dAll.doc.cell(at: [0])?.text, "ALL outside")
        XCTAssertEqual(dAll.doc.cell(at: [1])?.text, "ALL view-root")
        XCTAssertEqual(dAll.doc.cell(at: [1, 1, 0])?.text, "ALL folded-child")
        XCTAssertEqual(dAll.doc.cell(at: [1, 2])?.text, "ALL tiny")

        // R022 clean + redo preservation when 0 matches
        let dR022 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        dR022.change { dR022.modifyOne { $0.text = "Keep" } }
        dR022.undo()
        XCTAssertFalse(dR022.dirty)
        XCTAssertTrue(dR022.canRedo)
        XCTAssertEqual(dR022.replace(mode: .all, term: "Absent", replacement: "Z"), 0)
        XCTAssertFalse(dR022.dirty)
        XCTAssertTrue(dR022.canRedo)
    }

    func testWorkbenchReplaceStatusClearSearchReplaceFocusAndScaledStatusE2E() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-wave23-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        var first = Cell(text: "Alpha top", grid: try Grid(cols: 1, rows: 1))
        first.grid!.cells[0].text = "Alpha child"
        sheet.root.grid!.cells[0] = first
        sheet.root.grid!.cells[1] = Cell(text: "Alpha second")
        let ctsURL = tmpDir.appendingPathComponent("replace-e2e.cts")
        try TreeSheetsCTS.writeCTS(sheet).write(to: ctsURL)

        let session = try launchSession(userDataDir: tmpDir.appendingPathComponent("profile"), extraArgs: [ctsURL.path])
        defer { session.terminateAndWait() }

        // Start in English to assert exact upstream C++ English strings, then verify Chinese translations too.
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 1. Empty search -> "No search."
        _ = try session.command("setSearch", args: ["text": ""])
        let noSearch = try session.command("runCommand", args: ["id": "REPLACEONCE"])
        XCTAssertEqual(noSearch["statusMessage"] as? String, "No search.")

        // 2. No selection on REPLACEONCE -> "This operation requires a selection."
        _ = try session.command("setSearch", args: ["text": "Alpha"])
        _ = try session.command("setReplace", args: ["text": "Beta"])
        _ = try session.command("select", args: ["clear": true])
        let noSel = try session.command("runCommand", args: ["id": "REPLACEONCE"])
        XCTAssertEqual(noSel["statusMessage"] as? String, "This operation requires a selection.")

        // 3. REPLACEONCE on [0]: direct cell replaced, nested child untouched, status = "Text has been replaced."
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let afterOnce = try session.command("runCommand", args: ["id": "REPLACEONCE"])
        XCTAssertEqual(afterOnce["statusMessage"] as? String, "Text has been replaced.")
        let topCell = try session.command("getState", args: ["path": "0"])
        let nestedCell = try session.command("getState", args: ["path": "0.0"])
        XCTAssertEqual(topCell["cellText"] as? String, "Beta top")
        XCTAssertEqual(nestedCell["cellText"] as? String, "Alpha child")

        // 4. REPLACEONCEJ on [0, 0]: replaces nested child and jumps to [1] (status ""),
        //    then REPLACEONCEJ on [1]: replaces final match -> "No matches for search."
        _ = try session.command("select", args: ["grid": [0], "x": 0, "y": 0, "w": 1, "h": 1])
        let afterJ1 = try session.command("runCommand", args: ["id": "REPLACEONCEJ"])
        XCTAssertEqual(afterJ1["statusMessage"] as? String, "")
        XCTAssertEqual(afterJ1["selectedPath"] as? [Int], [1])
        let afterJ2 = try session.command("runCommand", args: ["id": "REPLACEONCEJ"])
        XCTAssertEqual(afterJ2["statusMessage"] as? String, "No matches for search.")
        let secondCell = try session.command("getState", args: ["path": "1"])
        XCTAssertEqual(secondCell["cellText"] as? String, "Beta second")

        // 5. CLEARSEARCH & CLEARREPLACE live-window focus restoration onto MetalCanvasView (`document.h:2889-2899`)
        let focusReply = try session.command("testClearSearchReplaceFocus")
        let focusReport = try XCTUnwrap(focusReply["clearSearchReplaceFocusReport"] as? [String: Any])
        XCTAssertEqual(focusReport["searchFieldFocusedBeforeClear"] as? Bool, true)
        XCTAssertEqual(focusReport["searchQueryAfterClear"] as? String, "")
        XCTAssertEqual(focusReport["canvasFocusedAfterClearSearch"] as? Bool, true, "CLEARSEARCH must restore focus to MetalCanvasView")
        XCTAssertEqual(focusReport["replaceFieldFocusedBeforeClear"] as? Bool, true)
        XCTAssertEqual(focusReport["replaceTextAfterClear"] as? String, "")
        XCTAssertEqual(focusReport["canvasFocusedAfterClearReplace"] as? Bool, true, "CLEARREPLACE must restore focus to MetalCanvasView")

        // 6. SCALED exact localized status messages (English + Simplified Chinese) (`document.h:2901-2906`)
        let scaledOn = try session.command("runCommand", args: ["id": "SCALED"])
        XCTAssertEqual(scaledOn["scaled"] as? Bool, true)
        XCTAssertEqual(
            scaledOn["statusMessage"] as? String,
            "Now viewing TreeSheet to fit to the screen exactly, press F12 to return to normal."
        )
        let scaledOff = try session.command("runCommand", args: ["id": "SCALED"])
        XCTAssertEqual(scaledOff["scaled"] as? Bool, false)
        XCTAssertEqual(scaledOff["statusMessage"] as? String, "1:1 scale restored.")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let scaledOnZh = try session.command("runCommand", args: ["id": "SCALED"])
        XCTAssertEqual(
            scaledOnZh["statusMessage"] as? String,
            "当前正在以自适应屏幕缩放查看 TreeSheet，按 F12 恢复正常缩放。"
        )
        let scaledOffZh = try session.command("runCommand", args: ["id": "SCALED"])
        XCTAssertEqual(scaledOffZh["statusMessage"] as? String, "已恢复 1:1 缩放。")
    }

    // MARK: - Deliverable 2: `Grid::SetOrient()` & Cyclic `Move` Filter-Path Tracking

    func testGridSetOrientAcrossCreationInsertDeleteExpandTransposeAndHierarchySwap() throws {
        // 1. Creation (`grid.h:96`)
        XCTAssertTrue(try Grid(cols: 3, rows: 1).horizontal)
        XCTAssertFalse(try Grid(cols: 1, rows: 3).horizontal)
        XCTAssertFalse(try Grid(cols: 2, rows: 2).horizontal)
        XCTAssertFalse(try Grid(cols: 1, rows: 1).horizontal)

        // 2. Insert & DeleteCells (`grid.h:635, 713`) preserve `horizontal` when `cols == rows`
        var g = try Grid(cols: 1, rows: 1)
        XCTAssertFalse(g.horizontal)
        try TreeSheetsGrids.insert(in: &g, axis: .column, index: 1, count: 1) // 2x1 -> true
        XCTAssertTrue(g.horizontal)
        try TreeSheetsGrids.insert(in: &g, axis: .row, index: 1, count: 1) // 2x2 -> preserves true!
        XCTAssertTrue(g.horizontal, "SetOrient must preserve horizontal=true when cols == rows")
        try TreeSheetsGrids.insert(in: &g, axis: .row, index: 2, count: 1) // 2x3 -> false
        XCTAssertFalse(g.horizontal)

        // 3. ThinExpand + DeleteCells via `SheetDocument` (`expand` / `removeCells`)
        let sDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        XCTAssertFalse(sDoc.doc.root.grid!.horizontal)
        sDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1)) // vertical thin line -> inserts col -> 2x1
        _ = try TreeSheetsGrids.expand(in: &sDoc.doc)
        XCTAssertEqual(sDoc.doc.root.grid?.cols, 2)
        XCTAssertEqual(sDoc.doc.root.grid?.rows, 1)
        XCTAssertTrue(sDoc.doc.root.grid!.horizontal)

        // Delete col 1 -> shrinks back to 1x1 while remembering horizontal=true!
        sDoc.doc.root.grid!.cells[0].text = "Keep"
        sDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        _ = try TreeSheetsGrids.removeCells(in: &sDoc.doc)
        XCTAssertEqual(sDoc.doc.root.grid?.cols, 1)
        XCTAssertEqual(sDoc.doc.root.grid?.rows, 1)
        XCTAssertTrue(sDoc.doc.root.grid!.horizontal, "Shrinking 2x1 to 1x1 must preserve horizontal=true (grid.h:635)")

        // 4. Transpose (`grid.h:1265`)
        var rect = try Grid(cols: 3, rows: 1)
        XCTAssertTrue(rect.horizontal)
        TreeSheetsGrids.transpose(&rect) // 1x3 -> false
        XCTAssertEqual(rect.cols, 1)
        XCTAssertEqual(rect.rows, 3)
        XCTAssertFalse(rect.horizontal)
        TreeSheetsGrids.transpose(&rect) // 3x1 -> true
        XCTAssertTrue(rect.horizontal)

        var squareHoriz = try Grid(cols: 2, rows: 1)
        try TreeSheetsGrids.insert(in: &squareHoriz, axis: .row, index: 1) // 2x2 with horizontal=true
        XCTAssertTrue(squareHoriz.horizontal)
        TreeSheetsGrids.transpose(&squareHoriz) // still 2x2 -> preserves true
        XCTAssertTrue(squareHoriz.horizontal)

        // 5. Legacy JSON without `"horizontal"` key decodes via `cols > rows` fallback
        let legacyJSON = """
        {"cols":3,"rows":1,"widths":[80,80,80],"border":10526880,"spacing":3,"folded":false,"cells":[\
        {"text":"a","type":0,"background":16777215,"color":0,"draw":0,"align":0,"valign":0,"vertical":true,"note":"","size":0,"style":0,"image":-1,"edited":0,"runs":[],"links":[]},\
        {"text":"b","type":0,"background":16777215,"color":0,"draw":0,"align":0,"valign":0,"vertical":true,"note":"","size":0,"style":0,"image":-1,"edited":0,"runs":[],"links":[]},\
        {"text":"c","type":0,"background":16777215,"color":0,"draw":0,"align":0,"valign":0,"vertical":true,"note":"","size":0,"style":0,"image":-1,"edited":0,"runs":[],"links":[]}]}
        """.data(using: .utf8)!
        let decodedLegacy = try JSONDecoder().decode(Grid.self, from: legacyJSON)
        XCTAssertTrue(decodedLegacy.horizontal)
    }

    func testCyclicMoveRemapsFilteredAndFilteredRawIncludingNestedChildrenAndUndo() throws {
        // 3x2 grid with nested subgrid inside (0,0), plus `filterShowRows` creating distinct `filtered` vs `filteredRaw`
        var sheet = Sheet.makeEmpty(cols: 3, rows: 2)
        var cellA = Cell(text: "A", grid: try Grid(cols: 1, rows: 2))
        cellA.grid!.cells[0].text = "needle-sub"
        cellA.grid!.cells[1].text = "other-sub"
        sheet.root.grid![0, 0] = cellA
        sheet.root.grid![1, 0] = Cell(text: "B")
        sheet.root.grid![2, 0] = Cell(text: "C")
        sheet.root.grid![0, 1] = Cell(text: "D")
        sheet.root.grid![1, 1] = Cell(text: "E needle-row")
        sheet.root.grid![2, 1] = Cell(text: "F")

        let doc = SheetDocument(doc: sheet)
        try doc.applyFilter(
            .search(term: "needle", caseSensitive: false),
            options: FilterOptions(union: false, showSubgrids: false, showRows: true)
        )
        // Raw matches: [0, 0] ("needle-sub") and [4] ("E needle-row").
        // Displayed `filtered` with `showRows: true`:
        // - Row 0 has ancestor [0] (contains raw match [0, 0]), and inside [0] row 0 has [0, 0]
        // - Row 1 has [3] ("D"), [4] ("E needle-row"), [5] ("F") because [4] matched!
        XCTAssertEqual(doc.filteredRaw, Set([[0, 0], [4]]))
        let initialFiltered = try XCTUnwrap(doc.filtered)
        XCTAssertTrue(initialFiltered.contains([0, 0]))
        XCTAssertTrue(initialFiltered.contains([3]))
        XCTAssertTrue(initialFiltered.contains([4]))
        XCTAssertTrue(initialFiltered.contains([5]))

        // 1. Multi-cell 2x1 selection [B, C] at (x=1, y=0, w=2, h=1) wrapping MRIGHT across row 0 boundary!
        //    Row 0 `[A, B, C]` -> swap(2,0)=`[C, B, A]` -> swap(1,2)=`[C, A, B]`
        //    So A moves 0 -> 1 (nested [0, 0] -> [1, 0]!), B moves 1 -> 2, C moves 2 -> 0.
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 2, h: 1))
        try runEdit("MRIGHT", on: doc)
        XCTAssertEqual([doc.doc.root.grid![0, 0].text, doc.doc.root.grid![1, 0].text, doc.doc.root.grid![2, 0].text], ["C", "A", "B"])
        XCTAssertEqual(doc.doc.cell(at: [1, 0])?.text, "needle-sub")
        XCTAssertEqual(doc.filteredRaw, Set([[1, 0], [4]]), "Nested child path in filteredRaw must follow wrapped MRIGHT")
        XCTAssertTrue(doc.filtered?.contains([1, 0]) == true, "Nested child path in filtered must follow wrapped MRIGHT")
        XCTAssertFalse(doc.filtered?.contains([0, 0]) == true)
        // Selection stays at (x=1, y=0, w=2, h=1) because nx=2 + w=2 > cols=3 (`selection.h:152`)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 2, h: 1))

        // 2. Multi-cell 2x1 selection [E, F] at (x=1, y=1, w=2, h=1) moving MUP to row 0 (swapping with [A, B])!
        //    [1] (A, containing [1, 0]) swaps with [4] (E); [2] (B) swaps with [5] (F).
        doc.choose(GridSelection(grid: [], x: 1, y: 1, w: 2, h: 1))
        try runEdit("MUP", on: doc)
        XCTAssertEqual(doc.doc.root.grid![1, 0].text, "E needle-row")
        XCTAssertEqual(doc.doc.root.grid![1, 1].text, "A")
        XCTAssertEqual(doc.doc.cell(at: [4, 0])?.text, "needle-sub")
        XCTAssertEqual(doc.filteredRaw, Set([[4, 0], [1]]), "Both direct and nested filteredRaw paths must swap across MUP")
        XCTAssertTrue(doc.filtered?.contains([4, 0]) == true)
        XCTAssertTrue(doc.filtered?.contains([1]) == true)
        XCTAssertTrue(doc.filtered?.contains([2]) == true, "showRows sibling F carried its filtered flag from [5] to [2]")
        XCTAssertTrue(doc.filtered?.contains([3]) == true, "Unmoved cell D kept its filtered flag at [3]")

        // 3. Undo both moves cleanly restores BOTH filtered and filteredRaw!
        doc.undo()
        XCTAssertEqual(doc.filteredRaw, Set([[1, 0], [4]]))
        XCTAssertEqual(doc.doc.cell(at: [1, 0])?.text, "needle-sub")
        doc.undo()
        XCTAssertEqual(doc.filteredRaw, Set([[0, 0], [4]]))
        XCTAssertEqual(doc.filtered, initialFiltered)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.text, "needle-sub")
    }

    // MARK: - Deliverable 3: `CSVImport` Multi-Line Quoted Fields & Control Filtering

    func testCSVImportMultiLineQuotedFieldsDoubledQuotesControlFilterAndRaggedRows() throws {
        // 1. Direct `TreeSheetsExchange.delimited` with `,`, `;`, and `\t`
        let csvInput =
            "\"Line 1\nLine 2\",\"Say \"\"Hi\"\"\",plain\u{0007}bell\n"
            + "\"CRLF\r\nJoin\",a\u{0001}b,\"multi\rline\nquote\",extraCol\n"
            + "short"
        let csvGrid = try TreeSheetsExchange.delimited(csvInput, separator: ",")
        XCTAssertEqual(csvGrid.cols, 4, "Ragged rows must expand column count to widest row")
        XCTAssertEqual(csvGrid.rows, 3)
        XCTAssertTrue(csvGrid.horizontal, "4x3 imported grid must have SetOrient horizontal=true")
        XCTAssertEqual(csvGrid[0, 0].text, "Line 1 Line 2")
        XCTAssertEqual(csvGrid[1, 0].text, "Say \"Hi\"")
        XCTAssertEqual(csvGrid[2, 0].text, "plain bell")
        XCTAssertEqual(csvGrid[3, 0].text, "")
        XCTAssertEqual(csvGrid[0, 1].text, "CRLF Join")
        XCTAssertEqual(csvGrid[1, 1].text, "a b")
        XCTAssertEqual(csvGrid[2, 1].text, "multi line quote")
        XCTAssertEqual(csvGrid[3, 1].text, "extraCol")
        XCTAssertEqual(csvGrid[0, 2].text, "short")
        XCTAssertEqual(csvGrid[1, 2].text, "")

        // Semicolon CSV with embedded tab control char filtered to space
        let semiGrid = try TreeSheetsExchange.delimited("\"A\nB\";\"C\"\"D\";E\tF\n1", separator: ";")
        XCTAssertEqual(semiGrid.cols, 3)
        XCTAssertEqual(semiGrid.rows, 2)
        XCTAssertEqual(semiGrid[0, 0].text, "A B")
        XCTAssertEqual(semiGrid[1, 0].text, "C\"D")
        XCTAssertEqual(semiGrid[2, 0].text, "E F")
        XCTAssertEqual(semiGrid[0, 1].text, "1")
        XCTAssertEqual(semiGrid[1, 1].text, "")

        // TSV with multi-line quoted field & unclosed quote at EOF
        let tsvGrid = try TreeSheetsExchange.delimited("\"row1a\nrow1b\"\tcol2\n\"unclosed\nline2", separator: "\t")
        XCTAssertEqual(tsvGrid.cols, 2)
        XCTAssertEqual(tsvGrid.rows, 2)
        XCTAssertEqual(tsvGrid[0, 0].text, "row1a row1b")
        XCTAssertEqual(tsvGrid[1, 0].text, "col2")
        XCTAssertEqual(tsvGrid[0, 1].text, "unclosed line2")
        XCTAssertEqual(tsvGrid[1, 1].text, "")

        // 2. E2E `IMPTXTC`, `IMPTXTS`, `IMPTXTT` through `TreeSheetsApp`
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-wave23-csv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let csvFile = tmpDir.appendingPathComponent("multi.csv")
        try "\"One\r\nTwo\",\"Q\"\"U\"\"O\",tail\u{000B}x\nr2a,r2b,r2c,r2d\n".write(to: csvFile, atomically: true, encoding: .utf8)
        let semiFile = tmpDir.appendingPathComponent("semi.csv")
        try "\"S1\nS2\";\"K\"\"V\"\n".write(to: semiFile, atomically: true, encoding: .utf8)
        let tsvFile = tmpDir.appendingPathComponent("tab.tsv")
        try "\"T1\nT2\"\tval\u{0007}\n".write(to: tsvFile, atomically: true, encoding: .utf8)

        let session = try launchSession(userDataDir: tmpDir.appendingPathComponent("profile"))
        defer { session.terminateAndWait() }

        let impCSV = try session.command("importFile", args: ["path": csvFile.path, "commandID": "IMPTXTC"])
        XCTAssertEqual(impCSV["rootCols"] as? Int, 4)
        XCTAssertEqual(impCSV["rootRows"] as? Int, 2)
        XCTAssertEqual((try session.command("getState", args: ["path": "0"]))["cellText"] as? String, "One Two")
        XCTAssertEqual((try session.command("getState", args: ["path": "1"]))["cellText"] as? String, "Q\"U\"O")
        XCTAssertEqual((try session.command("getState", args: ["path": "2"]))["cellText"] as? String, "tail x")
        XCTAssertEqual((try session.command("getState", args: ["path": "7"]))["cellText"] as? String, "r2d")

        let impSemi = try session.command("importFile", args: ["path": semiFile.path, "commandID": "IMPTXTS"])
        XCTAssertEqual(impSemi["rootCols"] as? Int, 2)
        XCTAssertEqual(impSemi["rootRows"] as? Int, 1)
        XCTAssertEqual((try session.command("getState", args: ["path": "0"]))["cellText"] as? String, "S1 S2")
        XCTAssertEqual((try session.command("getState", args: ["path": "1"]))["cellText"] as? String, "K\"V")

        let impTSV = try session.command("importFile", args: ["path": tsvFile.path, "commandID": "IMPTXTT"])
        XCTAssertEqual(impTSV["rootCols"] as? Int, 2)
        XCTAssertEqual(impTSV["rootRows"] as? Int, 1)
        XCTAssertEqual((try session.command("getState", args: ["path": "0"]))["cellText"] as? String, "T1 T2")
        XCTAssertEqual((try session.command("getState", args: ["path": "1"]))["cellText"] as? String, "val ")
    }

    // MARK: - Deliverable 4: `Document::Sort` Exact Guard, Multi-Column Wrap Tie-Breaking & Filter Tracking

    func testSortExactGuardMultiColumnWrapTieBreakingStabilityAndFilterTracking() throws {
        // 3 columns x 4 rows:
        // Row 0: ["zeta",  "Group", "mid"]  (note="r0")
        // Row 1: ["alpha", "group", "mid"]  (note="r1")
        // Row 2: ["alpha", "GROUP", "mid"]  (note="r2")  <- case-insensitively equal to Row 1 on ALL 3 cols!
        // Row 3: ["beta",  "group", "aardvark"] (note="r3")
        var sheet = Sheet.makeEmpty(cols: 3, rows: 4)
        let rowsData: [(String, String, String, String)] = [
            ("zeta",  "Group", "mid",      "r0"),
            ("alpha", "group", "mid",      "r1"),
            ("alpha", "GROUP", "mid",      "r2"),
            ("beta",  "group", "aardvark", "r3")
        ]
        for (y, r) in rowsData.enumerated() {
            sheet.root.grid![0, y] = Cell(text: r.0, note: r.3)
            sheet.root.grid![1, y] = Cell(text: r.1)
            sheet.root.grid![2, y] = Cell(text: r.2)
        }
        // Attach a nested child to row 0 col 2 to verify nested filter path tracking across sort!
        var nestedGrid = try Grid(cols: 1, rows: 1)
        nestedGrid.cells[0].text = "tag-deep"
        sheet.root.grid![2, 0].grid = nestedGrid

        let doc = SheetDocument(doc: sheet)

        // 1. Guard checks (`document.h:4336`: `if (selected.xs != 1 && selected.ys <= 1)`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1)) // 2x1 -> REJECT
        XCTAssertThrowsError(try runEdit("SORT", on: doc)) { err in
            XCTAssertEqual(
                err.localizedDescription,
                "Can't sort: make a 1xN selection to indicate what column to sort on, and what rows to affect"
            )
        }
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1)) // 0x1 thin -> REJECT
        XCTAssertThrowsError(try runEdit("SORTD", on: doc))

        // 1x1 passes C++ guard as a clean no-op (must NOT mark dirty or push bogus undo)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runEdit("SORT", on: doc)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)

        // 2. Apply filter with `showRows: true` so `filtered` != `filteredRaw`:
        //    Match "tag-deep" at [2, 0] (row 0, col 2, child 0) OR "aardvark" at [11] (row 3, col 2).
        try doc.applyFilter(
            .search(term: "tag-deep", caseSensitive: true),
            options: FilterOptions(union: false, showSubgrids: false, showRows: true)
        )
        try doc.applyFilter(
            .search(term: "aardvark", caseSensitive: true),
            options: FilterOptions(union: true, showSubgrids: false, showRows: true)
        )
        XCTAssertEqual(doc.filteredRaw, Set([[2, 0], [11]]))
        let preSortFiltered = try XCTUnwrap(doc.filtered)
        XCTAssertTrue(preSortFiltered.contains([2, 0]))
        XCTAssertTrue(preSortFiltered.contains([9]))  // row 3 col 0 via showRows
        XCTAssertTrue(preSortFiltered.contains([10])) // row 3 col 1 via showRows
        XCTAssertTrue(preSortFiltered.contains([11])) // row 3 col 2 raw match

        // 3. Multi-column M×N selection (2x4) starting at `sel.x = 1`!
        //    Compare order: col 1 ("group" all tie case-insensitively!), then col 2 ("aardvark" < "mid"),
        //    then wrap around to col 0 ("alpha" == "alpha" < "zeta")!
        //    Expected ascending order: r3 ("aardvark"), r1 ("alpha","mid"), r2 ("alpha","mid" stable!), r0 ("zeta","mid")!
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 2, h: 4))
        try runEdit("SORT", on: doc)
        let ascNotes = (0..<4).map { doc.doc.root.grid![0, $0].note }
        XCTAssertEqual(ascNotes, ["r3", "r1", "r2", "r0"], "Sort must wrap (k + sel.x) % xs case-insensitively and stay stable")

        // Verify BOTH `filtered` and `filteredRaw` followed r3 (row 3 -> row 0) and r0's nested child (row 0 -> row 3)!
        XCTAssertEqual(doc.filteredRaw, Set([[11, 0], [2]]))
        XCTAssertEqual(doc.doc.cell(at: [11, 0])?.text, "tag-deep")
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "aardvark")
        XCTAssertTrue(doc.filtered?.contains([11, 0]) == true)
        XCTAssertTrue(doc.filtered?.contains([0]) == true)
        XCTAssertTrue(doc.filtered?.contains([1]) == true)
        XCTAssertTrue(doc.filtered?.contains([2]) == true)

        // 4. `SORTD` on same `sel.x = 1` selection:
        //    Descending order: col 1 ties, col 2 ("mid" > "aardvark"), wrap to col 0 ("zeta" > "alpha"),
        //    and r1 MUST STILL precede r2 (stable_sort preserves original order of ties even in descending mode!).
        try runEdit("SORTD", on: doc)
        let descNotes = (0..<4).map { doc.doc.root.grid![0, $0].note }
        XCTAssertEqual(descNotes, ["r0", "r1", "r2", "r3"], "SORTD must wrap columns descending while keeping equal rows stable")
        XCTAssertEqual(doc.filteredRaw, Set([[2, 0], [11]]))

        // 5. Undo restores previous sorted state and filter paths cleanly
        doc.undo()
        XCTAssertEqual((0..<4).map { doc.doc.root.grid![0, $0].note }, ["r3", "r1", "r2", "r0"])
        XCTAssertEqual(doc.filteredRaw, Set([[11, 0], [2]]))
        doc.undo()
        XCTAssertEqual((0..<4).map { doc.doc.root.grid![0, $0].note }, ["r0", "r1", "r2", "r3"])
        XCTAssertEqual(doc.filteredRaw, Set([[2, 0], [11]]))
        XCTAssertEqual(doc.filtered, preSortFiltered)
    }
}
