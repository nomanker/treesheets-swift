import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 25 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_CANCELEDIT` (`Escape`) fullscreen exit on root select-all & parent selection zoom-out (`upstream/src/document.h:3297-3310`).
/// 2. `A_MINISIZE` `shrinktext` depth formula + `baseSize`/`minTextSize` parity (`upstream/src/document.h:3576-3594`).
/// 3. `A_ENTERGRID` / `A_ENTERGRIDN` thin-selection expansion, single atomic undo, `"No subgrid created."` cancel status,
///    `OneCell()` multi-cell rejection, and direct entry into existing subgrids (`upstream/src/document.h:3311-3336`).
/// 4. `A_MARKCODE` `InferCellType` + `SyncFormula` & `SAVE_AS_JPEG`/`SAVE_AS_PNG`/`IMAGESVA`/`IMAGECOPY` exact C++ status strings,
///    zero-undo no-op hygiene, and Simplified/Traditional Chinese localization (`upstream/src/document.h:3278-3295, 3674-3729`).
/// 5. macOS `MacOpenFiles` (`application(_:open:)`) pre-launch buffering, post-launch `.cts`/`.csv`/`.xml` open & duplicate-tab
///    focusing, and Dock reopen (`applicationShouldHandleReopen`) restoration from minimized/tray (`upstream/src/tsapp.h:142-153`).
final class Wave25UpstreamCppParityTests: XCTestCase {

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
                throw NSError(domain: "Wave25Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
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
            throw NSError(domain: "Wave25Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
    }

    private func makeTinyPNG(width: Int = 4, height: Int = 4) throws -> Data {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4 + 0] = 0x22
            rgba[i * 4 + 1] = 0x88
            rgba[i * 4 + 2] = 0xcc
            rgba[i * 4 + 3] = 0xff
        }
        return try TreeSheetsImageResampler.encode(RGBAPixelBuffer(width: width, height: height, data: rgba), format: .png)
    }

    // MARK: - 1. A_CANCELEDIT Fullscreen Exit & Parent Zoom-Out (`document.h:3297-3310`)

    func testCancelEditFullscreenExitAndParentZoomOutCore() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try doc.enterGrid(cols: 1, rows: 1)
        doc.doc.root.modifyCell(at: [0, 0]) { $0.text = "Leaf" }
        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        _ = doc.zoom(1) // doc.view == [0]
        XCTAssertEqual(doc.doc.view, [0])

        var isFullScreen = true
        var exitCalls = 0
        var opts = EditCommandOptions(
            isFullScreen: { isFullScreen },
            exitFullScreen: {
                exitCalls += 1
                isFullScreen = false
            }
        )

        // 1a. Inline editing: CANCELEDIT cancels edit without leaving child or exiting fullscreen
        doc.begin(.end)
        doc.typeText(" edited")
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc, options: &opts)
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.text, "Leaf")
        XCTAssertEqual(doc.doc.selection?.grid, [0])
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertTrue(isFullScreen)
        XCTAssertEqual(exitCalls, 0)

        // 1b. Child grid while zoomed into parent: CANCELEDIT selects parent AND zooms view out (`ScrollOrZoom`)
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(doc.doc.view, [], "Escaping to parent outside zoomed view must zoom doc.view out")
        XCTAssertTrue(isFullScreen)
        XCTAssertEqual(exitCalls, 0)

        // 1c. Root grid partial selection -> CANCELEDIT selects all first, staying fullscreen
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
        XCTAssertTrue(isFullScreen)
        XCTAssertEqual(exitCalls, 0)

        // 1d. Root grid IsAll() + fullscreen -> CANCELEDIT exits fullscreen cleanly without dirtying
        doc.markWritten(doc.saveVersion)
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc, options: &opts)
        XCTAssertFalse(isFullScreen, "CANCELEDIT on root IsAll() in fullscreen must exit fullscreen (`document.h:3301-3304`)")
        XCTAssertEqual(exitCalls, 1)
        XCTAssertFalse(doc.dirty)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))

        // 1e. Subsequent CANCELEDIT when NOT fullscreen does not re-trigger exitFullScreen
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc, options: &opts)
        XCTAssertEqual(exitCalls, 1)
    }

    // MARK: - 2. A_MINISIZE shrinktext & baseSize/minTextSize Depth Formula (`document.h:3576-3594`)

    func testMinisizeShrinktextAndBaseSizeDepthFormulaCore() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.doc.root.modifyCell(at: [0]) { $0.text = "Outer"; $0.size = -3 }
        try doc.enterGrid(cols: 1, rows: 1) // [0, 0] depth 2
        doc.doc.root.modifyCell(at: [0, 0]) { $0.text = "Child" }
        try doc.enterGrid(cols: 1, rows: 1) // [0, 0, 0] depth 3
        doc.doc.root.modifyCell(at: [0, 0, 0]) { $0.text = "Grandchild" }
        try doc.enterGrid(cols: 1, rows: 1) // [0, 0, 0, 0] depth 4
        doc.doc.root.modifyCell(at: [0, 0, 0, 0]) { $0.text = "GreatGrandchild" }

        // Select outer [0] (depth 1)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // 2a. shrink == true, default baseSize = 12 (minTextSize = 4, delta = 8)
        var optsShrinkOn = EditCommandOptions(shrink: true, baseSize: 12)
        try TreeSheetsEditCommands.execute("MINISIZE", on: doc, options: &optsShrinkOn)
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, -3, "Outer selected cell size must remain untouched")
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, 6, "depth 2 -> 8 - 2 = 6")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0])?.size, 5, "depth 3 -> 8 - 3 = 5")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0, 0])?.size, 4, "depth 4 -> 8 - 4 = 4")

        // Verify LayoutEngine renders every descendant at tiny (`pt == baseSize - 8`) with shrink == true
        let layoutShrinkOn = TreeSheetsLayout.layout(sheet: doc.doc, options: ViewOptions(baseSize: 12, shrink: true))
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0], in: layoutShrinkOn)?.tiny, true)
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0, 0], in: layoutShrinkOn)?.tiny, true)
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0, 0, 0], in: layoutShrinkOn)?.tiny, true)

        // 2b. shrink == false, default baseSize = 12 -> depth must NOT be subtracted!
        var optsShrinkOff = EditCommandOptions(shrink: false, baseSize: 12)
        try TreeSheetsEditCommands.execute("MINISIZE", on: doc, options: &optsShrinkOff)
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, -3)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, 8, "shrink=false -> relsize must equal delta (8)")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0])?.size, 8)
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0, 0])?.size, 8)

        let layoutShrinkOff = TreeSheetsLayout.layout(sheet: doc.doc, options: ViewOptions(baseSize: 12, shrink: false))
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0], in: layoutShrinkOff)?.tiny, true)
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0, 0], in: layoutShrinkOff)?.tiny, true)
        XCTAssertEqual(TreeSheetsLayout.box(for: [0, 0, 0, 0], in: layoutShrinkOff)?.tiny, true)

        // 2c. Explicit baseSize + minTextSize override (`g_deftextsize - g_mintextsize()`)
        var optsCustom = EditCommandOptions(shrink: true, baseSize: 18, minTextSize: 8)
        try TreeSheetsEditCommands.execute("MINISIZE", on: doc, options: &optsCustom)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, 8, "18 - 8 - 2 = 8")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0])?.size, 7, "18 - 8 - 3 = 7")

        var optsCustomNoShrink = EditCommandOptions(shrink: false, baseSize: 18, minTextSize: 8)
        try TreeSheetsEditCommands.execute("MINISIZE", on: doc, options: &optsCustomNoShrink)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, 10, "18 - 8 - 0 = 10")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0])?.size, 10)

        // 2d. Selecting a nested cell `[0, 0]` (depth 2) computes true absolute `c->Depth()` for its descendants (3, 4)
        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        var optsNested = EditCommandOptions(shrink: true, baseSize: 16)
        try TreeSheetsEditCommands.execute("MINISIZE", on: doc, options: &optsNested)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, 10, "Nested outer cell must stay untouched")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0])?.size, 5, "depth 3 -> 8 - 3 = 5")
        XCTAssertEqual(doc.doc.cell(at: [0, 0, 0, 0])?.size, 4, "depth 4 -> 8 - 4 = 4")
    }

    // MARK: - 3. A_ENTERGRID Thin-Selection Expansion & OneCell Guards (`document.h:3311-3336`)

    func testEnterGridThinSelectionAndOneCellGuardsCore() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        doc.markWritten(doc.saveVersion)

        // 3a. Multi-cell non-thin selection rejected with exact C++ OneCell() message, zero undo/dirty
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try doc.enterGrid()) { error in
            XCTAssertEqual(error.localizedDescription, "This operation works on a single selected cell only.")
        }
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)

        // 3b. Multi-span thin selection (w == 2, h == 0) rejected cleanly before mutating
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 2, h: 0))
        XCTAssertThrowsError(try doc.enterGrid()) { error in
            XCTAssertEqual(error.localizedDescription, "This operation works on a single selected cell only.")
        }
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)

        // 3c. Single-cell horizontal thin line (w == 1, h == 0): expands row AND creates subgrid in ONE atomic undo step
        doc.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 0))
        var opts = EditCommandOptions(width: 64)
        try TreeSheetsEditCommands.execute("ENTERGRID", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.root.grid?.rows, 3)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [3], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(doc.doc.cell(at: [3])?.grid?.cols, 1)
        XCTAssertEqual(doc.doc.cell(at: [3])?.grid?.rows, 1)
        XCTAssertTrue(doc.canUndo)

        // Single undo reverts BOTH the subgrid and the inserted row atomically!
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)
        XCTAssertFalse(doc.canUndo)

        // 3d. Single-cell vertical thin line (w == 0, h == 1): expands column AND creates custom 3x2 subgrid atomically
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        try doc.enterGrid(cols: 3, rows: 2, width: 72)
        XCTAssertEqual(doc.doc.root.grid?.cols, 3)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.cols, 3)
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.rows, 2)
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.cols, 2)
    }

    // MARK: - 4. A_MARKCODE InferCellType & SyncFormula (`document.h:3278-3295`, `evaluator.h:82`)

    func testMarkCodeInferCellTypeAndSyncFormulaCore() throws {
        // 4a. Verify every C++ Evaluator operation (`evaluator.h:53-82`)
        let allKnownOps = [
            "+", "-", "*", "/", "<", ">", "<=", ">=", "=", "==", "!=", "<>",
            "inc", "dec", "neg", "graph", "sum", "min", "max", "avg", "median", "transpose", "if"
        ]
        for op in allKnownOps {
            XCTAssertEqual(TreeSheetsProgram.inferCellType(op), 1, "Expected CT_CODE (1) for op '\(op)'")
        }
        for nonOp in ["", "hello", "42", "=1+2", "SUM", "unknownOp"] {
            XCTAssertEqual(TreeSheetsProgram.inferCellType(nonOp), 0, "Expected CT_DATA (0) for non-op '\(nonOp)'")
        }

        // 4b. MARKCODE over a multi-cell selection infers per cell
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 4, rows: 1))
        doc.doc.root.modifyCell(at: [0]) { $0.text = "+" }
        doc.doc.root.modifyCell(at: [1]) { $0.text = "sum" }
        doc.doc.root.modifyCell(at: [2]) { $0.text = "hello" }
        doc.doc.root.modifyCell(at: [3]) { $0.text = "=" }
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 4, h: 1))

        var opts = EditCommandOptions()
        try TreeSheetsEditCommands.execute("MARKCODE", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.cell(at: [0])?.type, 1)
        XCTAssertEqual(doc.doc.cell(at: [1])?.type, 1)
        XCTAssertEqual(doc.doc.cell(at: [2])?.type, 0)
        XCTAssertEqual(doc.doc.cell(at: [3])?.type, 1, "Standalone '=' is equality op in Evaluator::Init")

        // 4c. MARKFORMULA syncs '=' prefix without duplicating, evaluates, and MARKDATA/MARKVARD freeze result
        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        doc.doc.root.modifyCell(at: [2]) { $0.text = "10 + 5" }
        try TreeSheetsEditCommands.execute("MARKFORMULA", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.cell(at: [2])?.type, 6)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "=10 + 5")
        XCTAssertEqual(doc.evaluatedFormulas()[[2]], "15")

        // Repeat MARKFORMULA must not produce "==10 + 5"
        try TreeSheetsEditCommands.execute("MARKFORMULA", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "=10 + 5")

        // MARKVARD freezes evaluated result "15" and sets CT_VARD (2)
        try TreeSheetsEditCommands.execute("MARKVARD", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.cell(at: [2])?.type, 2)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "15")

        // 4d. Active inline edit on a CT_DATA cell typing "=6 * 7" followed directly by MARKDATA commits & freezes "42"
        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("MARKDATA", on: doc, options: &opts)
        XCTAssertEqual(doc.doc.cell(at: [2])?.type, 0)
        doc.begin(.all)
        doc.typeText("=6 * 7")
        XCTAssertNotNil(doc.editing)
        try TreeSheetsEditCommands.execute("MARKDATA", on: doc, options: &opts)
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: [2])?.type, 0)
        XCTAssertEqual(doc.doc.cell(at: [2])?.text, "42")
    }

    // MARK: - 5. Headless E2E: CANCELEDIT Fullscreen, MINISIZE Shrink, ENTERGRIDN Cancel/Thin, Image Hygiene & Localization

    func testHeadlessE2EWave25CancelEditEnterGridNImageHygieneAndLocalization() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave25-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: tempDir.appendingPathComponent("profile", isDirectory: true))
        defer { session.terminateAndWait() }

        _ = try session.command("NEW")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 5a. CANCELEDIT fullscreen exit & child zoom-out (both via command and MetalCanvasView Escape key)
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["text": "Nested"])
        _ = try session.command("ZOOMIN")
        let fsOn = try session.command("setFullScreen", args: ["enabled": true])
        XCTAssertEqual(fsOn["isFullScreen"] as? Bool, true)
        XCTAssertEqual(fsOn["view"] as? [Int], [0])

        // Escape while editing cancels edit without leaving fullscreen
        _ = try session.command("beginEdit", args: ["mode": "end"])
        let afterEditEsc = try session.command("sendCanvasKeyDown", args: ["characters": "\u{1b}", "keyCode": 53])
        XCTAssertEqual(afterEditEsc["isEditing"] as? Bool, false)
        XCTAssertEqual(afterEditEsc["isFullScreen"] as? Bool, true)
        XCTAssertEqual(afterEditEsc["view"] as? [Int], [0])

        // Escape on child grid selects parent AND zooms view out to [], staying fullscreen
        let afterChildEsc = try session.command("sendCanvasKeyDown", args: ["characters": "\u{1b}", "keyCode": 53])
        XCTAssertEqual(afterChildEsc["selectedPath"] as? [Int], [0])
        XCTAssertEqual(afterChildEsc["view"] as? [Int], [])
        XCTAssertEqual(afterChildEsc["isFullScreen"] as? Bool, true)

        // Escape on single root cell selects all, staying fullscreen
        let afterRootEsc1 = try session.command("sendCanvasKeyDown", args: ["characters": "\u{1b}", "keyCode": 53])
        let selAll = try XCTUnwrap(afterRootEsc1["selection"] as? [String: Any])
        XCTAssertEqual(selAll["w"] as? Int, afterRootEsc1["rootCols"] as? Int)
        XCTAssertEqual(selAll["h"] as? Int, afterRootEsc1["rootRows"] as? Int)
        XCTAssertEqual(afterRootEsc1["isFullScreen"] as? Bool, true)

        // Escape on root IsAll() exits fullscreen!
        let afterRootEsc2 = try session.command("sendCanvasKeyDown", args: ["characters": "\u{1b}", "keyCode": 53])
        XCTAssertEqual(afterRootEsc2["isFullScreen"] as? Bool, false, "Escape on root IsAll() must exit fullscreen")

        // 5b. MINISIZE honors SHRINKTEXT setting end-to-end
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("MINISIZE")
        let miniShrinkOn = try session.command("inspect", args: ["path": [0, 0]])
        XCTAssertEqual(miniShrinkOn["cellSize"] as? Int, 6, "MINISIZE with shrinktext=true -> 8 - 2 = 6")

        _ = try session.command("SHRINKTEXT") // toggle off
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("MINISIZE")
        let miniShrinkOff = try session.command("inspect", args: ["path": [0, 0]])
        XCTAssertEqual(miniShrinkOff["cellSize"] as? Int, 8, "MINISIZE with shrinktext=false -> 8")
        _ = try session.command("SHRINKTEXT") // restore default

        // 5c. ENTERGRIDN: multi-cell OneCell() rejection, thin-line cancel hygiene, thin-line OK atomic undo, existing subgrid entry
        _ = try session.command("NEW")
        let cleanSheetURL = tempDir.appendingPathComponent("entergridn.cts")
        _ = try session.command("saveFile", args: ["path": cleanSheetURL.path])

        // Multi-cell -> OneCell() message, no dialog
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let multiAttempt = try session.command("ENTERGRIDN")
        XCTAssertTrue(multiAttempt["activeDialog"] is NSNull)
        XCTAssertEqual(multiAttempt["statusMessage"] as? String, "This operation works on a single selected cell only.")

        // Single-cell thin line -> opens dialog WITHOUT expanding row yet
        let rowsBefore = (multiAttempt["rootRows"] as? Int) ?? 0
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 0])
        let thinOpen = try session.command("ENTERGRIDN")
        let thinDlg = try XCTUnwrap(thinOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(thinDlg["kind"] as? String, "newSubgrid")
        XCTAssertEqual(thinOpen["rootRows"] as? Int, rowsBefore, "Opening ENTERGRIDN dialog must not expand thin line yet")
        XCTAssertEqual(thinOpen["dirty"] as? Bool, false)

        // Cancel ENTERGRIDN dialog -> "No subgrid created.", thin line NOT expanded, dirty stays false!
        let afterCancel = try session.command("cancelGridSizeDialog")
        XCTAssertTrue(afterCancel["activeDialog"] is NSNull)
        XCTAssertEqual(afterCancel["statusMessage"] as? String, "No subgrid created.")
        XCTAssertEqual(afterCancel["rootRows"] as? Int, rowsBefore)
        XCTAssertEqual(afterCancel["dirty"] as? Bool, false)

        // Re-open ENTERGRIDN on thin line and submit 2x3 -> expands row + creates subgrid in ONE atomic undo step!
        _ = try session.command("ENTERGRIDN")
        _ = try session.command("editGridSizeDialog", args: ["rows": "2", "columns": "3"])
        let afterSubmit = try session.command("submitGridSizeDialog")
        XCTAssertEqual(afterSubmit["rootRows"] as? Int, rowsBefore + 1)
        XCTAssertEqual(afterSubmit["selectedPath"] as? [Int], [10, 0])
        let afterUndo = try session.command("UNDO")
        XCTAssertEqual(afterUndo["rootRows"] as? Int, rowsBefore, "Single undo must revert both subgrid and thin-line row expansion")

        // Existing subgrid -> ENTERGRIDN enters (0, 0) directly without opening dialog!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ENTERGRID")
        _ = try session.command("CANCELEDIT")
        let enterExisting = try session.command("ENTERGRIDN")
        XCTAssertTrue(enterExisting["activeDialog"] is NSNull, "ENTERGRIDN on cell with existing subgrid must NOT open dialog")
        XCTAssertEqual(enterExisting["selectedPath"] as? [Int], [0, 0])

        // 5d. Image commands exact C++ hygiene & zero-undo no-op
        _ = try session.command("NEW")
        let imgSheetURL = tempDir.appendingPathComponent("images.cts")
        _ = try session.command("saveFile", args: ["path": imgSheetURL.path])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])

        // No image in selection
        let noImgCopy = try session.command("IMAGECOPY")
        XCTAssertEqual(noImgCopy["statusMessage"] as? String, "There are no images in the selection.")
        let noImgSave = try session.command("IMAGESVA")
        XCTAssertEqual(noImgSave["statusMessage"] as? String, "There are no images in the selection.")
        let noImgConvert = try session.command("SAVE_AS_JPEG")
        XCTAssertEqual(noImgConvert["statusMessage"] as? String, "No image found to convert")
        XCTAssertEqual(noImgConvert["dirty"] as? Bool, false)
        XCTAssertEqual(noImgConvert["canUndo"] as? Bool, false)

        // Insert a PNG image and save clean baseline
        let samplePNGURL = tempDir.appendingPathComponent("sample.png")
        try makeTinyPNG().write(to: samplePNGURL)
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal", "externalPNGPath": samplePNGURL.path])
        _ = try session.command("PASTE")
        _ = try session.command("saveFile", args: ["path": imgSheetURL.path])

        // Already PNG -> SAVE_AS_PNG must emit exact C++ status with ZERO undo & ZERO dirty!
        let noopPNG = try session.command("SAVE_AS_PNG")
        XCTAssertEqual(noopPNG["statusMessage"] as? String, "No image found to convert")
        XCTAssertEqual(noopPNG["dirty"] as? Bool, false)

        // Convert PNG -> JPEG
        let toJPEG = try session.command("SAVE_AS_JPEG")
        XCTAssertEqual(toJPEG["statusMessage"] as? String, "Images in selected cells have been converted to JPEG format.")
        XCTAssertEqual(toJPEG["cellImageFormat"] as? String, "J")
        XCTAssertEqual(toJPEG["dirty"] as? Bool, true)

        // Save clean, then repeat SAVE_AS_JPEG -> zero undo / zero dirty no-op
        _ = try session.command("saveFile", args: ["path": imgSheetURL.path])
        let noopJPEG = try session.command("SAVE_AS_JPEG")
        XCTAssertEqual(noopJPEG["statusMessage"] as? String, "No image found to convert")
        XCTAssertEqual(noopJPEG["dirty"] as? Bool, false)

        // Convert JPEG -> PNG
        let toPNG = try session.command("SAVE_AS_PNG")
        XCTAssertEqual(toPNG["statusMessage"] as? String, "Images in selected cells have been converted to PNG format.")
        XCTAssertEqual(toPNG["cellImageFormat"] as? String, "I")

        // IMAGECOPY
        let copied = try session.command("IMAGECOPY")
        XCTAssertEqual(copied["statusMessage"] as? String, "Bitmap copied to clipboard")
        XCTAssertEqual(copied["pasteboardPNGSize"] as? [Int], [4, 4])

        // IMAGESVA cancel vs save
        let saveCancelled = try session.command("saveSelectedImages", args: ["cancel": true])
        XCTAssertEqual(saveCancelled["statusMessage"] as? String, "Save cancelled.")
        XCTAssertEqual(saveCancelled["savedImageFiles"] as? [String], [])

        let exportImgURL = tempDir.appendingPathComponent("exported-img.png")
        let savedImg = try session.command("saveSelectedImages", args: ["path": exportImgURL.path])
        XCTAssertEqual(savedImg["statusMessage"] as? String, "Image(s) have been saved to disk.")
        XCTAssertEqual(savedImg["savedImageFiles"] as? [String], ["exported-img.png"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportImgURL.path))

        // 5e. Simplified & Traditional Chinese translations for Wave 25 status strings
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let zhHansCopy = try session.command("IMAGECOPY")
        XCTAssertEqual(zhHansCopy["statusMessage"] as? String, "位图已复制到剪贴板")
        let zhHansNoop = try session.command("SAVE_AS_PNG")
        XCTAssertEqual(zhHansNoop["statusMessage"] as? String, "未找到可转换的图像")
        let zhHansCancel = try session.command("saveSelectedImages", args: ["cancel": true])
        XCTAssertEqual(zhHansCancel["statusMessage"] as? String, "已取消保存。")
        let zhHansToJPG = try session.command("SAVE_AS_JPEG")
        XCTAssertEqual(zhHansToJPG["statusMessage"] as? String, "所选单元格中的图像已转换为 JPEG 格式。")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let zhHantToPNG = try session.command("SAVE_AS_PNG")
        XCTAssertEqual(zhHantToPNG["statusMessage"] as? String, "所選儲存格中的影像已轉換為 PNG 格式。")
        let zhHantSaved = try session.command("saveSelectedImages", args: ["path": tempDir.appendingPathComponent("tw.png").path])
        XCTAssertEqual(zhHantSaved["statusMessage"] as? String, "影像已儲存到磁碟。")
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ENTERGRIDN")
        let zhHantNoSub = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(zhHantNoSub["statusMessage"] as? String, "未建立子網格。")
    }

    // MARK: - 6. Headless E2E: MacOpenFiles Pre-Launch Buffering, Post-Launch Opens, Deduplication & Dock Reopen (`tsapp.h:142-153`)

    func testHeadlessE2EMacOpenFilesPreLaunchPostLaunchAndDockReopen() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave25-macopen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Prepare alpha.cts, beta.cts, symlink to alpha.cts, and imported.csv
        var alphaSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        alphaSheet.root.modifyCell(at: [0]) { $0.text = "AlphaMarker" }
        let alphaURL = tempDir.appendingPathComponent("alpha.cts")
        try TreeSheetsCTS.writeCTS(alphaSheet).write(to: alphaURL)

        var betaSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        betaSheet.root.modifyCell(at: [0]) { $0.text = "BetaMarker" }
        let betaURL = tempDir.appendingPathComponent("beta.cts")
        try TreeSheetsCTS.writeCTS(betaSheet).write(to: betaURL)

        let alphaLinkURL = tempDir.appendingPathComponent("alpha-link.cts")
        try FileManager.default.createSymbolicLink(at: alphaLinkURL, withDestinationURL: alphaURL)

        let csvURL = tempDir.appendingPathComponent("imported.csv")
        try "ColA,ColB\n10,20\n".write(to: csvURL, atomically: true, encoding: .utf8)

        // 6a. Pre-launch buffered Finder open (`application(_:open:)` before `WorkbenchState` exists)
        let session = try launchSession(
            userDataDir: tempDir.appendingPathComponent("profile", isDirectory: true),
            extraArgs: ["--prelaunch-open-url", alphaURL.path]
        )
        defer { session.terminateAndWait() }

        let launched = try session.command("inspect", args: ["path": [0]])
        XCTAssertEqual(launched["openCount"] as? Int, 1, "Pre-launch Finder file must open directly without tutorial fallback")
        XCTAssertEqual(launched["filePath"] as? String, alphaURL.standardizedFileURL.path)
        XCTAssertEqual(launched["cellText"] as? String, "AlphaMarker")

        // 6b. Post-launch MacOpenFiles with .cts + .csv import
        let afterPostOpen = try session.command("macOpenFiles", args: ["paths": [betaURL.path, csvURL.path]])
        XCTAssertEqual(afterPostOpen["openCount"] as? Int, 3, "Both beta.cts and imported.csv must open cleanly")
        XCTAssertEqual(afterPostOpen["documentName"] as? String, "imported.csv.cts")
        let csvCell = try session.command("inspect", args: ["path": [0]])
        XCTAssertEqual(csvCell["cellText"] as? String, "ColA")

        // 6c. Duplicate-tab focusing via canonical symlink path (`alpha-link.cts` -> focuses existing `alpha.cts` tab)
        let afterDupOpen = try session.command("macOpenFiles", args: ["paths": [alphaLinkURL.path]])
        XCTAssertEqual(afterDupOpen["openCount"] as? Int, 3, "Opening already-open file via symlink must NOT create a duplicate tab")
        XCTAssertEqual(afterDupOpen["filePath"] as? String, alphaURL.standardizedFileURL.path)

        // 6d. Minimize window -> post-launch MacOpenFiles restores window & focuses canvas
        let minimized = try session.command("minimizeWindow")
        XCTAssertEqual(minimized["windowMinimized"] as? Bool, true)
        let focusBeforeOpen = (minimized["canvasFocusRequestCount"] as? Int) ?? 0

        let afterRestoreByOpen = try session.command("macOpenFiles", args: ["paths": [betaURL.path]])
        XCTAssertEqual(afterRestoreByOpen["windowMinimized"] as? Bool, false)
        XCTAssertEqual(afterRestoreByOpen["filePath"] as? String, betaURL.standardizedFileURL.path)
        XCTAssertGreaterThan((afterRestoreByOpen["canvasFocusRequestCount"] as? Int) ?? 0, focusBeforeOpen)

        // 6e. Minimize to tray (`TOTRAY`) -> Dock reopen (`applicationShouldHandleReopen`) restores window, hides tray & focuses canvas!
        _ = try session.command("TOTRAY")
        let inTray = try session.command("minimizeWindow")
        XCTAssertEqual(inTray["windowMinimized"] as? Bool, true)
        XCTAssertEqual(inTray["trayVisible"] as? Bool, true)
        let dockCountBefore = (inTray["dockReopenCount"] as? Int) ?? 0
        let focusBeforeDock = (inTray["canvasFocusRequestCount"] as? Int) ?? 0

        let afterDockReopen = try session.command("dockReopen", args: ["hasVisibleWindows": false])
        XCTAssertEqual(afterDockReopen["windowMinimized"] as? Bool, false, "Dock reopen must restore window from tray")
        XCTAssertEqual(afterDockReopen["trayVisible"] as? Bool, false, "Dock reopen must hide tray icon")
        XCTAssertEqual(afterDockReopen["dockReopenCount"] as? Int, dockCountBefore + 1)
        XCTAssertGreaterThan((afterDockReopen["canvasFocusRequestCount"] as? Int) ?? 0, focusBeforeDock)
    }
}
