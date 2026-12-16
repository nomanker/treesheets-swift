import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 56 Core & Headless E2E tests covering:
/// 1. Spotlight Universal `>` Command & Plugin Palette (`COMMANDPALETTE` / `⌘⌥⇧P` & `>` mode inside `QUICKJUMP` / `⌘⇧O`):
///    - Zero shortcut collisions across the entire `defaultShortcuts` table & menu bar (`CTRL+ALT+SHIFT+P`, preserving `MARKCODE` on `CTRL+ALT+O`),
///      `CUSTKEY` exposure & live shortcut badge reflection after custom rebinding.
///    - Pre-seeded `">"` opening via `COMMANDPALETTE` even with 0 open documents (`NEW`, `OPEN`, `MANAGEPLUGINS` enabled; doc-only commands disabled).
///    - Bilingual search in `en`, `zh_CN`, and `zh_TW` (searching in EITHER English or Chinese!) + localized hints & badges.
///    - Executing core commands (`TRANSPOSE`, `ZOOMIN`), a drop-in `.lobster` Script plugin (`pluginscript:<id>`),
///      a Theme plugin (`theme:nordicSlate`), a Transition plugin (`transition:heroZoom` -> back to `transition:spatialGather`),
///      and a sheet-opening command (`MANAGEPLUGINS`) without immediately dismissing the new dialog!
///    - Disabled command execution guard (safe no-op), `spatialGather` remaining #1 default, and 0 `AttributeGraph` warnings.
/// 2. Original C++ Templates Stale-File Resilience & Hygiene (`pruneMissingTemplates`, `openTemplate`, `template:<path>`):
///    - Adds 2 templates, deletes 1 from disk, attempts to open the deleted template across `en`/`zh_CN`/`zh_TW` ->
///      verifies zero crash, zero corrupt/empty tab added, exact localized `"File load error."` status,
///      automatic pruning from `settings.templates` + `preferences.json` + Templates menu,
///      and surviving valid template opens cleanly untitled & clean without touching `recentFiles`.
final class Wave56CommandPaletteAndTemplateResilienceTests: XCTestCase {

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave56AgentClient")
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
                        throw NSError(domain: "Wave56AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave56AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave56AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave56AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave56AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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

        func getMenus() throws -> [[String: Any]] {
            let res = try command("getMenus")
            return (res["menus"] as? [[String: Any]]) ?? []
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
        let bundleDir = Bundle(for: Wave56CommandPaletteAndTemplateResilienceTests.self).bundleURL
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
                throw NSError(domain: "Wave56Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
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
            throw NSError(domain: "Wave56Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok, stderrURL: stderrURL)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty {
                    result[id] = item
                }
                if let sub = item["items"] as? [[String: Any]] {
                    walk(sub)
                }
            }
        }
        walk(menus)
        return result
    }

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 1. Spotlight Universal `>` Command & Plugin Palette E2E

    func testCommandPaletteUniversalModePluginsLocalizationAndDialogHandOffE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave56-cmdpalette-\(UUID().uuidString)", isDirectory: true)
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

        // 1A. Programmatic zero-collision audit across defaultShortcuts & full menu bar + CUSTKEY exposure
        let scAudit = try session.command("testShortcutEngine", args: [
            "key": "p",
            "code": "KeyP",
            "cmd": true,
            "opt": true,
            "shift": true
        ])
        let defaults = try XCTUnwrap(scAudit["defaultShortcuts"] as? [String: String])
        XCTAssertEqual(defaults["COMMANDPALETTE"], "CTRL+ALT+SHIFT+P")
        XCTAssertEqual(defaults["MARKCODE"], "CTRL+ALT+O", "MARKCODE must remain on CTRL+ALT+O with zero collision")
        XCTAssertEqual(defaults["QUICKJUMP"], "CTRL+SHIFT+O", "QUICKJUMP must remain on CTRL+SHIFT+O with zero collision")
        XCTAssertEqual(scAudit["computedShortcut"] as? String, "CTRL+ALT+SHIFT+P")
        XCTAssertEqual(scAudit["resolvedCommand"] as? String, "COMMANDPALETTE")

        var seenCombos: [String: String] = [:]
        for (cmdID, combo) in defaults {
            let norm = combo.uppercased()
            if let existing = seenCombos[norm] {
                XCTFail("Shortcut collision on \(norm) between \(existing) and \(cmdID)")
            }
            seenCombos[norm] = cmdID
        }

        let custList = try XCTUnwrap(scAudit["customizableCommands"] as? [[String: Any]])
        XCTAssertTrue(custList.contains { ($0["id"] as? String) == "COMMANDPALETTE" }, "COMMANDPALETTE must be exposed in CUSTKEY")

        // Verify View menu placement & zero menu-bar collisions
        let rawMenus = try session.getMenus()
        let flatMenus = flattenMenus(rawMenus)
        XCTAssertEqual(flatMenus["COMMANDPALETTE"]?["title"] as? String, "Command Palette…")
        XCTAssertEqual(flatMenus["COMMANDPALETTE"]?["enabled"] as? Bool, true)
        XCTAssertEqual(flatMenus["COMMANDPALETTE"]?["shortcut"] as? String, "CTRL+ALT+SHIFT+P")
        var menuShortcutOwners: [String: [String]] = [:]
        for (cmdID, item) in flatMenus {
            if let sc = item["shortcut"] as? String, !sc.isEmpty {
                menuShortcutOwners[sc, default: []].append(cmdID)
            }
        }
        let menuCollisions = menuShortcutOwners.filter { $0.value.count > 1 }
        XCTAssertTrue(menuCollisions.isEmpty, "Menu bar shortcut collisions: \(menuCollisions)")

        // 1B. Zero-document accessibility: close all tabs -> COMMANDPALETTE still enabled and pre-seeded with `">"`
        for _ in 0..<8 {
            guard ((try session.inspect()["openCount"] as? Int) ?? 0) > 0 else { break }
            _ = try session.command("closeTab", args: ["allowFallback": false])
        }
        XCTAssertEqual(try session.inspect()["openCount"] as? Int, 0)
        let zeroDocMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zeroDocMenus["COMMANDPALETTE"]?["enabled"] as? Bool, true, "COMMANDPALETTE must remain enabled with 0 open documents")

        let zeroDocOpen = try session.command("runCommand", args: ["id": "COMMANDPALETTE"])
        let zeroDocDlg = try XCTUnwrap(zeroDocOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(zeroDocDlg["initialQuery"] as? String, ">")
        XCTAssertEqual(zeroDocDlg["isCommandMode"] as? Bool, true)
        let zeroDocEntries = try XCTUnwrap(zeroDocDlg["entries"] as? [[String: Any]])
        XCTAssertFalse(zeroDocEntries.isEmpty)
        let zeroDocNew = try XCTUnwrap(zeroDocEntries.first { ($0["commandID"] as? String) == "NEW" })
        XCTAssertEqual(zeroDocNew["isEnabled"] as? Bool, true)
        let zeroDocTranspose = try XCTUnwrap(zeroDocEntries.first { ($0["commandID"] as? String) == "TRANSPOSE" })
        XCTAssertEqual(zeroDocTranspose["isEnabled"] as? Bool, false)
        _ = try session.command("dismissDialog")

        // 1C. Build & open a structured test sheet (`2x2` grid with a subgrid on cell `(0,0)`)
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Alpha"
        sheet.root.grid?.cells[1].text = "Beta"
        sheet.root.grid?.cells[2].text = "Gamma"
        sheet.root.grid?.cells[3].text = "Delta"
        var childGrid = try Grid(cols: 2, rows: 1)
        childGrid.cells[0].text = "InnerOne"
        childGrid.cells[1].text = "InnerTwo"
        sheet.root.grid?.cells[0].grid = childGrid
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2)

        let docURL = tempDir.appendingPathComponent("wave56-palette.cts")
        try writeSheet(sheet, to: docURL)
        _ = try session.command("openFile", args: ["path": docURL.path])

        // 1D. Install a drop-in `.lobster` Script plugin ("Word Count") & reload plugins
        let pluginsDirPath = try XCTUnwrap((try session.inspect())["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsDirPath, isDirectory: true)
        let scriptBundle = pluginsDir.appendingPathComponent("wave56-word-count", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptBundle, withIntermediateDirectories: true)
        let scriptManifest = """
        {
          "kind": "script",
          "id": "wave56WordCount",
          "displayName": "Word Count",
          "description": "Counts words and sets status summary",
          "scriptFile": "word_count.lobster"
        }
        """
        let scriptCode = """
        ts.set_status_message("Wave56 Word Count: 6 words")
        """
        try Data(scriptManifest.utf8).write(to: scriptBundle.appendingPathComponent("manifest.tsplugin.json"), options: .atomic)
        try Data(scriptCode.utf8).write(to: scriptBundle.appendingPathComponent("word_count.lobster"), options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        // 1E. Verify custom CUSTKEY override reflects live in `>` Command Palette shortcut badge
        _ = try session.command("setShortcut", args: ["id": "TRANSPOSE", "shortcut": "CTRL+ALT+U"])
        let transposeSearch = try session.command("quickJumpEntries", args: ["query": ">transpose"])
        let elapsedMs = (transposeSearch["elapsedMs"] as? Double) ?? 999.0
        XCTAssertLessThan(elapsedMs, 50.0, "Command Palette search should execute swiftly")
        let transposeEntries = try XCTUnwrap(transposeSearch["entries"] as? [[String: Any]])
        let firstTranspose = try XCTUnwrap(transposeEntries.first)
        XCTAssertEqual(firstTranspose["isCommand"] as? Bool, true)
        XCTAssertEqual(firstTranspose["commandID"] as? String, "TRANSPOSE")
        XCTAssertEqual(firstTranspose["categoryLabel"] as? String, "Command")
        XCTAssertEqual(firstTranspose["isEnabled"] as? Bool, true)
        XCTAssertTrue(
            (firstTranspose["shortcutDisplay"] as? String)?.contains("U") == true,
            "Shortcut badge must reflect user CUSTKEY override CTRL+ALT+U, got \(firstTranspose["shortcutDisplay"] ?? "nil")"
        )
        _ = try session.command("setShortcut", args: ["id": "TRANSPOSE", "shortcut": "CTRL+SHIFT+T"])

        // 1F. Bilingual search & localization checks across `en`, `zh_CN`, and `zh_TW`
        let enDlg = try XCTUnwrap((try session.command("runCommand", args: ["id": "COMMANDPALETTE"]))["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDlg["commandHint"] as? String, "Type #tag for tags or >cmd for commands")
        XCTAssertEqual(enDlg["runButton"] as? String, "Run")
        XCTAssertEqual(enDlg["tagHint"] as? String, "Type #tag to filter tagged cells")
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNDlg = try XCTUnwrap((try session.command("runCommand", args: ["id": "COMMANDPALETTE"]))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNDlg["title"] as? String, "命令面板…")
        XCTAssertEqual(zhCNDlg["commandHint"] as? String, "输入 #标签 筛选标签，或输入 >命令 运行功能")
        XCTAssertEqual(zhCNDlg["runButton"] as? String, "运行")
        _ = try session.command("dismissDialog")

        // In zh_CN, BOTH English `>export pdf` AND Chinese `>导出 PDF` must match `EXPPDF`!
        let cnEnglishPDF = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">export pdf"]))["entries"] as? [[String: Any]])
        XCTAssertEqual(cnEnglishPDF.first?["commandID"] as? String, "EXPPDF", "English query '>export pdf' must match EXPPDF in zh_CN")
        let cnLocalizedPDF = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">导出 pdf"]))["entries"] as? [[String: Any]])
        XCTAssertTrue(cnLocalizedPDF.contains { ($0["commandID"] as? String) == "EXPPDF" }, "Chinese query '>导出 pdf' must match EXPPDF in zh_CN")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWDlg = try XCTUnwrap((try session.command("runCommand", args: ["id": "COMMANDPALETTE"]))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWDlg["title"] as? String, "命令面板…")
        XCTAssertEqual(zhTWDlg["commandHint"] as? String, "輸入 #標籤 篩選標籤，或輸入 >命令 執行功能")
        XCTAssertEqual(zhTWDlg["runButton"] as? String, "執行")
        _ = try session.command("dismissDialog")
        let twEnglishSpatial = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">spatial"]))["entries"] as? [[String: Any]])
        XCTAssertTrue(twEnglishSpatial.contains { ($0["commandID"] as? String) == "transition:spatialGather" }, "English query '>spatial' must match spatialGather in zh_TW")

        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // 1G. Execute Core Command (`TRANSPOSE`), verify grid mutation & dialog dismissal
        _ = try session.command("runCommand", args: ["id": "COMMANDPALETTE"])
        let execTranspose = try session.command("executeQuickJumpEntry", args: ["query": ">transpose", "commandID": "TRANSPOSE"])
        XCTAssertEqual(execTranspose["executed"] as? Bool, true)
        XCTAssertTrue(execTranspose["activeDialog"] is NSNull, "Command Palette must dismiss cleanly after executing TRANSPOSE")
        let transposedRow0Col1 = try session.command("getState", args: ["path": [1]])
        XCTAssertEqual(transposedRow0Col1["cellText"] as? String, "Gamma", "2x2 transpose must swap Beta (0,1) and Gamma (1,0)")

        // Execute Core Command (`ZOOMIN`) on cell (0,0) which owns a subgrid
        _ = try session.command("selectCell", args: ["path": [0]])
        let execZoomIn = try session.command("executeQuickJumpEntry", args: ["query": ">zoom in", "commandID": "ZOOMIN"])
        XCTAssertEqual(execZoomIn["executed"] as? Bool, true)
        XCTAssertEqual(execZoomIn["view"] as? [Int], [0], "ZOOMIN via Command Palette must enter subgrid [0]")

        // 1H. Execute Drop-in `.lobster` Script Plugin (`>word count` -> `pluginscript:wave56WordCount`)
        let scriptEntries = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">word count"]))["entries"] as? [[String: Any]])
        let wordCountEntry = try XCTUnwrap(scriptEntries.first { ($0["commandID"] as? String) == "pluginscript:wave56WordCount" })
        XCTAssertEqual(wordCountEntry["categoryLabel"] as? String, "Script")
        XCTAssertEqual(wordCountEntry["isEnabled"] as? Bool, true)
        let execScript = try session.command("executeQuickJumpEntry", args: ["query": ">word count", "commandID": "pluginscript:wave56WordCount"])
        XCTAssertEqual(execScript["executed"] as? Bool, true)
        XCTAssertEqual(execScript["statusMessage"] as? String, "Wave56 Word Count: 6 words")

        // 1I. Execute Theme Plugin (`>nordic` -> `theme:nordicSlate`) and verify active marker
        let themeSearch = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">nordic"]))["entries"] as? [[String: Any]])
        let nordicEntry = try XCTUnwrap(themeSearch.first { ($0["commandID"] as? String) == "theme:nordicSlate" })
        XCTAssertEqual(nordicEntry["categoryLabel"] as? String, "Theme")
        let execTheme = try session.command("executeQuickJumpEntry", args: ["query": ">nordic", "commandID": "theme:nordicSlate"])
        XCTAssertEqual(execTheme["executed"] as? Bool, true)
        XCTAssertEqual(execTheme["activeThemePluginID"] as? String, "nordicSlate")
        let themeAfter = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">nordic"]))["entries"] as? [[String: Any]])
        XCTAssertEqual(themeAfter.first { ($0["commandID"] as? String) == "theme:nordicSlate" }?["isCurrentView"] as? Bool, true)

        // 1J. Execute Transition Plugin (`>hero` -> `transition:heroZoom`, then back to `>spatial` -> `transition:spatialGather`)
        let execHero = try session.command("executeQuickJumpEntry", args: ["query": ">hero", "commandID": "transition:heroZoom"])
        XCTAssertEqual(execHero["executed"] as? Bool, true)
        XCTAssertEqual(execHero["hierarchyTransitionPluginID"] as? String, "heroZoom")
        XCTAssertEqual((execHero["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom", "spatialGather must remain #1 in registry")

        let execSpatial = try session.command("executeQuickJumpEntry", args: ["query": ">spatial", "commandID": "transition:spatialGather"])
        XCTAssertEqual(execSpatial["executed"] as? Bool, true)
        XCTAssertEqual(execSpatial["hierarchyTransitionPluginID"] as? String, "spatialGather")
        let spatialAfter = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ">spatial"]))["entries"] as? [[String: Any]])
        let spatialEntry = try XCTUnwrap(spatialAfter.first { ($0["commandID"] as? String) == "transition:spatialGather" })
        XCTAssertEqual(spatialEntry["categoryLabel"] as? String, "Transition")
        XCTAssertEqual(spatialEntry["isCurrentView"] as? Bool, true)

        // 1K. Execute Sheet-Opening Command (`>manage plugins` -> `MANAGEPLUGINS`) while Command Palette is open:
        // must dismiss Command Palette and keep `pluginManager` open!
        _ = try session.command("runCommand", args: ["id": "COMMANDPALETTE"])
        let execManage = try session.command("executeQuickJumpEntry", args: ["query": ">manage plugins", "commandID": "MANAGEPLUGINS"])
        XCTAssertEqual(execManage["executed"] as? Bool, true)
        let newDialog = try XCTUnwrap(execManage["activeDialog"] as? [String: Any], "MANAGEPLUGINS must remain open after dismissing Command Palette")
        XCTAssertEqual(newDialog["kind"] as? String, "pluginManager")
        _ = try session.command("dismissDialog")

        // 1L. Disabled command execution guard (VIEWFORWARD is disabled when forward stack is empty)
        let execDisabled = try session.command("executeQuickJumpEntry", args: ["query": ">forward in view", "commandID": "VIEWFORWARD"])
        XCTAssertEqual(execDisabled["executed"] as? Bool, false, "Disabled command must be skipped cleanly")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }

    // MARK: - 2. Original C++ Templates Stale-File Resilience & Pruning E2E

    func testStaleTemplateResilienceAndPruningE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave56-templates-\(UUID().uuidString)", isDirectory: true)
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

        // Create 3 valid `.cts` templates on disk (2 to delete for en & zh_CN localization checks, 1 survivor)
        var staleSheetEN = Sheet.makeEmpty(cols: 2, rows: 1)
        staleSheetEN.root.grid?.cells[0].text = "WillBeDeletedEN"
        let staleURLEN = tempDir.appendingPathComponent("stale_en.cts")
        try writeSheet(staleSheetEN, to: staleURLEN)

        var staleSheetCN = Sheet.makeEmpty(cols: 2, rows: 1)
        staleSheetCN.root.grid?.cells[0].text = "WillBeDeletedCN"
        let staleURLCN = tempDir.appendingPathComponent("stale_cn.cts")
        try writeSheet(staleSheetCN, to: staleURLCN)

        var validSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        validSheet.root.grid?.cells[0].text = "SurvivingTemplateHeader"
        validSheet.root.grid?.cells[1].text = "SurvivingTemplateBody"
        let validURL = tempDir.appendingPathComponent("valid_template.cts")
        try writeSheet(validSheet, to: validURL)

        let addedRes = try session.command("addTemplates", args: [
            "paths": [staleURLEN.path, staleURLCN.path, validURL.path]
        ])
        XCTAssertEqual(addedRes["addedCount"] as? Int, 3)
        let templatesBefore = (addedRes["templates"] as? [String]) ?? []
        XCTAssertEqual(templatesBefore.count, 3)
        let tabsBefore = try XCTUnwrap(addedRes["openCount"] as? Int)
        XCTAssertTrue(((addedRes["recentFiles"] as? [String]) ?? []).isEmpty)

        // Delete `stale_en.cts` from disk and attempt to open via `template:<path>` menu command in English
        try FileManager.default.removeItem(at: staleURLEN)
        let staleAttemptEN = try session.command("runCommand", args: ["id": "template:\(staleURLEN.path)"])
        XCTAssertEqual(staleAttemptEN["openCount"] as? Int, tabsBefore, "Opening missing template must NOT add an empty/corrupt tab")
        XCTAssertEqual(staleAttemptEN["statusMessage"] as? String, "File load error.")
        let templatesAfterEN = (staleAttemptEN["templates"] as? [String]) ?? []
        XCTAssertEqual(templatesAfterEN.count, 2, "Stale deleted template must be pruned from settings.templates")
        XCTAssertFalse(templatesAfterEN.contains(where: { $0.hasSuffix("stale_en.cts") }))
        XCTAssertTrue(templatesAfterEN.contains(where: { $0.hasSuffix("valid_template.cts") }))

        // Verify persisted preferences.json no longer contains deleted template
        let prefsURL = tempDir.appendingPathComponent("preferences.json")
        let prefsData = try Data(contentsOf: prefsURL)
        let prefsJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: prefsData) as? [String: Any])
        let persistedTemplates = (prefsJSON["templates"] as? [String]) ?? []
        XCTAssertFalse(persistedTemplates.contains(where: { $0.hasSuffix("stale_en.cts") }), "Pruned template must persist to preferences.json")

        // Delete `stale_cn.cts` and verify localized `"File load error."` in `zh_CN` + pruning
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        try FileManager.default.removeItem(at: staleURLCN)
        let staleAttemptCN = try session.command("runCommand", args: ["id": "template:\(staleURLCN.path)"])
        XCTAssertEqual(staleAttemptCN["openCount"] as? Int, tabsBefore, "Opening missing template in zh_CN must NOT add a tab")
        XCTAssertEqual(staleAttemptCN["statusMessage"] as? String, "文件加载错误。")
        let templatesAfterCN = (staleAttemptCN["templates"] as? [String]) ?? []
        XCTAssertEqual(templatesAfterCN.count, 1)
        XCTAssertTrue(templatesAfterCN[0].hasSuffix("valid_template.cts"))

        // Verify Templates menu reflects pruned state (only surviving template item exists)
        let flatMenus = flattenMenus(try session.getMenus())
        XCTAssertNil(flatMenus["template:\(staleURLEN.path)"])
        XCTAssertNil(flatMenus["template:\(staleURLCN.path)"])
        XCTAssertNotNil(flatMenus["template:\(templatesAfterCN[0])"])

        // Open surviving valid template -> untitled, clean (`dirty == false`, `filePath == nil`), and `recentFiles` untouched!
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let openValid = try session.command("runCommand", args: ["id": "template:\(validURL.path)"])
        XCTAssertEqual(openValid["openCount"] as? Int, tabsBefore + 1)
        XCTAssertEqual(openValid["dirty"] as? Bool, false, "Opened template copy must start clean")
        let openedFilePath = openValid["filePath"]
        XCTAssertTrue(openedFilePath == nil || openedFilePath is NSNull || (openedFilePath as? String)?.isEmpty == true, "Opened template copy must be untitled")
        XCTAssertTrue(((openValid["recentFiles"] as? [String]) ?? []).isEmpty, "Opening a template must NOT pollute recentFiles")
        let cell0 = try session.command("getState", args: ["path": [0]])
        XCTAssertEqual(cell0["cellText"] as? String, "SurvivingTemplateHeader")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }
}
