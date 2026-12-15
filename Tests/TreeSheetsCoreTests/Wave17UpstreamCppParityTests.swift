import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 17 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`
/// (`upstream/src/evaluator.h`, `aggregate.h`, `grid.h`, `treesheets_impl.h`, `script_interface.h`,
/// `lobster_impl.cpp`, `agent_server.h`, `system.h`, `cell.h`, `document.h`, `macos.mm`, `tsframe.h`).
final class Wave17UpstreamCppParityTests: XCTestCase {

    // MARK: - 1. Program & Evaluator (`upstream/src/evaluator.h`, `grid.h`, `document.h`)

    /// Verifies `upstream/src/evaluator.h:181-198`:
    /// When `left` has empty text and a grid `g1`, and `right` has BOTH header text and a same-size grid `g2`,
    /// elementwise grid-grid evaluation takes priority over scalar broadcast; if `g2` has different dimensions,
    /// `right` falls back to scalar broadcast.
    func testProgramBinaryGridPriorityOverScalarBroadcast() throws {
        var sheet = Sheet.makeEmpty(cols: 4, rows: 1)

        var leftGrid = try Grid(cols: 2, rows: 1)
        leftGrid.cells[0].text = "10"
        leftGrid.cells[1].text = "20"
        sheet.root.grid!.cells[0] = Cell(text: "", grid: leftGrid)
        sheet.root.grid!.cells[1] = Cell(text: "+", type: 1)

        var rightGrid = try Grid(cols: 2, rows: 1)
        rightGrid.cells[0].text = "3"
        rightGrid.cells[1].text = "7"
        // Header text is non-empty (`"100"`), but grid dimensions match `leftGrid` (2x1).
        sheet.root.grid!.cells[2] = Cell(text: "100", grid: rightGrid)
        sheet.root.grid!.cells[3] = Cell(text: "", type: 3)

        let res = TreeSheetsProgram.evaluate(in: &sheet)
        XCTAssertEqual(res.error, "")
        XCTAssertEqual(sheet.root.grid!.cells[3].grid?.cells.map(\.text), ["13", "27"])

        // Mismatched right grid (3x1) with non-empty header text `"100"` falls back to scalar broadcast (`evaluator.h:192-198`).
        var mismatchedRightGrid = try Grid(cols: 3, rows: 1)
        mismatchedRightGrid.cells[0].text = "1"
        mismatchedRightGrid.cells[1].text = "2"
        mismatchedRightGrid.cells[2].text = "3"
        sheet.root.grid!.cells[2] = Cell(text: "100", grid: mismatchedRightGrid)
        sheet.root.grid!.cells[3] = Cell(text: "", type: 3)

        let resBroadcast = TreeSheetsProgram.evaluate(in: &sheet)
        XCTAssertEqual(resBroadcast.error, "")
        XCTAssertEqual(sheet.root.grid!.cells[3].grid?.cells.map(\.text), ["110", "120"])
    }

    /// Verifies `upstream/src/document.h:2480`: successful `EXECUTE` reports `"Evaluation finished."`.
    func testExecuteCommandReportsCompletionMessage() throws {
        var sheet = Sheet.makeEmpty(cols: 4, rows: 1)
        sheet.root.grid!.cells[0] = Cell(text: "6", type: 0)
        sheet.root.grid!.cells[1] = Cell(text: "*", type: 1)
        sheet.root.grid!.cells[2] = Cell(text: "7", type: 0)
        sheet.root.grid!.cells[3] = Cell(text: "", type: 3)
        let doc = SheetDocument(doc: sheet)

        var opts = EditCommandOptions()
        var status = ""
        opts.message = { status = $0 }
        try TreeSheetsEditCommands.execute("EXECUTE", on: doc, options: &opts)
        XCTAssertEqual(status, "Evaluation finished.")
        XCTAssertEqual(doc.doc.root.grid?.cells[3].text, "42")
    }

    /// Verifies `FormulaEvaluator::IsBareName`, `Names`, `Assigned`, and `Completions`
    /// (`upstream/src/evaluator.h:382-488`).
    func testFormulaNamesAndCompletionsParity() throws {
        XCTAssertTrue(TreeSheetsFormulas.isBareName("Unit price"))
        XCTAssertTrue(TreeSheetsFormulas.isBareName("_total_2025"))
        XCTAssertFalse(TreeSheetsFormulas.isBareName(""))
        XCTAssertFalse(TreeSheetsFormulas.isBareName("2025Sales"))
        XCTAssertFalse(TreeSheetsFormulas.isBareName("Sales, 2025"))
        XCTAssertFalse(TreeSheetsFormulas.isBareName("Lead "))

        var sheet = Sheet.makeEmpty(cols: 3, rows: 2)
        // [0]: named grid "Income"
        var incomeGrid = try Grid(cols: 1, rows: 1)
        incomeGrid.cells[0].text = "100"
        sheet.root.grid!.cells[0] = Cell(text: "Income", grid: incomeGrid)
        // [1]: named grid with comma "Sales, 2025"
        var salesGrid = try Grid(cols: 1, rows: 1)
        salesGrid.cells[0].text = "250"
        sheet.root.grid!.cells[1] = Cell(text: "Sales, 2025", grid: salesGrid)
        // [2]: CT_VARD variable assignment with destructuring subgrid (grid itself skipped in ForNearest, variable names added at end)
        var destructGrid = try Grid(cols: 2, rows: 1)
        destructGrid.cells[0].text = "Alpha"
        destructGrid.cells[1].text = "Beta"
        sheet.root.grid!.cells[2] = Cell(text: "TotalVar", type: 2, grid: destructGrid)
        // [3]: formula cell querying names
        sheet.root.grid!.cells[3] = Cell(text: "=", type: 6)

        let names = TreeSheetsFormulas.availableNames(in: sheet, from: [3])
        XCTAssertEqual(names, ["Income", "Sales, 2025", "Alpha", "Beta", "TotalVar"])

        // Inside unclosed single-quoted literal -> no completions (`evaluator.h:437`)
        XCTAssertEqual(TreeSheetsFormulas.completions(names: names, input: "='SUM"), [])

        // Outside parens: aggregate, text functions, TITLE(), and bare names only (`evaluator.h:467-487`)
        let sCompletions = TreeSheetsFormulas.completions(names: names, input: "=S")
        XCTAssertTrue(sCompletions.contains("=SUM("))
        XCTAssertTrue(sCompletions.contains("=SUBSTITUTE("))
        XCTAssertTrue(sCompletions.contains("=SUBSET("))
        XCTAssertFalse(sCompletions.contains("=Sales, 2025"))

        let topNames = TreeSheetsFormulas.completions(names: names, input: "=I")
        XCTAssertEqual(topNames, ["=Income"])

        // Inside SUM( -> allows comma names without quotes, closes with ")" (`evaluator.h:456-464`)
        let inSum = TreeSheetsFormulas.completions(names: names, input: "=SUM(Sal")
        XCTAssertEqual(inSum, ["=SUM(Sales, 2025)"])

        // Inside SUBSET( -> comma names require quotes, non-comma names close with ", " (`evaluator.h:456-464`)
        let inSubsetUnquoted = TreeSheetsFormulas.completions(names: names, input: "=SUBSET(Sal")
        XCTAssertEqual(inSubsetUnquoted, [])
        let inSubsetQuoted = TreeSheetsFormulas.completions(names: names, input: "=SUBSET(\"Sal")
        XCTAssertEqual(inSubsetQuoted, ["=SUBSET(\"Sales, 2025\", "])
        let inSubsetPlain = TreeSheetsFormulas.completions(names: names, input: "=SUBSET(Inc")
        XCTAssertEqual(inSubsetPlain, ["=SUBSET(Income, "])
    }

    // MARK: - 2. Exchange XML Import (`upstream/src/system.h:757, 796-810`, `cell.h:486`)

    /// Verifies `upstream/src/system.h:757, 801-810` & `cell.h:486`:
    /// - Empty `<run>` nodes are skipped
    /// - Imported runs are normalized against cell style
    /// - Out-of-range `align`, `valign`, and `type` fall back to `0`
    /// - `<cell type="6">` without leading `=` has `=` prepended (`SyncFormula`)
    func testXMLImportValidationNormalizationAndSyncFormula() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <cell>
          <grid>
            <row>
              <cell align="99" valign="-2" type="42" stylebits="1"><run stylebits="1"></run><run stylebits="1">Bold</run><run stylebits="2">Ital</run></cell>
              <cell type="6">SUM(Items)</cell>
            </row>
          </grid>
        </cell>
        """
        let imported = try TreeSheetsExchange.fromXML(xml)
        let c0 = try XCTUnwrap(imported.root.grid?.cells[0])
        let c1 = try XCTUnwrap(imported.root.grid?.cells[1])

        XCTAssertEqual(c0.align, 0, "Out-of-range align must fall back to AUTO (0) (`system.h:804-805`)")
        XCTAssertEqual(c0.valign, 0, "Out-of-range valign must fall back to AUTO (0) (`system.h:807-808`)")
        XCTAssertEqual(c0.type, 0, "Out-of-range type must fall back to CT_DATA (0)")
        XCTAssertEqual(c0.text, "BoldItal")
        // Empty run skipped (`system.h:757`), run matching cell style stripped by normalizeRuns (`system.h:810`)
        XCTAssertEqual(c0.runs, [TextRun(start: 4, length: 4, style: 2, color: nil)])

        XCTAssertEqual(c1.type, 6)
        XCTAssertEqual(c1.text, "=SUM(Items)", "CT_FORMULA XML cell must sync leading '=' (`system.h:802`, `cell.h:486`)")
    }

    // MARK: - 3. Lobster API, Agent Server & macOS Platform E2E (`treesheets_impl.h`, `lobster_impl.cpp`, `agent_server.h`, `document.h:2792`, `macos.mm`)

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

        func sendRawBytes(_ rawLine: Data) throws -> [String: Any] {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: "Wave17Agent", code: Int(errno))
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
                throw NSError(domain: "Wave17Agent", code: Int(errno))
            }

            var framed = rawLine
            if framed.last != 0x0a { framed.append(0x0a) }
            try framed.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < framed.count {
                    let n = Darwin.write(fd, base.advanced(by: written), framed.count - written)
                    if n > 0 { written += n } else if errno != EINTR { throw NSError(domain: "Wave17Agent", code: Int(errno)) }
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
                    throw NSError(domain: "Wave17Agent", code: Int(errno))
                }
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any])
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let idStr = "\(nextID)"
            nextID += 1
            var payload: [String: Any] = ["id": idStr, "token": token, "cmd": cmd]
            for (k, v) in extra { payload[k] = v }
            let data = try JSONSerialization.data(withJSONObject: payload)
            return try sendRawBytes(data)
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

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let buildBinDir = testBundleURL.deletingLastPathComponent()
        let direct = buildBinDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for rel in [".build/debug/TreeSheetsApp", ".build/arm64-apple-macosx/debug/TreeSheetsApp", ".build/release/TreeSheetsApp"] {
            let candidate = repoRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw XCTSkip("TreeSheetsApp executable not found")
    }

    private func launchSession(userDataDir: URL, files: [URL] = []) throws -> AgentSession {
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let executable = try locateTreeSheetsAppExecutable()
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = ["--isolated", "--headless", "--agent", "--user-data-dir=\(userDataDir.path)"] + files.map(\.path)
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSock = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let expectedTok = expectedSock + ".token"
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: expectedSock) {
                // `upstream/src/agent_server.h:213-224`: token MUST already exist once `.sock` appears!
                let tok = try String(contentsOfFile: expectedTok, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                XCTAssertEqual(tok.count, 32)
                return AgentSession(process: proc, socketPath: expectedSock, tokenPath: expectedTok, token: tok)
            }
            usleep(20_000)
        }
        proc.terminate()
        XCTFail("Timed out waiting for agent socket at \(expectedSock)")
        throw NSError(domain: "Wave17Agent", code: -1)
    }

    /// End-to-end verification of Wave 17 fixes across `agent_server.h`, `treesheets_impl.h`, `lobster_impl.cpp`,
    /// `document.h:2792-2805` (`A_DEFBGCOL`), and `macos.mm:4-41` (`GetImageFromMacClipboard` Retina scale).
    func testAgentProtocolLobsterAPISymlinkLoadDefBgColAndMacOSRetinaClipboard() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("wave17-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a test .cts document and a symlink in /tmp pointing to it (tests macOS symlink canonicalization)
        var initSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        initSheet.root.background = 0xffffff
        initSheet.root.grid!.cells[0].text = "DefaultBG"
        initSheet.root.grid!.cells[0].background = 0xffffff
        var customSub = try Grid(cols: 1, rows: 1)
        customSub.cells[0].text = "InsideCustom"
        customSub.cells[0].background = 0xffffff
        var customCell = Cell(text: "CustomBG", grid: customSub)
        customCell.background = 0x00ffff
        initSheet.root.grid!.cells[1] = customCell
        initSheet.root.grid!.cells[2] = Cell(text: "='+'", type: 6)
        initSheet.root.grid!.cells[3] = Cell(text: "SpanTarget", type: 0)

        let docURL = tempDir.appendingPathComponent("wave17.cts")
        try TreeSheetsCTS.writeCTS(initSheet).write(to: docURL)

        let symlinkURL = URL(fileURLWithPath: "/tmp/wave17-symlink-\(UUID().uuidString).cts")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: docURL)
        defer { try? FileManager.default.removeItem(at: symlinkURL) }

        let session = try launchSession(userDataDir: tempDir.appendingPathComponent("profile"), files: [docURL])
        defer { session.terminateAndWait() }

        // 1. Agent server protocol error parity (`upstream/src/agent_server.h:330, 347-355`)
        let malformed = try session.sendRawBytes(Data("{not json".utf8))
        XCTAssertEqual(malformed["ok"] as? Bool, false)
        XCTAssertEqual(malformed["error"] as? String, "malformed request")

        let unknownCmd = try session.request(cmd: "nonexistent")
        XCTAssertEqual(unknownCmd["ok"] as? Bool, false)
        XCTAssertEqual(unknownCmd["error"] as? String, "unknown cmd")

        let emptyEval = try session.request(cmd: "eval")
        XCTAssertEqual(emptyEval["ok"] as? Bool, false)
        XCTAssertEqual(emptyEval["error"] as? String, "eval needs 'code' or 'file'")

        // 2. Preserve `ts.agent_result` even when script subsequently errors (`agent_server.h:350-352`)
        let partialErr = try session.request(cmd: "eval", extra: [
            "code": """
            import std
            ts.agent_result("before-error")
            ts.goto_child(999)
            """
        ])
        XCTAssertEqual(partialErr["ok"] as? Bool, false)
        XCTAssertEqual(partialErr["result"] as? String, "before-error")

        // 3. Lobster API parity:
        //    - `ts.set_border_color` on leaf cell must NOT mark doc dirty (`treesheets_impl.h:371`)
        //    - `ts.load_document` via macOS symlink returns true (`lobster_impl.cpp:462-463`)
        //    - `ts.set_relative_size` clamps to -10..10 (`lobster_impl.cpp:291`)
        //    - `ts.set_span_text_color` + `ts.get_span_text_color` round-trips (`lobster_impl.cpp:336-351`)
        //    - `ts.set_cell_type(1)` on formula evaluating to `"+"` becomes CT_CODE (`treesheets_impl.h:607`)
        let borderNoOp = try session.request(cmd: "eval", extra: [
            "code": """
            import std
            ts.goto_child(0)
            ts.set_border_color(float4 { 1.0, 0.0, 0.0, 1.0 }, false)
            let mod = ts.is_modified()
            let loaded = ts.load_document("\(symlinkURL.path)")
            ts.agent_result("{mod}|{loaded}")
            """
        ])
        XCTAssertEqual(borderNoOp["ok"] as? Bool, true, "Lobster error: \(borderNoOp["error"] ?? "")")
        XCTAssertEqual(borderNoOp["result"] as? String, "false|true")

        let apiParity = try session.request(cmd: "eval", extra: [
            "code": """
            import std
            ts.goto_child(2)
            ts.set_cell_type(1)
            let ct = ts.get_cell_type()
            ts.goto_parent()
            ts.goto_child(3)
            ts.set_relative_size(99)
            let rs = ts.get_relative_size()
            ts.set_span_text_color(0, 4, float4 { 0.0, 1.0, 0.0, 1.0 })
            let col = ts.get_span_text_color(0)
            ts.agent_result("{ct}|{rs}|{int(col.y * 255.0 + 0.5)}")
            """
        ])
        XCTAssertEqual(apiParity["ok"] as? Bool, true, "Lobster error: \(apiParity["error"] ?? "")")
        XCTAssertEqual(apiParity["result"] as? String, "1|10|255")

        // 4. `A_DEFBGCOL` top-down propagation (`upstream/src/document.h:2792-2805`):
        //    Root (0xffffff -> 0x112233) and [0] (0xffffff -> 0x112233) update;
        //    [1] (custom 0x00ffff) and its child [1, 0] (0xffffff under custom parent) stay unchanged!
        _ = try session.command("applyDocumentBackgroundColor", args: ["color": 0x112233])
        let bgCheck = try session.request(cmd: "eval", extra: [
            "code": """
            import std
            let r = ts.get_background_color()
            ts.goto_child(0)
            let c0 = ts.get_background_color()
            ts.goto_parent()
            ts.goto_child(1)
            let c1 = ts.get_background_color()
            ts.goto_child(0)
            let c10 = ts.get_background_color()
            ts.agent_result("{int(r.x*255+0.5)},{int(c0.x*255+0.5)},{int(c1.y*255+0.5)},{int(c10.x*255+0.5)}")
            """
        ])
        XCTAssertEqual(bgCheck["ok"] as? Bool, true, "Lobster error: \(bgCheck["error"] ?? "")")
        // Note: TreeSheets stores native 0xBBGGRR color, so 0x112233 has R=0x33=51, G=0x22=34, B=0x11=17.
        // 0x00ffff has R=255, G=255, B=0; 0xffffff has R=255.
        XCTAssertEqual(bgCheck["result"] as? String, "51,51,255,255")

        // 5. `SETFONT` alias opens font prompt (`upstream/src/tsframe.h:741, 909, 1917`)
        let fontDialog = try session.command("runCommand", args: ["id": "SETFONT"])
        let fontDialogInfo = try XCTUnwrap(fontDialog["activeDialog"] as? [String: Any])
        XCTAssertEqual(fontDialogInfo["id"] as? String, "fontPrompt:false")
        _ = try session.command("dismissDialog")

        // 6. macOS Retina clipboard image paste preserves 2x scaleFactor (`upstream/src/macos.mm:4-41`)
        let rgba = try RGBAPixelBuffer(width: 40, height: 20, data: [UInt8](repeating: 0xff, count: 40 * 20 * 4))
        let pngBytes = try TreeSheetsImageResampler.encode(rgba, format: .png)
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "externalPNGBase64": pngBytes.base64EncodedString(),
            "externalImageScale": 2.0
        ])
        _ = try session.command("selectCell", args: ["path": [0]])
        let afterPaste = try session.command("PASTE", args: ["path": [0]])
        let photoInfo = try XCTUnwrap(afterPaste["photo"] as? [String: Any])
        XCTAssertEqual(photoInfo["shownWidth"] as? Int, 20, "40px Retina image at 2.0 scale must display at 20pt (`macos.mm:24`)")
        XCTAssertEqual(photoInfo["shownHeight"] as? Int, 10)

        // 7. `ts.close_agent_socket()` defers closing until AFTER the current eval reply is written (`treesheets_impl.h:479-486`)
        let closeReply = try session.request(cmd: "eval", extra: [
            "code": """
            import std
            ts.agent_result("goodbye-after-reply")
            ts.close_agent_socket()
            """
        ])
        XCTAssertEqual(closeReply["ok"] as? Bool, true, "Reply must arrive BEFORE socket closes (`treesheets_impl.h:481`)")
        XCTAssertEqual(closeReply["result"] as? String, "goodbye-after-reply")

        // Wait briefly for deferred socket teardown
        let closeDeadline = Date().addingTimeInterval(3.0)
        while Date() < closeDeadline && FileManager.default.fileExists(atPath: session.socketPath) {
            usleep(20_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.socketPath), "Socket must be removed after deferred close")
        XCTAssertFalse(FileManager.default.fileExists(atPath: session.tokenPath), "Token file must be removed after deferred close")
    }
}
