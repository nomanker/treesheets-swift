import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 21 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `PasteFill` multi-cell tiling, column-width widening, and single-line formula fill (`upstream/src/document.h:4189-4231, 3338-3381`)
/// 2. `ZoomOutIfNoGrid()` & zoomed-view / folded-cell / empty-cell zoom invariants (`upstream/src/document.h:4183-4185, 1226-1262, 3052-3128, 4033-4040`)
/// 3. Single-file `PasteOrDrop` (`"TSFF"` 4-byte magic 3-choice prompt + image/path fallback, `upstream/src/document.h:4241-4272, 3358-3360`)
/// 4. CLI `-p` portable mode & `-d` Lobster builtin documentation dump (`upstream/src/tsapp.h:44-63, 108-118`, `system.h:116-118`, `lobster_impl.cpp:872`)
/// 5. Localized `A_TUTORIALWEBPAGE` fallback chain & Help missing-file status messages (`upstream/src/document.h:2660-2690`)
final class Wave21UpstreamCppParityTests: XCTestCase {

    // MARK: - Synthetic Valid PNG Helper

    private static func makeDistinctPNG(r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        let rgba = try RGBAPixelBuffer(width: 2, height: 2, data: [
            r, g, b, 255, r, g, b, 255,
            r, g, b, 255, r, g, b, 255
        ])
        return try TreeSheetsImageResampler.encode(rgba, format: .png)
    }

    // MARK: - Child App Process & Agent Unix Socket Harness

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
        let fallbacks = [
            repoRoot.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(
        userDataDir: URL?,
        portable: Bool = false,
        extraArgs: [String] = [],
        endpointDir: URL? = nil
    ) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        let markerDir = endpointDir ?? userDataDir ?? FileManager.default.temporaryDirectory
        try FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        if let userDataDir {
            try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        }
        let endpointMarker = markerDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--headless",
            "--agent",
            "--agent-endpoint=\(endpointMarker.path)"
        ]
        if portable {
            args.insert("-p", at: 0)
        }
        if let userDataDir {
            args.append("--user-data-dir=\(userDataDir.path)")
        }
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
                throw NSError(domain: "Wave21Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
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
            usleep(25_000)
        }
        guard let finalSock = resolvedSockPath, let finalToken = resolvedToken else {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            throw NSError(domain: "Wave21Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket at \(expectedSockPath)"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: finalSock, tokenPath: finalSock + ".token", token: finalToken)
    }

    // MARK: - 1. PasteFill Multi-Cell Tiling, Column Width Widening & Single-Line Formula Fill

    func testPasteFillMultiCellTilingWidthsAndSingleLineFormulaRecalc() throws {
        // 1a. Structured cell/grid tiling (2x1 block -> 4x2 selection) + column width widening + single atomic undo
        var srcSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        srcSheet.root.grid!.widths = [115, 160]
        var cellK = Cell(text: "K")
        cellK.background = 0xffe0e0
        cellK.style = TextStyleFlags.bold.rawValue
        var cellV = Cell(text: "V")
        cellV.background = 0xe0ffe0
        cellV.style = TextStyleFlags.italic.rawValue
        srcSheet.root.grid!.cells[0] = cellK
        srcSheet.root.grid!.cells[1] = cellV
        let srcDoc = SheetDocument(doc: srcSheet)
        srcDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        let clip2x1 = try srcDoc.copySelection()

        var targetSheet = Sheet.makeEmpty(cols: 4, rows: 3)
        targetSheet.root.grid!.widths = [60, 200, 80, 90]
        for i in 0..<targetSheet.root.grid!.cells.count {
            targetSheet.root.grid!.cells[i].text = "orig-\(i)"
        }
        let doc = SheetDocument(doc: targetSheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 4, h: 2))
        try doc.pasteSheet(clip2x1.sheet)

        let g1 = try XCTUnwrap(doc.doc.root.grid)
        // Row 0 & Row 1 tiled with [K, V, K, V]; Row 2 untouched
        XCTAssertEqual(g1.cells[0..<4].map(\.text), ["K", "V", "K", "V"])
        XCTAssertEqual(g1.cells[4..<8].map(\.text), ["K", "V", "K", "V"])
        XCTAssertEqual(g1.cells[8..<12].map(\.text), ["orig-8", "orig-9", "orig-10", "orig-11"])
        XCTAssertEqual(g1.cells[0].background, 0xffe0e0)
        XCTAssertEqual(g1.cells[1].background, 0xe0ffe0)
        // Widths widened where smaller (`60->115`, `80->115`, `90->160`), preserved where wider (`200`)
        XCTAssertEqual(g1.widths, [115, 200, 115, 160])

        // Single atomic undo restores ALL 8 cells and original widths in ONE step!
        doc.undo()
        let gUndo = try XCTUnwrap(doc.doc.root.grid)
        XCTAssertEqual(gUndo.cells[0..<8].map(\.text), (0..<8).map { "orig-\($0)" })
        XCTAssertEqual(gUndo.widths, [60, 200, 80, 90])

        // Single redo re-tiles everything cleanly
        doc.redo()
        XCTAssertEqual(doc.doc.root.grid?.cells[0..<8].map(\.text), ["K", "V", "K", "V", "K", "V", "K", "V"])
        XCTAssertEqual(doc.doc.root.grid?.widths, [115, 200, 115, 160])

        // 1b. Non-divisible 3x1 block pasted onto 2x2 selection falls back to top-left 1x1 paste
        var src3Sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        src3Sheet.root.grid!.cells[0].text = "A"
        src3Sheet.root.grid!.cells[1].text = "B"
        src3Sheet.root.grid!.cells[2].text = "C"
        let src3Doc = SheetDocument(doc: src3Sheet)
        src3Doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 3, h: 1))
        let clip3x1 = try src3Doc.copySelection()

        let nonDivDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 4, rows: 2))
        nonDivDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
        try nonDivDoc.pasteSheet(clip3x1.sheet)
        XCTAssertEqual(nonDivDoc.doc.root.grid?[0, 0].text, "A")
        XCTAssertEqual(nonDivDoc.doc.root.grid?[1, 0].text, "B")
        XCTAssertEqual(nonDivDoc.doc.root.grid?[2, 0].text, "C")
        XCTAssertEqual(nonDivDoc.doc.root.grid?[0, 1].text, "", "Non-divisible paste must not tile second row")

        // 1c. Plain text single-line formula fill (`upstream/src/document.h:4218-4228`)
        var fSheet = Sheet.makeEmpty(cols: 3, rows: 2)
        // Row 0 col 0: named table "Prices" with subgrid [10, 20]
        var prices = Cell(text: "Prices")
        prices.grid = try Grid(cols: 2, rows: 1, cells: [Cell(text: "10"), Cell(text: "20")])
        fSheet.root.grid!.cells[0] = prices
        // Mark one target cell as CT_CODE (1) to verify EndFormulaEdit parity (`document.h:4170-4174`)
        fSheet.root.grid!.cells[1] = Cell(text: "+", type: 1)
        fSheet.root.grid!.cells[2] = Cell(text: "old2", type: 0)
        fSheet.root.grid!.cells[4] = Cell(text: "old4", type: 0)
        fSheet.root.grid!.cells[5] = Cell(text: "old5", type: 0)
        let fDoc = SheetDocument(doc: fSheet)

        // Select 2x2 region (cols 1..2, rows 0..1) and paste single-line formula "=SUM(Prices)"
        fDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 2, h: 2))
        try fDoc.paste(text: "=SUM(Prices)\n", forceTable: false)

        for path in [[1], [2], [4], [5]] {
            let c = try XCTUnwrap(fDoc.doc.cell(at: path))
            XCTAssertEqual(c.text, "=SUM(Prices)")
            XCTAssertEqual(c.type, 6, "Single-line PasteFill of '=...' must mark cell as CT_FORMULA (6)")
            XCTAssertEqual(fDoc.cellDisplayText(at: path), "30", "Formula must recalculate immediately after PasteFill")
        }
        XCTAssertNil(fDoc.editing, "Multi-cell PasteFill must not enter inline text edit mode")
        XCTAssertEqual(fDoc.doc.selection, GridSelection(grid: [], x: 1, y: 0, w: 2, h: 2))

        // Undo reverts all 4 formula cells atomically in 1 step
        fDoc.undo()
        XCTAssertEqual(fDoc.doc.cell(at: [1])?.text, "+")
        XCTAssertEqual(fDoc.doc.cell(at: [1])?.type, 1)
        XCTAssertEqual(fDoc.doc.cell(at: [5])?.text, "old5")

        // Paste non-formula single line onto mixed CT_FORMULA + CT_CODE selection:
        // CT_FORMULA reverts to CT_DATA (0), CT_CODE remains 1 (`document.h:4170-4174`)
        fDoc.doc.root.modifyCell(at: [2]) { $0.text = "=1+1"; $0.type = 6 }
        fDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 2, h: 1))
        try fDoc.paste(text: "Literal", forceTable: false)
        XCTAssertEqual(fDoc.doc.cell(at: [1])?.text, "Literal")
        XCTAssertEqual(fDoc.doc.cell(at: [1])?.type, 1, "Non-formula text preserves non-formula cell type")
        XCTAssertEqual(fDoc.doc.cell(at: [2])?.text, "Literal")
        XCTAssertEqual(fDoc.doc.cell(at: [2])?.type, 0, "Non-formula text reverts CT_FORMULA back to CT_DATA")

        // 1d. PASTETSV (`forceTable: true`) must NOT PasteFill across a multi-cell selection (`document.h:4219, 3347`)
        let tsvDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        tsvDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
        try tsvDoc.paste(text: "SingleVal", forceTable: true)
        XCTAssertEqual(tsvDoc.doc.root.grid?[0, 0].text, "SingleVal")
        XCTAssertEqual(tsvDoc.doc.root.grid?[1, 0].text, "", "PASTETSV must collapse to top-left instead of PasteFill")
        XCTAssertEqual(tsvDoc.doc.root.grid?[0, 1].text, "")
        XCTAssertEqual(tsvDoc.doc.root.grid?[1, 1].text, "")

        // 1e. Image paste on multi-cell selection collapses to top-left 1x1 (`document.h:3347`)
        let imgDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        imgDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
        let png = try Self.makeDistinctPNG(r: 20, g: 140, b: 220)
        imgDoc.putPicture(Picture(format: .png, scale: 1.0, bytes: png))
        XCTAssertEqual(imgDoc.doc.cell(at: [0])?.image, 0)
        XCTAssertEqual(imgDoc.doc.cell(at: [1])?.image, -1)
        XCTAssertEqual(imgDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
    }

    // MARK: - 2. ZoomOutIfNoGrid & Zoomed-View / Folded-Cell Invariants

    func testZoomOutIfNoGridAndZoomInOutFoldedAndEmptyInvariants() throws {
        // Build root(2x1) -> [0] "Branch" -> 1x1 subgrid -> [0, 0] "Leaf" -> 1x1 subgrid -> [0, 0, 0] "Deep"
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        var leaf = Cell(text: "Leaf")
        leaf.grid = try Grid(cols: 1, rows: 1, cells: [Cell(text: "Deep")])
        var branch = Cell(text: "Branch")
        branch.grid = try Grid(cols: 1, rows: 1, cells: [leaf])
        sheet.root.grid!.cells[0] = branch
        sheet.root.grid!.cells[1] = Cell(text: "EmptySibling")

        let d = SheetDocument(doc: sheet)

        // 2a. Zooming IN on an empty cell (no subgrid) is a no-op returning false
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertFalse(d.zoom(1), "Cannot zoom into a cell that has no subgrid")
        XCTAssertEqual(d.doc.view, [])

        // 2b. Zoom into [0] -> [0, 0] (depth 2) and delete sole child [0, 0, 0] via DELETE
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0])
        d.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0, 0])
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [0, 0], x: 0, y: 0, w: 1, h: 1))

        var opts = EditCommandOptions()
        try TreeSheetsEditCommands.execute("DELETE", on: d, options: &opts)
        XCTAssertNil(d.doc.cell(at: [0, 0])?.grid, "Deleting sole child detaches [0, 0]'s subgrid")
        XCTAssertEqual(d.doc.view, [0], "ZoomOutIfNoGrid must zoom out 1 level from [0, 0] to [0]")
        XCTAssertNotNil(d.doc.cell(at: d.doc.view)?.grid, "Zoomed view root must always own a valid grid")

        // Undo restores [0, 0]'s grid; zoom back to [0, 0] and CUT -> must also ZoomOutIfNoGrid!
        d.undo()
        XCTAssertNotNil(d.doc.cell(at: [0, 0])?.grid)
        d.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0, 0])
        _ = try d.cutSelection()
        XCTAssertNil(d.doc.cell(at: [0, 0])?.grid)
        XCTAssertEqual(d.doc.view, [0], "CUT detaching view root's grid must zoom out via ZoomOutIfNoGrid")

        // Now zoomed at [0]: delete [0, 0] via BACKSPACE -> detaches [0]'s grid -> must zoom out to root []!
        d.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("BACKSPACE", on: d, options: &opts)
        XCTAssertNil(d.doc.cell(at: [0])?.grid)
        XCTAssertEqual(d.doc.view, [], "BACKSPACE detaching [0]'s grid must zoom out to root []")
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Redo while zoomed in: undo twice to restore depth 2, zoom to [0, 0], delete ancestor [0]'s grid -> zooms out 2 levels to []!
        d.undo()
        d.undo()
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.zoom(1))
        d.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0, 0])

        d.change {
            d.doc.root.modifyCell(at: [0]) { $0.grid = nil }
            d.doc.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        }
        XCTAssertEqual(d.doc.view, [], "Removing ancestor grid while at depth 2 must zoom out to deepest valid ancestor []")

        // 2c. Zooming IN and OUT on a folded cell (`document.h:1235-1238, 1249-1252`)
        d.undo() // restores Branch -> Leaf -> Deep
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("FOLD", on: d, options: &opts)
        XCTAssertEqual(d.doc.cell(at: [0])?.grid?.folded, true)

        // Zoom IN into folded cell [0]: enters [0] and selects its children
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0])
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))

        // Zoom OUT from folded [0]: moves selection back out onto [0] itself so selection is not hidden!
        XCTAssertTrue(d.zoom(-1))
        XCTAssertEqual(d.doc.view, [])
        XCTAssertEqual(d.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
    }

    // MARK: - 3. E2E PasteFill + Single-File "TSFF" PasteOrDrop (3-Choice Prompt, Image & Path Fallback)

    func testE2EPasteFillSingleFileTSFFDropAndPasteboardFileURLs() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave21DropPasteFill-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let userDataDir = tmpDir.appendingPathComponent("profile", isDirectory: true)
        let session = try launchSession(userDataDir: userDataDir)
        defer { session.terminateAndWait() }

        // Set explicit English first so status assertions are deterministic regardless of host macOS locale
        _ = try session.command("setLanguage", args: ["lang": "en"])
        // Enable isolated simulated pasteboard
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal"])
        _ = try session.command("newDocument", args: ["cols": 4, "rows": 3])

        // 3a. E2E PasteFill tiling (2x1 -> 4x2) + PASTETEXT single-line formula fill
        _ = try session.command("setCellText", args: ["path": [0], "text": "Prices"])
        _ = try session.command("select", args: ["path": [0]])
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "42"])

        _ = try session.command("setCellText", args: ["path": [1], "text": "Left"])
        _ = try session.command("setCellText", args: ["path": [2], "text": "Right"])
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 2, "h": 1])
        _ = try session.command("COPY")

        // Paste onto 4x1 row 1 -> evenly divisible (4 % 2 == 0, 1 % 1 == 0) -> tiles [Left, Right, Left, Right]
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 4, "h": 1])
        _ = try session.command("PASTE")
        XCTAssertEqual(try session.command("inspect", args: ["path": [4]])["cellText"] as? String, "Left")
        XCTAssertEqual(try session.command("inspect", args: ["path": [5]])["cellText"] as? String, "Right")
        XCTAssertEqual(try session.command("inspect", args: ["path": [6]])["cellText"] as? String, "Left")
        XCTAssertEqual(try session.command("inspect", args: ["path": [7]])["cellText"] as? String, "Right")

        // Single-line formula PasteFill via external plain text clipboard onto 2x1 row 2
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "=SUM(Prices)"
        ])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 2, "w": 2, "h": 1])
        _ = try session.command("PASTE")
        let f8 = try session.command("inspect", args: ["path": [8]])
        let f9 = try session.command("inspect", args: ["path": [9]])
        XCTAssertEqual(f8["cellType"] as? Int, 6)
        XCTAssertEqual(f8["displayText"] as? String, "42")
        XCTAssertEqual(f9["cellType"] as? Int, 6)
        XCTAssertEqual(f9["displayText"] as? String, "42")

        // 3b. Prepare a valid CTS file with a NON-.cts extension ("TSFF" magic detection!)
        var payloadSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        payloadSheet.root.grid!.cells[0].text = "OpenedViaTSFFMagic"
        let ctsBytes = try TreeSheetsCTS.writeCTS(payloadSheet)
        XCTAssertTrue(ctsBytes.prefix(4).elementsEqual([0x54, 0x53, 0x46, 0x46]))
        let tsffNonCTSURL = tmpDir.appendingPathComponent("renamed_sheet.dat")
        try ctsBytes.write(to: tsffNonCTSURL)

        let pngURL = tmpDir.appendingPathComponent("swatch.png")
        try Self.makeDistinctPNG(r: 255, g: 120, b: 0).write(to: pngURL)

        let plainFileURL = tmpDir.appendingPathComponent("notes.log")
        try Data("hello log file".utf8).write(to: plainFileURL)

        // Multi-file drop -> status message `"Can paste or drop only exactly one file."` and no mutation
        _ = try session.command("select", args: ["path": [3]])
        _ = try session.command("setCellText", args: ["path": [3], "text": "KeepMe"])
        let multiDropState = try session.command("dropFiles", args: ["paths": [pngURL.path, plainFileURL.path]])
        XCTAssertEqual(multiDropState["statusMessage"] as? String, "Can paste or drop only exactly one file.")
        XCTAssertEqual(try session.command("inspect", args: ["path": [3]])["cellText"] as? String, "KeepMe")

        let initialOpenCount = (try session.command("inspect")["openCount"] as? Int) ?? 0

        // Single TSFF file (non-.cts extension!) -> Choice 1: CANCEL
        _ = try session.command("queueFileDropCTSChoice", args: ["choice": "cancel"])
        _ = try session.command("select", args: ["path": [3]])
        let afterCancel = try session.command("dropFiles", args: ["paths": [tsffNonCTSURL.path]])
        XCTAssertEqual(afterCancel["openCount"] as? Int, initialOpenCount)
        XCTAssertEqual(try session.command("inspect", args: ["path": [3]])["cellText"] as? String, "KeepMe")

        // Single TSFF file -> Choice 2: PASTE FILE PATH (atomic undoable!)
        _ = try session.command("queueFileDropCTSChoice", args: ["choice": "pastePath"])
        _ = try session.command("select", args: ["path": [3]])
        let afterPastePath = try session.command("dropFiles", args: ["paths": [tsffNonCTSURL.path]])
        XCTAssertEqual(afterPastePath["openCount"] as? Int, initialOpenCount)
        XCTAssertEqual(try session.command("inspect", args: ["path": [3]])["cellText"] as? String, tsffNonCTSURL.path)
        _ = try session.command("UNDO")
        XCTAssertEqual(try session.command("inspect", args: ["path": [3]])["cellText"] as? String, "KeepMe", "Undo must restore prior cell text in one step")

        // Single TSFF file -> Choice 3: OPEN TREESHEETS FILE (works even with .dat extension!)
        _ = try session.command("queueFileDropCTSChoice", args: ["choice": "openFile"])
        let afterOpenTSFF = try session.command("dropFiles", args: ["paths": [tsffNonCTSURL.path]])
        XCTAssertEqual(afterOpenTSFF["openCount"] as? Int, initialOpenCount + 1)
        XCTAssertEqual(try session.command("inspect", args: ["path": [0]])["cellText"] as? String, "OpenedViaTSFFMagic")

        // Switch back to a fresh doc to test non-TSFF single file image load, non-image path fallback, & clipboard file URL paste
        _ = try session.command("newDocument", args: ["cols": 3, "rows": 1])

        // Non-TSFF image file drop -> loads image into cell [0], undoable in 1 step
        _ = try session.command("select", args: ["path": [0]])
        _ = try session.command("dropFiles", args: ["paths": [pngURL.path]])
        let afterImgDrop = try session.command("inspect", args: ["path": [0]])
        XCTAssertGreaterThanOrEqual((afterImgDrop["cellImage"] as? Int) ?? -1, 0)
        XCTAssertEqual(afterImgDrop["cellText"] as? String, "")
        _ = try session.command("UNDO")
        XCTAssertEqual(try session.command("inspect", args: ["path": [0]])["cellImage"] as? Int, -1)

        // Non-TSFF non-image file drop -> pastes file path into cell [1]
        _ = try session.command("select", args: ["path": [1]])
        _ = try session.command("dropFiles", args: ["paths": [plainFileURL.path]])
        XCTAssertEqual(try session.command("inspect", args: ["path": [1]])["cellText"] as? String, plainFileURL.path)

        // Pasting a file URL from clipboard (`document.h:3358-3360`) on a thin selection -> ThinExpand + path paste in 1 undo step!
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalFilePaths": [plainFileURL.path],
            "externalText": plainFileURL.lastPathComponent
        ])
        _ = try session.command("select", args: ["grid": [], "x": 3, "y": 0, "w": 0, "h": 1])
        _ = try session.command("PASTE")
        let afterThinFilePaste = try session.command("inspect", args: ["path": [3]])
        XCTAssertEqual(afterThinFilePaste["rootCols"] as? Int, 4)
        XCTAssertEqual(afterThinFilePaste["cellText"] as? String, plainFileURL.path)
        _ = try session.command("UNDO")
        XCTAssertEqual(try session.command("inspect")["rootCols"] as? Int, 3, "ThinExpand + file path paste must be a single atomic undo step")
    }

    // MARK: - 4. CLI `-p` Portable Mode & `-d` Builtin Documentation Dump

    func testE2ECLIPortableModeAndDumpBuiltinsFlag() throws {
        let execURL = try locateTreeSheetsAppExecutable()
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave21CLI-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 4a. `-d` / `--dump-builtins=<path>` dumps all 101 `ts.*` builtins and exits 0 cleanly without GUI
        let dumpOutURL = tmpDir.appendingPathComponent("dumped_builtins.html")
        let dumpProc = Process()
        dumpProc.executableURL = execURL
        dumpProc.arguments = ["-d", "--dump-builtins=\(dumpOutURL.path)"]
        let stdoutPipe = Pipe()
        dumpProc.standardOutput = stdoutPipe
        dumpProc.standardError = FileHandle.nullDevice
        try dumpProc.run()
        dumpProc.waitUntilExit()

        XCTAssertEqual(dumpProc.terminationStatus, 0, "-d / --dump-builtins must exit 0 cleanly")
        let dumpedHTML = try String(contentsOf: dumpOutURL, encoding: .utf8)
        XCTAssertTrue(dumpedHTML.contains("<h3>treesheets</h3>"))
        for expectedBuiltin in [
            "ts.goto_root",
            "ts.goto_view",
            "ts.zoom",
            "ts.set_formula",
            "ts.get_path",
            "ts.goto_path",
            "ts.find_text",
            "ts.export_image",
            "ts.get_screen_rect",
            "ts.is_modified"
        ] {
            XCTAssertTrue(
                dumpedHTML.contains("<b>\(expectedBuiltin)</b>"),
                "Dumped builtin reference must contain signature for \(expectedBuiltin)"
            )
        }

        // 4b. `-p` Portable Mode without `--user-data-dir` stores data relative to executable dir, NOT ~/Library/Application Support
        let expectedPortableDir = execURL.deletingLastPathComponent()
            .appendingPathComponent("TreeSheetsPortable", isDirectory: true)
            .standardizedFileURL
        let portableExistedBefore = FileManager.default.fileExists(atPath: expectedPortableDir.path)
        defer {
            if !portableExistedBefore {
                try? FileManager.default.removeItem(at: expectedPortableDir)
            }
        }

        let portableSession = try launchSession(
            userDataDir: nil,
            portable: true,
            endpointDir: tmpDir
        )
        defer { portableSession.terminateAndWait() }

        let portableState = try portableSession.command("inspect")
        XCTAssertEqual(portableState["portable"] as? Bool, true)
        let actualDataDir = (portableState["userDataDirectory"] as? String) ?? ""
        XCTAssertEqual(
            URL(fileURLWithPath: actualDataDir).standardizedFileURL.path,
            expectedPortableDir.path,
            "Portable mode (-p) must store data relative to executable/bundle directory"
        )
        XCTAssertFalse(
            actualDataDir.contains("Application Support/TreeSheets Swift"),
            "Portable mode must not pollute host ~/Library/Application Support/TreeSheets Swift"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedPortableDir.path))

        // 4c. `-p` combined with explicit `--user-data-dir` respects the explicit directory while keeping `portable == true`
        let explicitPortableDir = tmpDir.appendingPathComponent("explicit-portable", isDirectory: true)
        let explicitSession = try launchSession(
            userDataDir: explicitPortableDir,
            portable: true,
            endpointDir: tmpDir
        )
        defer { explicitSession.terminateAndWait() }
        let explicitState = try explicitSession.command("inspect")
        XCTAssertEqual(explicitState["portable"] as? Bool, true)
        XCTAssertEqual(
            URL(fileURLWithPath: (explicitState["userDataDirectory"] as? String) ?? "").standardizedFileURL.path,
            explicitPortableDir.standardizedFileURL.path
        )
    }

    // MARK: - 5. Localized A_TUTORIALWEBPAGE Fallback Chain & Help Status Messages

    func testE2ELocalizedTutorialWebpageFallbackAndHelpStatusMessages() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave21Help-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let userDataDir = tmpDir.appendingPathComponent("profile", isDirectory: true)
        let session = try launchSession(userDataDir: userDataDir)
        defer { session.terminateAndWait() }

        // 5a. Bundled docs: ja_JP -> tutorial-ja_JP.html, pt_BR -> tutorial-pt_BR.html, en -> tutorial.html
        _ = try session.command("setLanguage", args: ["lang": "ja_JP"])
        let jaState = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((jaState["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial-ja_JP.html"),
            "ja_JP must resolve docs/tutorial-ja_JP.html"
        )

        _ = try session.command("setLanguage", args: ["lang": "pt_BR"])
        let ptState = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((ptState["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial-pt_BR.html"),
            "pt_BR must resolve docs/tutorial-pt_BR.html"
        )

        _ = try session.command("setLanguage", args: ["lang": "en"])
        let enState = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((enState["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial.html"),
            "Explicit 'en' preference must resolve docs/tutorial.html"
        )

        // 5b. Custom docs dir verifying `<lang>` -> `<lang2>` -> `tutorial.html` fallback chain
        let customDocs = tmpDir.appendingPathComponent("custom-docs", isDirectory: true)
        try FileManager.default.createDirectory(at: customDocs, withIntermediateDirectories: true)
        try Data("<html>base</html>".utf8).write(to: customDocs.appendingPathComponent("tutorial.html"))
        try Data("<html>ja2</html>".utf8).write(to: customDocs.appendingPathComponent("tutorial-ja.html"))
        try Data("<html>zh2</html>".utf8).write(to: customDocs.appendingPathComponent("tutorial-zh.html"))

        _ = try session.command("setDocsDirectoryOverride", args: ["path": customDocs.path])

        // `ja_JP` has no `tutorial-ja_JP.html` in customDocs -> must fall back to 2-letter `tutorial-ja.html`!
        _ = try session.command("setLanguage", args: ["lang": "ja_JP"])
        let ja2State = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((ja2State["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial-ja.html"),
            "When tutorial-<lang>.html is absent, must fall back to tutorial-<lang2>.html"
        )

        // `zh_CN` -> falls back to `tutorial-zh.html`
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let zh2State = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((zh2State["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial-zh.html"),
            "zh_CN must fall back to tutorial-zh.html when tutorial-zh_CN.html is absent"
        )

        // `pt_BR` has neither `tutorial-pt_BR.html` nor `tutorial-pt.html` -> falls back to `tutorial.html`
        _ = try session.command("setLanguage", args: ["lang": "pt_BR"])
        let ptFallbackState = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(
            ((ptFallbackState["lastOpenedHelpURL"] as? String) ?? "").hasSuffix("/tutorial.html"),
            "Must fall back to tutorial.html when neither full nor 2-letter localized tutorial exists"
        )

        // 5c. Missing tutorial & missing script reference emit localized status messages (`document.h:2682`)
        let emptyDocs = tmpDir.appendingPathComponent("empty-docs", isDirectory: true)
        try FileManager.default.createDirectory(at: emptyDocs, withIntermediateDirectories: true)
        _ = try session.command("setDocsDirectoryOverride", args: ["path": emptyDocs.path])

        _ = try session.command("setLanguage", args: ["lang": "en"])
        let missingEnTut = try session.command("TUTORIALWEBPAGE")
        XCTAssertTrue(missingEnTut["lastOpenedHelpURL"] is NSNull)
        XCTAssertEqual(missingEnTut["statusMessage"] as? String, "Tutorial web page could not be found.")

        let missingEnScript = try session.command("SCRIPTREFERENCE")
        XCTAssertTrue(missingEnScript["lastOpenedHelpURL"] is NSNull)
        XCTAssertEqual(missingEnScript["statusMessage"] as? String, "Script reference could not be found.")

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let missingZhTut = try session.command("TUTORIALWEBPAGE")
        XCTAssertEqual(missingZhTut["statusMessage"] as? String, "找不到教程网页。")
    }
}
