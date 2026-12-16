import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 55 Core & Headless E2E tests covering:
/// 1. Original C++ Text-Mode Command Parity (`upstream/src/document.h:3094-3103, 3985-4062`):
///    - `"only works in cell text mode"` guard on `BACKSPACE_WORD`, `SHOME`, `SEND` (and `SPLITCELL`) when `d.editing == nil`,
///      plus exact `en` / `zh_CN` / `zh_TW` localization.
///    - `DELETE_WORD` outside text edit mode preserves exact C++ `document.h:3094-3103` safe zero-dirty no-op.
///    - Zero-undo / zero-dirty collapsed boundary caret guard (`BACKSPACE_WORD` at `0`, `DELETE_WORD` at end).
///    - Inline edit `HOME` / `END` / `CHOME` / `CEND` / `SHOME` / `SEND` caret movement & selection extension
///      without exiting edit mode or jumping grid selection, while grid-mode `HOME`/`END`/`CHOME`/`CEND` remain intact.
/// 2. Spotlight Quick-Jump Palette (`QUICKJUMP` / `⌘⇧O`) v2:
///    - `#` / `#tag` mode listing & filtering tagged cells with exact `{tagBg, tagFg}` color metadata (`0xBBGGRR`),
///      auto-unfolding folded ancestors without dirtying the document when jumping to a folded leaf tagged cell,
///      selecting that exact leaf cell, and zooming into tagged subgrids.
///    - Recent Views marking (`isRecentView`) and recency boost on empty queries from `viewHistoryBack` / `viewHistoryForward`,
///      plus `en` / `zh_CN` / `zh_TW` localization and zero `AttributeGraph` warnings.
/// 3. `TreeSheetsPluginKit` 1-Click "Copy Diagnostics" UX:
///    - Broken `.metal` shader plugin -> `RELOADPLUGINS` -> `copyPluginDiagnostics` -> clipboard receives exact Metal
///      compiler diagnostic + localized status (`en` / `zh_CN` / `zh_TW`) + `spatialGather` stays #1 default.
final class Wave55TextModeQuickJumpTagsAndDiagnosticsCopyTests: XCTestCase {

    // MARK: - Hardened Headless App Session Helper (using TestUnixSocketHelper)

    private final class RunningWorkbenchSession {
        let process: Process
        let socketPath: String
        let tokenPath: String
        let token: String
        let stderrURL: URL
        private var nextRequestID: Int = 1

        init(process: Process, socketPath: String, tokenPath: String, token: String, stderrURL: URL) {
            self.process = process
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
            self.stderrURL = stderrURL
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave55AgentClient")
            defer { Darwin.close(fd) }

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
                        throw NSError(domain: "Wave55AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave55AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave55AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave55AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
            if (reply["ok"] as? Bool) != true {
                let msg = (reply["error"] as? String) ?? "Unknown error"
                throw NSError(domain: "Wave55AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
            }
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func inspect() throws -> [String: Any] {
            try command("getState")
        }

        @discardableResult
        func stopAndReadStderr() -> String {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(3.0)
                while process.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            return (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave55TextModeQuickJumpTagsAndDiagnosticsCopyTests.self).bundleURL
        let productsDir = bundleDir.deletingLastPathComponent()
        let direct = productsDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let parent = productsDir.deletingLastPathComponent().appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: parent.path) {
            return parent
        }
        throw XCTSkip("TreeSheetsApp executable not found in \(productsDir.path)")
    }

    private func launchHeadlessSession(configDir: URL) throws -> RunningWorkbenchSession {
        let exe = try appExecutableURL()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let endpointFile = configDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")
        let stderrURL = configDir.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        proc.standardError = stderrHandle
        try proc.run()
        try? stderrHandle.close()

        let deadline = Date().addingTimeInterval(10.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                let errText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
                throw NSError(domain: "Wave55Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
            }
            if let s = try? String(contentsOf: endpointFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               FileManager.default.fileExists(atPath: s),
               let t = try? String(contentsOfFile: s + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                socketPath = s
                tokenPath = s + ".token"
                token = t
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        guard let sp = socketPath, let tp = tokenPath, let tok = token else {
            proc.terminate()
            throw NSError(domain: "Wave55Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok, stderrURL: stderrURL)
    }

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    @discardableResult
    private func runEdit(_ id: String, on doc: SheetDocument, width: Int = 80) throws -> Bool {
        var opts = EditCommandOptions(width: width)
        return try TreeSheetsEditCommands.execute(id, on: doc, options: &opts)
    }

    // MARK: - 1. Original C++ Text-Mode Command Parity (Unit + Headless E2E Localization)

    func testTextModeCommandParityGuardsBoundaryAndInlineCaretNavigation() throws {
        // 1a. Non-edit mode guards (`upstream/src/document.h:3985, 4033, 4042-4043`)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 2, defaultWidth: 6))
        d.doc.root.grid?.cells[4].text = "Alpha Beta Gamma"
        d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        d.markWritten(d.saveVersion)

        XCTAssertNil(d.editing)
        for cmd in ["BACKSPACE_WORD", "SHOME", "SEND", "SPLITCELL"] {
            XCTAssertThrowsError(try runEdit(cmd, on: d)) { error in
                XCTAssertEqual(
                    error.localizedDescription,
                    "only works in cell text mode",
                    "\(cmd) outside cell text mode must throw exact C++ message"
                )
            }
            XCTAssertFalse(d.dirty, "\(cmd) rejection must not dirty document")
            XCTAssertFalse(d.canUndo, "\(cmd) rejection must not push undo")
        }

        // `DELETE_WORD` outside text edit mode matches `upstream/src/document.h:3094-3103` (safe no-op)
        XCTAssertTrue(try runEdit("DELETE_WORD", on: d))
        XCTAssertFalse(d.dirty)
        XCTAssertFalse(d.canUndo)
        XCTAssertEqual(d.one?.text, "Alpha Beta Gamma")

        // Grid-mode HOME/END/CHOME/CEND preserve grid selection jumps when editing == nil
        XCTAssertTrue(try runEdit("HOME", on: d))
        XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(try runEdit("END", on: d))
        XCTAssertEqual(d.sel, GridSelection(grid: [], x: 2, y: 1, w: 1, h: 1))
        XCTAssertTrue(try runEdit("CHOME", on: d))
        XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(try runEdit("CEND", on: d))
        XCTAssertEqual(d.sel, GridSelection(grid: [], x: 2, y: 1, w: 1, h: 1))

        // 1b. Zero-undo / zero-dirty caret boundary guard (`upstream/src/document.h:3082, 3096, 4034`)
        d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        d.markWritten(d.saveVersion)
        d.begin(.start)
        XCTAssertEqual(d.editing?.caret.start, 0)
        XCTAssertEqual(d.editing?.caret.end, 0)
        try runEdit("BACKSPACE_WORD", on: d)
        XCTAssertFalse(d.dirty, "BACKSPACE_WORD at caret 0 must not dirty doc")
        XCTAssertFalse(d.canUndo, "BACKSPACE_WORD at caret 0 must not create undo snapshot")
        try runEdit("BACKSPACE", on: d)
        XCTAssertFalse(d.dirty)
        XCTAssertFalse(d.canUndo)

        try runEdit("CEND", on: d)
        let textUTF16Len = "Alpha Beta Gamma".utf16.count
        XCTAssertEqual(d.editing?.caret.start, textUTF16Len)
        XCTAssertEqual(d.editing?.caret.end, textUTF16Len)
        try runEdit("DELETE_WORD", on: d)
        XCTAssertFalse(d.dirty, "DELETE_WORD at end of text must not dirty doc")
        XCTAssertFalse(d.canUndo, "DELETE_WORD at end of text must not create undo snapshot")
        try runEdit("DELETE", on: d)
        XCTAssertFalse(d.dirty)
        XCTAssertFalse(d.canUndo)

        // 1c. Inline edit HOME/END/CHOME/CEND/SHOME/SEND stay in inline edit mode without jumping grid selection!
        let expectedSel = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)
        d.doc.root.grid?.widths[1] = 5 // wraps "Alpha Beta Gamma" into ["Alpha", "Beta", "Gamma"]
        d.editing?.caret = Caret(start: 8, end: 8, backward: false) // inside "Beta" (starts at 6, ends at 10)

        try runEdit("HOME", on: d, width: 5)
        XCTAssertNotNil(d.editing, "HOME inside inline edit must stay in edit mode")
        XCTAssertEqual(d.sel, expectedSel, "HOME inside inline edit must not jump grid selection")
        XCTAssertEqual(d.editing?.caret.start, 6)
        XCTAssertEqual(d.editing?.caret.end, 6)

        try runEdit("END", on: d, width: 5)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.sel, expectedSel)
        XCTAssertEqual(d.editing?.caret.start, 10)
        XCTAssertEqual(d.editing?.caret.end, 10)

        try runEdit("SHOME", on: d, width: 5)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.sel, expectedSel)
        XCTAssertEqual(d.editing?.caret.start, 0)
        XCTAssertEqual(d.editing?.caret.end, 10)
        XCTAssertEqual(d.editing?.caret.backward, true)

        try runEdit("SEND", on: d, width: 5)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.sel, expectedSel)
        XCTAssertEqual(d.editing?.caret.start, 10)
        XCTAssertEqual(d.editing?.caret.end, textUTF16Len)
        XCTAssertEqual(d.editing?.caret.backward, false)

        try runEdit("CHOME", on: d, width: 5)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.sel, expectedSel)
        XCTAssertEqual(d.editing?.caret.start, 0)
        XCTAssertEqual(d.editing?.caret.end, 0)

        try runEdit("CEND", on: d, width: 5)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.sel, expectedSel)
        XCTAssertEqual(d.editing?.caret.start, textUTF16Len)
        XCTAssertEqual(d.editing?.caret.end, textUTF16Len)

        // 1d. Headless E2E localized status check for `"only works in cell text mode"` in en / zh_CN / zh_TW
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave55-textmode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let enRes = try session.command("runCommand", args: ["id": "BACKSPACE_WORD"])
        XCTAssertEqual(enRes["statusMessage"] as? String, "only works in cell text mode")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNRes = try session.command("runCommand", args: ["id": "SHOME"])
        XCTAssertEqual(zhCNRes["statusMessage"] as? String, "仅在单元格文本编辑模式下有效")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWRes = try session.command("runCommand", args: ["id": "SEND"])
        XCTAssertEqual(zhTWRes["statusMessage"] as? String, "僅在儲存格文字編輯模式下有效")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }

    // MARK: - 2. Spotlight Quick-Jump `#tag` & Recent Views Boost E2E

    func testQuickJumpTagModeLeafAndSubgridJumpAndRecentViewsBoostE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave55-quickjump-tags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build multi-level sheet with custom-colored tags, folded ancestors, tagged leaf & tagged subgrid:
        // Root (3x1):
        //   [0] "Engineering" (folded = true!) -> 2x1 subgrid:
        //       [0, 0] "Urgent" (tagged subgrid!) -> 2x1 subgrid ["Hotfix", "Deploy"]
        //       [0, 1] "Backend" (folded = true!) -> 2x1 subgrid:
        //           [0, 1, 0] "Notes" (plain leaf)
        //           [0, 1, 1] "TODO" (tagged leaf inside doubly-folded branch!)
        //   [1] "Done" (tagged leaf at root)
        //   [2] "Roadmap" -> 1x1 subgrid:
        //       [2, 0] "Q4" -> 1x1 subgrid ["Launch"]
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        let todoBg: UInt32 = 0xD8F5FF
        let todoFg: UInt32 = 0x1122AA
        let urgentBg: UInt32 = 0xCCDDFF
        let urgentFg: UInt32 = 0x0000CC
        let doneBg: UInt32 = 0xDDFFDD
        let doneFg: UInt32 = 0x006600
        sheet.tags = [
            TagEntry(name: "TODO", background: todoBg, foreground: todoFg),
            TagEntry(name: "Urgent", background: urgentBg, foreground: urgentFg),
            TagEntry(name: "Done", background: doneBg, foreground: doneFg)
        ]

        var engSub = try Grid(cols: 2, rows: 1)
        engSub.folded = true
        engSub.cells[0].text = "Urgent"
        var urgentSub = try Grid(cols: 2, rows: 1)
        urgentSub.cells[0].text = "Hotfix"
        urgentSub.cells[1].text = "Deploy"
        engSub.cells[0].grid = urgentSub

        engSub.cells[1].text = "Backend"
        var backendSub = try Grid(cols: 2, rows: 1)
        backendSub.folded = true
        backendSub.cells[0].text = "Notes"
        backendSub.cells[1].text = "TODO"
        engSub.cells[1].grid = backendSub

        sheet.root.grid?.cells[0].text = "Engineering"
        sheet.root.grid?.cells[0].grid = engSub

        sheet.root.grid?.cells[1].text = "Done"

        var roadmapSub = try Grid(cols: 1, rows: 1)
        roadmapSub.cells[0].text = "Q4"
        var q4Sub = try Grid(cols: 1, rows: 1)
        q4Sub.cells[0].text = "Launch"
        roadmapSub.cells[0].grid = q4Sub
        sheet.root.grid?.cells[2].text = "Roadmap"
        sheet.root.grid?.cells[2].grid = roadmapSub

        let sheetURL = tempDir.appendingPathComponent("wave55-tags.cts")
        try writeSheet(sheet, to: sheetURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": sheetURL.path])

        // 1. `#` lists all 3 tagged cells with exact {tagBg, tagFg} metadata & target paths
        let allTagsRes = try session.command("quickJumpEntries", args: ["query": "#"])
        let allTagEntries = try XCTUnwrap(allTagsRes["entries"] as? [[String: Any]])
        XCTAssertEqual(allTagEntries.count, 3, "Expected all 3 tagged cells for '#' query")
        let allTagsElapsedMs = try XCTUnwrap(allTagsRes["elapsedMs"] as? Double)
        XCTAssertLessThan(allTagsElapsedMs, 25.0, "Tag indexing must stay fast (< 25ms, got \(allTagsElapsedMs)ms)")

        let urgentEntry = try XCTUnwrap(allTagEntries.first { ($0["title"] as? String) == "Urgent" })
        XCTAssertEqual(urgentEntry["isTagMatch"] as? Bool, true)
        XCTAssertEqual(urgentEntry["tagBg"] as? Int, Int(urgentBg))
        XCTAssertEqual(urgentEntry["tagFg"] as? Int, Int(urgentFg))
        XCTAssertEqual(urgentEntry["targetCellPath"] as? [Int], [0, 0])
        XCTAssertEqual(urgentEntry["targetViewPath"] as? [Int], [0, 0], "Tagged cell with subgrid zooms into itself")

        let todoEntry = try XCTUnwrap(allTagEntries.first { ($0["title"] as? String) == "TODO" })
        XCTAssertEqual(todoEntry["isTagMatch"] as? Bool, true)
        XCTAssertEqual(todoEntry["tagBg"] as? Int, Int(todoBg))
        XCTAssertEqual(todoEntry["tagFg"] as? Int, Int(todoFg))
        XCTAssertEqual(todoEntry["targetCellPath"] as? [Int], [0, 1, 1])
        XCTAssertEqual(todoEntry["targetViewPath"] as? [Int], [0, 1], "Leaf tagged cell targets its enclosing parent view")
        XCTAssertEqual(todoEntry["isFolded"] as? Bool, true, "Tagged cell inside folded branch must report isFolded == true")

        let doneEntry = try XCTUnwrap(allTagEntries.first { ($0["title"] as? String) == "Done" })
        XCTAssertEqual(doneEntry["isTagMatch"] as? Bool, true)
        XCTAssertEqual(doneEntry["tagBg"] as? Int, Int(doneBg))
        XCTAssertEqual(doneEntry["tagFg"] as? Int, Int(doneFg))
        XCTAssertEqual(doneEntry["targetCellPath"] as? [Int], [1])
        XCTAssertEqual(doneEntry["targetViewPath"] as? [Int], [])

        // 2. `#todo` filters accurately (case-insensitive)
        let todoFiltered = try session.command("quickJumpEntries", args: ["query": "#todo"])
        let todoEntries = try XCTUnwrap(todoFiltered["entries"] as? [[String: Any]])
        XCTAssertEqual(todoEntries.count, 1)
        XCTAssertEqual(todoEntries.first?["title"] as? String, "TODO")
        XCTAssertEqual(todoEntries.first?["targetCellPath"] as? [Int], [0, 1, 1])

        // 3. Jump to folded leaf tagged cell [0, 1, 1]: unfolds ancestors WITHOUT dirtying doc & selects exact cell!
        let beforeJumpState = try session.inspect()
        XCTAssertEqual(beforeJumpState["dirty"] as? Bool, false)

        let leafTagJump = try session.command("jumpToOutlinePath", args: [
            "path": [0, 1],
            "targetCellPath": [0, 1, 1]
        ])
        XCTAssertEqual(leafTagJump["jumped"] as? Bool, true)
        XCTAssertEqual(leafTagJump["view"] as? [Int], [0, 1], "Must navigate to enclosing parent view [0, 1]")
        XCTAssertEqual(leafTagJump["dirty"] as? Bool, false, "Auto-unfolding folded ancestors on jump must NOT dirty the document")
        let leafSel = try XCTUnwrap(leafTagJump["selection"] as? [String: Any])
        XCTAssertEqual(leafSel["grid"] as? [Int], [0, 1])
        XCTAssertEqual(leafSel["x"] as? Int, 1, "Must select exact tagged leaf cell at col 1, row 0")
        XCTAssertEqual(leafSel["y"] as? Int, 0)

        // Verify folded ancestors [0] and [0, 1] are now unfolded
        let afterUnfold = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ""]))["entries"] as? [[String: Any]])
        XCTAssertEqual(afterUnfold.first { ($0["path"] as? [Int]) == [0] }?["isFolded"] as? Bool, false)
        XCTAssertEqual(afterUnfold.first { ($0["path"] as? [Int]) == [0, 1] }?["isFolded"] as? Bool, false)

        // 4. Jump to tagged subgrid cell [0, 0] ("Urgent") -> zooms right into [0, 0]!
        let subgridTagJump = try session.command("jumpToOutlinePath", args: [
            "path": [0, 0],
            "targetCellPath": [0, 0]
        ])
        XCTAssertEqual(subgridTagJump["jumped"] as? Bool, true)
        XCTAssertEqual(subgridTagJump["view"] as? [Int], [0, 0])
        XCTAssertEqual(subgridTagJump["dirty"] as? Bool, false)

        // 5. Recent Views boost & `isRecentView` metadata
        // Jump [0, 0] -> [2, 0] so viewHistoryBack = [[], [0, 1], [0, 0]] (most recent = [0, 0], then [0, 1], then [])
        let q4Jump = try session.command("jumpToOutlinePath", args: ["path": [2, 0]])
        XCTAssertEqual(q4Jump["jumped"] as? Bool, true)
        XCTAssertEqual(q4Jump["view"] as? [Int], [2, 0])

        let recentRes = try session.command("quickJumpEntries", args: ["query": ""])
        let recentEntries = try XCTUnwrap(recentRes["entries"] as? [[String: Any]])
        let recentPaths = recentEntries.compactMap { $0["path"] as? [Int] }
        // Index 0: L0 Overview ([]), Index 1: most recent subgrid [0, 0], Index 2: next recent subgrid [0, 1]
        XCTAssertEqual(recentPaths[0], [], "L0 Overview must stay at index 0")
        XCTAssertEqual(recentPaths[1], [0, 0], "Most recent subgrid [0, 0] must be boosted to index 1")
        XCTAssertEqual(recentPaths[2], [0, 1], "Second most recent subgrid [0, 1] must be boosted to index 2")
        XCTAssertEqual(recentEntries[0]["isRecentView"] as? Bool, true)
        XCTAssertEqual(recentEntries[1]["isRecentView"] as? Bool, true)
        XCTAssertEqual(recentEntries[2]["isRecentView"] as? Bool, true)
        let currentEntry = try XCTUnwrap(recentEntries.first { ($0["path"] as? [Int]) == [2, 0] })
        XCTAssertEqual(currentEntry["isCurrentView"] as? Bool, true)
        XCTAssertEqual(currentEntry["isRecentView"] as? Bool, false)

        // Navigate VIEWBACK -> [2, 0] moves into viewHistoryForward and must also receive `isRecentView == true`!
        _ = try session.command("runCommand", args: ["id": "VIEWBACK"])
        let afterBackEntries = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ""]))["entries"] as? [[String: Any]])
        let forwardEntry = try XCTUnwrap(afterBackEntries.first { ($0["path"] as? [Int]) == [2, 0] })
        XCTAssertEqual(forwardEntry["isRecentView"] as? Bool, true, "Forward view history entry must also carry isRecentView == true")

        // 6. Localization checks (en / zh_CN / zh_TW) for QuickJump v2 badges & hints
        let enDialog = try XCTUnwrap((try session.command("QUICKJUMP"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDialog["recentBadge"] as? String, "Recent")
        XCTAssertEqual(enDialog["tagBadge"] as? String, "Tag")
        XCTAssertEqual(enDialog["tagHint"] as? String, "Type #tag to filter tagged cells")
        XCTAssertEqual(enDialog["emptyTagsMessage"] as? String, "No matching tagged cells.")
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNDialog = try XCTUnwrap((try session.command("QUICKJUMP"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNDialog["recentBadge"] as? String, "最近")
        XCTAssertEqual(zhCNDialog["tagBadge"] as? String, "标签")
        XCTAssertEqual(zhCNDialog["tagHint"] as? String, "输入 #标签 可跳转到标签单元格")
        XCTAssertEqual(zhCNDialog["emptyTagsMessage"] as? String, "没有匹配的标签单元格。")
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWDialog = try XCTUnwrap((try session.command("QUICKJUMP"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWDialog["recentBadge"] as? String, "最近")
        XCTAssertEqual(zhTWDialog["tagBadge"] as? String, "標籤")
        XCTAssertEqual(zhTWDialog["tagHint"] as? String, "輸入 #標籤 可跳轉到標籤儲存格")
        XCTAssertEqual(zhTWDialog["emptyTagsMessage"] as? String, "沒有相符的標籤儲存格。")
        _ = try session.command("dismissDialog")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }

    // MARK: - 3. Plugin Diagnostics 1-Click Copy E2E

    func testPluginDiagnosticsCopyToClipboardAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave55-diag-copy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((initial["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")

        let pluginsDirPath = try XCTUnwrap(initial["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsDirPath, isDirectory: true)

        // Install a broken `.metal` transition plugin bundle
        let bundleDir = pluginsDir.appendingPathComponent("wave55-broken-metal", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "kind": "transition",
          "id": "wave55BrokenMetal",
          "displayName": "Wave 55 Broken Metal",
          "description": "Intentional MSL error for diagnostics copy test",
          "duration": 0.30,
          "basePreset": "spatialGather",
          "shaderFile": "broken_wave55.metal",
          "fragmentFunction": "ts_wave55_broken_fragment"
        }
        """
        let brokenMSL = """
        fragment float4 ts_wave55_broken_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]]
        ) {
            return nonexistent_wave55_symbol(in.viewPos)
        }
        """
        try Data(manifestJSON.utf8).write(to: bundleDir.appendingPathComponent("manifest.tsplugin.json"), options: .atomic)
        try Data(brokenMSL.utf8).write(to: bundleDir.appendingPathComponent("broken_wave55.metal"), options: .atomic)

        // Reload plugins -> verify diagnostics populated and spatialGather stays #1 default
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])
        let afterReload = try session.inspect()
        XCTAssertEqual(afterReload["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((afterReload["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")

        let diagnostics = (afterReload["pluginDiagnostics"] as? [String]) ?? []
        XCTAssertFalse(diagnostics.isEmpty, "Expected broken .metal diagnostic after RELOADPLUGINS")
        XCTAssertTrue(
            diagnostics.contains { $0.contains("wave55-broken-metal/broken_wave55.metal") && $0.contains("Metal shader compile error") },
            "Expected Metal shader compile diagnostic, got: \(diagnostics)"
        )

        // Verify Plugin Manager dialog exposes localized "Copy Diagnostics" labels in en / zh_CN / zh_TW
        _ = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enPM = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        XCTAssertEqual(enPM["copyDiagnosticsLabel"] as? String, "Copy Diagnostics")
        XCTAssertEqual(enPM["copyDiagnosticsHint"] as? String, "Copy all plugin diagnostics to the clipboard")

        // Copy diagnostics in English -> clipboard + status check
        let copiedEN = try session.command("copyPluginDiagnostics")
        let expectedReport = diagnostics.joined(separator: "\n")
        XCTAssertEqual(copiedEN["copiedText"] as? String, expectedReport)
        XCTAssertEqual(copiedEN["copiedCount"] as? Int, diagnostics.count)
        XCTAssertEqual(copiedEN["pasteboardText"] as? String, expectedReport)
        XCTAssertEqual(copiedEN["statusMessage"] as? String, "Plugin diagnostics copied to clipboard.")
        XCTAssertEqual(copiedEN["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // Verify zh_CN localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNPM = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNPM["copyDiagnosticsLabel"] as? String, "复制诊断信息")
        let copiedZHCN = try session.command("copyPluginDiagnostics")
        XCTAssertEqual(copiedZHCN["statusMessage"] as? String, "已将插件诊断信息复制到剪贴板。")
        XCTAssertEqual(copiedZHCN["pasteboardText"] as? String, expectedReport)

        // Verify zh_TW localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWPM = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWPM["copyDiagnosticsLabel"] as? String, "複製診斷資訊")
        let copiedZHTW = try session.command("copyPluginDiagnostics")
        XCTAssertEqual(copiedZHTW["statusMessage"] as? String, "已將外掛診斷資訊複製到剪貼簿。")
        XCTAssertEqual(copiedZHTW["pasteboardText"] as? String, expectedReport)

        _ = try session.command("dismissDialog")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }
}
