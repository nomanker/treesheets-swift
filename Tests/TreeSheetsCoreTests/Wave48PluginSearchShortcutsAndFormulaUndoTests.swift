import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 48 Core & Headless E2E tests covering:
/// 1. Custom keyboard shortcuts for Transition (`transition:<id>`) and Theme (`theme:<id>`) plugins via
///    `CUSTKEY` / `setCustomShortcut`: localized titles (`en` / `zh_CN` / `zh_TW`), `View > Hierarchy Transition`
///    & `Plugins…` Manager badge exposure, `R100` unique rebinding, and live keystroke dispatch switching
///    active transition and color theme.
/// 2. Original C++ `BeginFormulaEdit` / `EndFormulaEdit` (`upstream/src/document.h:4098-4155`) zero-dirty /
///    zero-undo cancel & unchanged-commit invariants, `=SUM(...)` conversion ↔ `CT_DATA` reversion, and
///    single-step Undo/Redo recalculation across dependent formulas.
final class Wave48PluginSearchShortcutsAndFormulaUndoTests: XCTestCase {

    // MARK: - Headless App Session Helper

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

            if responseBytes.isEmpty {
                throw NSError(domain: "AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
            }
            return obj
        }

        func requestRaw(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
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
            return try sendRaw(dict)
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try requestRaw(cmd: cmd, extra: extra)
            if (reply["ok"] as? Bool) != true {
                let msg = (reply["error"] as? String) ?? "Unknown error"
                throw NSError(domain: "AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
            }
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func getMenus() throws -> [[String: Any]] {
            let result = try command("getMenus")
            return (result["menus"] as? [[String: Any]]) ?? []
        }

        func stop() {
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
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave48PluginSearchShortcutsAndFormulaUndoTests.self).bundleURL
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

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        try proc.run()

        let deadline = Date().addingTimeInterval(10.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave48Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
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
            throw NSError(domain: "Wave48Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok)
    }

    private func findMenu(titled title: String, in menus: [[String: Any]]) -> [String: Any]? {
        menus.first { ($0["title"] as? String) == title }
    }

    private func findItem(id targetID: String, in items: [[String: Any]]) -> [String: Any]? {
        for item in items {
            if (item["id"] as? String) == targetID {
                return item
            }
            if let sub = item["items"] as? [[String: Any]], let found = findItem(id: targetID, in: sub) {
                return found
            }
        }
        return nil
    }

    // MARK: - 1. Custom Shortcuts for Transition & Theme Plugins (Headless E2E)

    func testCustomShortcutsForTransitionAndThemePluginsEndToEnd() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave48-shortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        let initialState = try session.command("getState")
        XCTAssertEqual(
            initialState["hierarchyTransitionPluginID"] as? String,
            "spatialGather",
            "SpatialGatherTransitionPlugin must remain the #1 default transition plugin"
        )

        // 1. Verify `CUSTKEY` dynamically exposes `transition:<id>` and `theme:<id>` across `en`, `zh_CN`, `zh_TW`
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let custEN = try session.command("CUSTKEY")
        let enCommands = try XCTUnwrap((custEN["activeDialog"] as? [String: Any])?["customizableCommands"] as? [[String: Any]])
        let depthEN = try XCTUnwrap(enCommands.first { ($0["id"] as? String) == "transition:spatialDepth" })
        let warmEN = try XCTUnwrap(enCommands.first { ($0["id"] as? String) == "theme:warmPaper" })
        XCTAssertEqual(depthEN["title"] as? String, "Transition: Spatial Depth")
        XCTAssertEqual(warmEN["title"] as? String, "Theme: Warm Paper")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let custCN = try session.command("CUSTKEY")
        let cnCommands = try XCTUnwrap((custCN["activeDialog"] as? [String: Any])?["customizableCommands"] as? [[String: Any]])
        let depthCN = try XCTUnwrap(cnCommands.first { ($0["id"] as? String) == "transition:spatialDepth" })
        let warmCN = try XCTUnwrap(cnCommands.first { ($0["id"] as? String) == "theme:warmPaper" })
        XCTAssertEqual(depthCN["title"] as? String, "层级动画：景深穿梭")
        XCTAssertEqual(warmCN["title"] as? String, "配色主题：暖纸阅读")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let custTW = try session.command("CUSTKEY")
        let twCommands = try XCTUnwrap((custTW["activeDialog"] as? [String: Any])?["customizableCommands"] as? [[String: Any]])
        let depthTW = try XCTUnwrap(twCommands.first { ($0["id"] as? String) == "transition:spatialDepth" })
        let warmTW = try XCTUnwrap(twCommands.first { ($0["id"] as? String) == "theme:warmPaper" })
        XCTAssertEqual(depthTW["title"] as? String, "層級動畫：景深穿梭")
        XCTAssertEqual(warmTW["title"] as? String, "配色主題：暖紙閱讀")

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("cancelCustomizeShortcuts")

        // 2. Bind `CTRL+ALT+U` -> `transition:spatialDepth` and `CTRL+ALT+W` -> `theme:warmPaper`
        let bindTransition = try session.command("setShortcut", args: [
            "id": "transition:spatialDepth",
            "shortcut": "CTRL+ALT+U"
        ])
        XCTAssertEqual(bindTransition["effectiveShortcut"] as? String, "CTRL+ALT+U")

        let bindTheme = try session.command("setShortcut", args: [
            "id": "theme:warmPaper",
            "shortcut": "CTRL+ALT+W"
        ])
        XCTAssertEqual(bindTheme["effectiveShortcut"] as? String, "CTRL+ALT+W")

        // 3. Verify `View > Hierarchy Transition` menu item exposes shortcut, display badge & keyEquivalent
        let menus = try session.getMenus()
        let viewMenu = try XCTUnwrap(findMenu(titled: "View", in: menus))
        let viewItems = (viewMenu["items"] as? [[String: Any]]) ?? []
        let depthMenuItem = try XCTUnwrap(findItem(id: "transition:spatialDepth", in: viewItems))
        XCTAssertEqual(depthMenuItem["shortcut"] as? String, "CTRL+ALT+U")
        XCTAssertEqual(depthMenuItem["shortcutDisplay"] as? String, "⌘⌥U")
        XCTAssertEqual(depthMenuItem["keyEquivalent"] as? String, "u")

        // 4. Verify `MANAGEPLUGINS` dialog payload exposes bound shortcuts on Transition & Theme rows
        let mgr = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let mgrDlg = try XCTUnwrap(mgr["activeDialog"] as? [String: Any])
        let mgrTransitions = try XCTUnwrap(mgrDlg["transitionPlugins"] as? [[String: Any]])
        let mgrDepthRow = try XCTUnwrap(mgrTransitions.first { ($0["id"] as? String) == "spatialDepth" })
        XCTAssertEqual(mgrDepthRow["shortcut"] as? String, "CTRL+ALT+U")
        XCTAssertEqual(mgrDepthRow["shortcutDisplay"] as? String, "⌘⌥U")

        let mgrThemes = try XCTUnwrap(mgrDlg["themePlugins"] as? [[String: Any]])
        let mgrWarmRow = try XCTUnwrap(mgrThemes.first { ($0["id"] as? String) == "warmPaper" })
        XCTAssertEqual(mgrWarmRow["shortcut"] as? String, "CTRL+ALT+W")
        XCTAssertEqual(mgrWarmRow["shortcutDisplay"] as? String, "⌘⌥W")
        _ = try session.command("cancelActiveDialog")

        // 5. Verify `ShortcutManager` resolution & live `localKeyMonitor` dispatch switching Transition & Theme!
        let checkTransKey = try session.command("testShortcutEngine", args: [
            "key": "¨",
            "keyCode": 32, // kVK_ANSI_U
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(checkTransKey["computedShortcut"] as? String, "CTRL+ALT+U")
        XCTAssertEqual(checkTransKey["resolvedCommand"] as? String, "transition:spatialDepth")

        let checkThemeKey = try session.command("testShortcutEngine", args: [
            "key": "∑",
            "keyCode": 13, // kVK_ANSI_W
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(checkThemeKey["computedShortcut"] as? String, "CTRL+ALT+W")
        XCTAssertEqual(checkThemeKey["resolvedCommand"] as? String, "theme:warmPaper")

        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        let afterTransKey = try session.command("sendCanvasKeyDown", args: [
            "characters": "¨",
            "charactersIgnoringModifiers": "u",
            "keyCode": 32,
            "cmd": true,
            "opt": true,
            "useLocalMonitor": true
        ])
        XCTAssertEqual(afterTransKey["hierarchyTransitionPluginID"] as? String, "spatialDepth")

        let afterThemeKey = try session.command("sendCanvasKeyDown", args: [
            "characters": "∑",
            "charactersIgnoringModifiers": "w",
            "keyCode": 13,
            "cmd": true,
            "opt": true,
            "useLocalMonitor": true
        ])
        XCTAssertEqual(afterThemeKey["activeThemePluginID"] as? String, "warmPaper")

        // 6. Verify `R100` unique rebinding: stealing `CTRL+B` from `BOLD` onto `theme:nordicSlate`
        //    and reassigning `CTRL+ALT+U` to `transition:radialIris`
        _ = try session.command("setShortcut", args: ["id": "theme:nordicSlate", "shortcut": "CTRL+B"])
        let checkStoleBold = try session.command("testShortcutEngine", args: [
            "key": "b",
            "keyCode": 11,
            "cmd": true
        ])
        XCTAssertEqual(checkStoleBold["resolvedCommand"] as? String, "theme:nordicSlate")
        let cmdsAfterSteal = try XCTUnwrap(checkStoleBold["customizableCommands"] as? [[String: Any]])
        let boldAfterSteal = try XCTUnwrap(cmdsAfterSteal.first { ($0["id"] as? String) == "BOLD" })
        XCTAssertEqual(boldAfterSteal["shortcut"] as? String, "", "R100: BOLD must lose CTRL+B when stolen by theme plugin")

        let afterCmdB = try session.command("sendCanvasKeyDown", args: [
            "characters": "b",
            "charactersIgnoringModifiers": "b",
            "keyCode": 11,
            "cmd": true,
            "useLocalMonitor": true
        ])
        XCTAssertEqual(afterCmdB["activeThemePluginID"] as? String, "nordicSlate")

        _ = try session.command("setShortcut", args: ["id": "transition:radialIris", "shortcut": "CTRL+ALT+U"])
        let checkReboundTrans = try session.command("testShortcutEngine", args: [
            "key": "¨",
            "keyCode": 32,
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(checkReboundTrans["resolvedCommand"] as? String, "transition:radialIris")
        let cmdsAfterTransRebind = try XCTUnwrap(checkReboundTrans["customizableCommands"] as? [[String: Any]])
        let depthAfterRebind = try XCTUnwrap(cmdsAfterTransRebind.first { ($0["id"] as? String) == "transition:spatialDepth" })
        XCTAssertEqual(depthAfterRebind["shortcut"] as? String, "", "R100: spatialDepth must lose CTRL+ALT+U when reassigned to radialIris")
    }

    // MARK: - 2. Original C++ `BeginFormulaEdit` / `EndFormulaEdit` Zero-Dirty & Zero-Undo Invariants

    private func makeFormulaDependencyDocument() throws -> (doc: SheetDocument, subtotalCellPath: CellPath, dependentPath: CellPath) {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)

        // [0] "Items" with subgrid [10, 20] -> SUM(Items) = 30
        sheet.root.grid?.cells[0].text = "Items"
        sheet.root.grid?.cells[0].grid = try Grid(cols: 1, rows: 2, cells: [
            Cell(text: "10"),
            Cell(text: "20")
        ])

        // [1] "Subtotal" with subgrid [0] = "=SUM(Items)" (CT_FORMULA = 6) -> 30
        sheet.root.grid?.cells[1].text = "Subtotal"
        var formulaCell = Cell(text: "=SUM(Items)")
        formulaCell.type = 6
        sheet.root.grid?.cells[1].grid = try Grid(cols: 1, rows: 1, cells: [formulaCell])

        // [2] Dependent formula "=Subtotal*2" (CT_FORMULA = 6) -> 60
        sheet.root.grid?.cells[2].text = "=Subtotal*2"
        sheet.root.grid?.cells[2].type = 6

        let subtotalCellPath: CellPath = [1, 0]
        let dependentPath: CellPath = [2]
        sheet.selection = GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1)
        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion)
        return (doc, subtotalCellPath, dependentPath)
    }

    func testCppBeginFormulaEditZeroDirtyZeroUndoOnEscAndUnchangedEnter() throws {
        let (doc, formulaPath, depPath) = try makeFormulaDependencyDocument()
        let initialRevision = doc.revision

        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.doc.cell(at: formulaPath)?.type, 6)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60")

        // 1. Enter inline edit (`BeginFormulaEdit`) -> displays raw `=SUM(Items)` with zero dirty & zero undo
        doc.begin(.all)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.changed, false)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "=SUM(Items)")
        XCTAssertFalse(doc.dirty, "Entering inline edit on CT_FORMULA must NOT mark document dirty")
        XCTAssertFalse(doc.canUndo, "Entering inline edit on CT_FORMULA must NOT push an undo step")
        XCTAssertEqual(doc.revision, initialRevision)

        // Exit via `Esc` (`CANCELEDIT` -> `finish(cancel: true)`) without editing -> still clean, zero undo, shows result again
        try TreeSheetsEditCommands.execute("CANCELEDIT", on: doc)
        XCTAssertNil(doc.editing)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.revision, initialRevision)
        XCTAssertEqual(doc.doc.cell(at: formulaPath)?.type, 6)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60")

        // 2. Enter inline edit (`F2` / `begin(.end)`) and commit unchanged via `Enter` (`finish(cancel: false)`)
        doc.begin(.end)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "=SUM(Items)")
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)

        doc.finish(cancel: false)
        XCTAssertNil(doc.editing)
        XCTAssertFalse(doc.dirty, "Unchanged Enter commit on CT_FORMULA must NOT mark document dirty")
        XCTAssertFalse(doc.canUndo, "Unchanged Enter commit on CT_FORMULA must NOT push an undo step")
        XCTAssertEqual(doc.revision, initialRevision)
        XCTAssertEqual(doc.doc.cell(at: formulaPath)?.type, 6)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "30")

        // 3. Enter inline edit via `ENTERCELL`, make NO edits, press `ENTERCELL` again to exit -> zero dirty / zero undo
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("ENTERCELL", on: doc)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "=SUM(Items)")
        XCTAssertFalse(doc.dirty)
        try TreeSheetsEditCommands.execute("ENTERCELL", on: doc)
        XCTAssertNil(doc.editing)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "30")

        // 4. Edit a formula cell (`=SUM(Items)` -> `oops`) then cancel via `Esc` -> restores clean CT_FORMULA
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.all)
        doc.edit("oops")
        XCTAssertTrue(doc.dirty)
        doc.finish(cancel: true)
        XCTAssertNil(doc.editing)
        XCTAssertFalse(doc.dirty, "Cancelling a formula edit with Esc must restore clean state")
        XCTAssertFalse(doc.canUndo)
        XCTAssertEqual(doc.doc.cell(at: formulaPath)?.type, 6)
        XCTAssertEqual(doc.doc.cell(at: formulaPath)?.text, "=SUM(Items)")
        XCTAssertEqual(doc.cellDisplayText(at: formulaPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60")
    }

    // MARK: - 3. Formula Conversion ↔ Reversion & Dependent Formula Undo/Redo Recalculation

    func testCppEndFormulaEditConversionReversionAndDependentUndoRedo() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        sheet.root.grid?.cells[0].text = "Items"
        sheet.root.grid?.cells[0].grid = try Grid(cols: 1, rows: 2, cells: [
            Cell(text: "10"),
            Cell(text: "20")
        ])
        sheet.root.grid?.cells[1].text = "Subtotal"
        sheet.root.grid?.cells[1].grid = try Grid(cols: 1, rows: 1, cells: [
            Cell(text: "5") // CT_DATA (type = 0)
        ])
        sheet.root.grid?.cells[2].text = "=Subtotal*2"
        sheet.root.grid?.cells[2].type = 6

        let cellPath: CellPath = [1, 0]
        let depPath: CellPath = [2]
        sheet.selection = GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1)
        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion)

        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0)
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "5")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "10")

        // 1. Edit plain CT_DATA cell from grid mode to start with "=" (`=SUM(Items)`) and commit -> CT_FORMULA (6)
        doc.typeText("=SUM(Items)")
        doc.finish()
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6, "Plain cell edited to '=SUM(Items)' must convert to CT_FORMULA (6)")
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "=SUM(Items)")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60", "Dependent formula must recalculate immediately on commit")

        // Single-step Undo restores CT_DATA (0), text "5", and dependent formula "10"
        XCTAssertTrue(doc.undo())
        XCTAssertNil(doc.editing)
        XCTAssertFalse(doc.dirty)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "5")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "5")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "10", "Undo must restore dependent formula result")

        // Single-step Redo restores CT_FORMULA (6), text "=SUM(Items)", and dependent formula "60"
        XCTAssertTrue(doc.redo())
        XCTAssertNil(doc.editing)
        XCTAssertTrue(doc.dirty)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "=SUM(Items)")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60", "Redo must restore CT_FORMULA and dependent recalculation")

        // 2. Edit CT_FORMULA cell to remove leading "=" via inline Delete key -> reverts cleanly to CT_DATA (0)
        doc.begin(.start)
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "=SUM(Items)")
        doc.eraseText(before: false, word: false) // removes leading "="
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "SUM(Items)")
        doc.finish()
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0, "Removing leading '=' must revert CT_FORMULA back to CT_DATA (0)")
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "SUM(Items)")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "SUM(Items)")
        XCTAssertNotEqual(doc.cellDisplayText(at: depPath), "60", "Dependent formula must reflect reverted non-numeric cell")

        // Single-step Undo restores CT_FORMULA (6) + "=SUM(Items)"; exiting inline caret restores "30" & "60" with zero extra undo
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6, "Single-step Undo must restore CT_FORMULA (6)")
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "=SUM(Items)")
        let revAfterUndo = doc.revision
        doc.finish(cancel: true) // Esc exits restored caret cleanly without popping another undo
        XCTAssertEqual(doc.revision, revAfterUndo)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6)
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "30")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "60", "Dependent formula must recalculate back to 60 after Undo")

        // Single-step Redo reverts back to CT_DATA (0) + "SUM(Items)"
        XCTAssertTrue(doc.redo())
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "SUM(Items)")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "SUM(Items)")

        // 3. Mid-edit Undo -> Redo -> Commit (`Enter`) commits `=SUM(Items)+10` cleanly as CT_FORMULA (6)
        //    and recalculates dependent formula to 80; while mid-edit Undo -> Redo -> Esc reverts the active edit step
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.all)
        doc.edit("=SUM(Items)+10")
        XCTAssertTrue(doc.undo()) // commits type=6 into futureSnap, restores "SUM(Items)"
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0)
        XCTAssertTrue(doc.redo()) // restores "=SUM(Items)+10" (type=6)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "=SUM(Items)+10")
        doc.finish(cancel: false) // Enter commits the redone formula cleanly
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "=SUM(Items)+10")
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "40")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "80")

        // Undo from committed state restores "SUM(Items)" (0), Redo restores "=SUM(Items)+10" (6) -> "40" & "80"
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 0)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.text, "SUM(Items)")
        XCTAssertTrue(doc.redo())
        XCTAssertNil(doc.editing)
        XCTAssertEqual(doc.doc.cell(at: cellPath)?.type, 6)
        XCTAssertEqual(doc.cellDisplayText(at: cellPath), "40")
        XCTAssertEqual(doc.cellDisplayText(at: depPath), "80")
    }
}
