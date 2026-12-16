import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 49 Core & Headless E2E tests covering:
/// 1. Keyboard Sibling Subgrid Gliding (`PREVSIBLING` / `NEXTSIBLING`): cyclic traversal skipping leaf cells,
///    `View` menu placement & live enablement (disabled at root & with `< 2` sibling subgrids, enabled with `>= 2`),
///    zero-collision default shortcuts (`CTRL+ALT+[` / `CTRL+ALT+]`), `CUSTKEY` rebinding, and `zh_CN`/`zh_TW` localization.
/// 2. Original C++ `BORD0..BORD5` (`spacing = 1...6`, zero-undo when unchanged, single-step Undo/Redo, SVG parity, radio checkmarks).
/// 3. Original C++ `TEXTGRID` & `V_GS..H_LS` (`NoThin()`, recursive default vs Shift non-recursive, Undo/Redo,
///    multi-cell selection `isCommandChecked` & live menu tri-state checkmarks).
/// 4. `ROUND0..ROUND6` live menu radio checkmarks, SVG corner radius (`rx="0"` vs `rx="6"`), and persistence across restart.
final class Wave49SiblingGlidingBordRoundTextgridTests: XCTestCase {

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
        let bundleDir = Bundle(for: Wave49SiblingGlidingBordRoundTextgridTests.self).bundleURL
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
                throw NSError(domain: "Wave49Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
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
            throw NSError(domain: "Wave49Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty, id != "-" {
                    result[id] = item
                }
                if let sub = item["items"] as? [[String: Any]] {
                    walk(sub)
                }
            }
        }
        for top in menus {
            if let sub = top["items"] as? [[String: Any]] {
                walk(sub)
            }
        }
        return result
    }

    private func runCoreCommand(_ id: String, on doc: SheetDocument, recursive: Bool = false) throws {
        var opts = EditCommandOptions(recursive: recursive)
        let handled = try TreeSheetsEditCommands.execute(id, on: doc, options: &opts)
        XCTAssertTrue(handled, "Expected TreeSheetsEditCommands to handle \(id)")
    }

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 1. Keyboard Sibling Subgrid Gliding (Headless E2E)

    func testSiblingSubgridGlidingMenusShortcutsAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave49-siblings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Sheet A: 2x2 root with 3 sibling subgrids at indices 0, 2, 3 (cell 1 is a leaf cell -> must be skipped!)
        var multiSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        multiSheet.root.grid![0, 0].text = "Alpha"
        var sub0 = try Grid(cols: 1, rows: 1)
        sub0.cells[0].text = "Alpha Child"
        multiSheet.root.grid![0, 0].grid = sub0

        multiSheet.root.grid![1, 0].text = "Leaf Cell" // index 1 has NO subgrid

        multiSheet.root.grid![0, 1].text = "Gamma"
        var sub2 = try Grid(cols: 1, rows: 1)
        sub2.cells[0].text = "Gamma Child"
        multiSheet.root.grid![0, 1].grid = sub2

        multiSheet.root.grid![1, 1].text = "Delta"
        var sub3 = try Grid(cols: 1, rows: 1)
        sub3.cells[0].text = "Delta Child"
        multiSheet.root.grid![1, 1].grid = sub3

        let multiURL = tempDir.appendingPathComponent("multi-siblings.cts")
        try writeSheet(multiSheet, to: multiURL)

        // Sheet B: 2x1 root with ONLY 1 subgrid at index 0
        var singleSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        singleSheet.root.grid![0, 0].text = "Solo"
        var soloSub = try Grid(cols: 1, rows: 1)
        soloSub.cells[0].text = "Solo Child"
        singleSheet.root.grid![0, 0].grid = soloSub
        singleSheet.root.grid![1, 0].text = "Leaf"
        let singleURL = tempDir.appendingPathComponent("single-sibling.cts")
        try writeSheet(singleSheet, to: singleURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        // Confirm SpatialGatherTransitionPlugin stays #1 default plugin
        let bootState = try session.command("getState")
        XCTAssertEqual(bootState["hierarchyTransitionPluginID"] as? String, "spatialGather")
        XCTAssertEqual((bootState["transitionPluginIDs"] as? [String])?.first, "spatialGather")

        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // Open single-sibling sheet first: verify disabled at root AND disabled when zoomed into solo subgrid
        _ = try session.command("openFile", args: ["path": singleURL.path])
        var menus = flattenMenus(try session.getMenus())
        XCTAssertEqual(menus["PREVSIBLING"]?["enabled"] as? Bool, false, "PREVSIBLING must be disabled at root")
        XCTAssertEqual(menus["NEXTSIBLING"]?["enabled"] as? Bool, false, "NEXTSIBLING must be disabled at root")

        let rootStep = try session.command("stepSiblingSubgrid", args: ["delta": 1])
        XCTAssertEqual(rootStep["stepped"] as? Bool, false, "Stepping at root must be a zero-mutation no-op")
        XCTAssertEqual(rootStep["view"] as? [Int], [])

        // Zoom into solo subgrid [0] -> still only 1 sibling subgrid, so PREVSIBLING/NEXTSIBLING must stay disabled
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("ZOOMIN")
        let soloZoomedState = try session.command("getState")
        XCTAssertEqual(soloZoomedState["view"] as? [Int], [0])
        XCTAssertEqual(soloZoomedState["canStepSiblingSubgrid"] as? Bool, false)
        XCTAssertEqual(soloZoomedState["siblingSubgridIndices"] as? [Int], [0])
        menus = flattenMenus(try session.getMenus())
        XCTAssertEqual(menus["PREVSIBLING"]?["enabled"] as? Bool, false, "PREVSIBLING must be disabled with only 1 subgrid")
        XCTAssertEqual(menus["NEXTSIBLING"]?["enabled"] as? Bool, false, "NEXTSIBLING must be disabled with only 1 subgrid")
        let soloStep = try session.command("stepSiblingSubgrid", args: ["delta": 1])
        XCTAssertEqual(soloStep["stepped"] as? Bool, false)
        XCTAssertEqual(soloStep["view"] as? [Int], [0])

        // Open multi-sibling sheet (subgrids at indices 0, 2, 3; leaf at 1)
        _ = try session.command("openFile", args: ["path": multiURL.path])
        // At root: disabled
        menus = flattenMenus(try session.getMenus())
        XCTAssertEqual(menus["PREVSIBLING"]?["enabled"] as? Bool, false)
        XCTAssertEqual(menus["NEXTSIBLING"]?["enabled"] as? Bool, false)

        // Zoom into [0]
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("ZOOMIN")
        let zoomedMulti = try session.command("getState")
        XCTAssertEqual(zoomedMulti["view"] as? [Int], [0])
        XCTAssertEqual(zoomedMulti["siblingSubgridIndices"] as? [Int], [0, 2, 3])
        XCTAssertEqual(zoomedMulti["canStepSiblingSubgrid"] as? Bool, true)

        // Verify View menu ordering right under Zoom In / Zoom Out & live enablement
        let rawMenus = try session.getMenus()
        let viewMenu = try XCTUnwrap(rawMenus.first { ($0["title"] as? String) == "View" })
        let viewItems = try XCTUnwrap(viewMenu["items"] as? [[String: Any]])
        let viewIDs = viewItems.compactMap { $0["id"] as? String }
        let zoomOutIdx = try XCTUnwrap(viewIDs.firstIndex(of: "ZOOMOUT"))
        XCTAssertEqual(viewIDs[zoomOutIdx + 1], "PREVSIBLING", "PREVSIBLING must appear right under ZOOMOUT")
        XCTAssertEqual(viewIDs[zoomOutIdx + 2], "NEXTSIBLING", "NEXTSIBLING must appear right under PREVSIBLING")

        menus = flattenMenus(rawMenus)
        XCTAssertEqual(menus["PREVSIBLING"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["NEXTSIBLING"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["PREVSIBLING"]?["shortcut"] as? String, "CTRL+ALT+[")
        XCTAssertEqual(menus["NEXTSIBLING"]?["shortcut"] as? String, "CTRL+ALT+]")

        // Forward cyclic traversal via NEXTSIBLING: [0] -> [2] (skips leaf 1!) -> [3] -> [0]
        let n1 = try session.command("NEXTSIBLING")
        XCTAssertEqual(n1["view"] as? [Int], [2], "NEXTSIBLING from 0 must skip leaf 1 and land on 2")
        let n2 = try session.command("NEXTSIBLING")
        XCTAssertEqual(n2["view"] as? [Int], [3], "NEXTSIBLING from 2 must land on 3")
        let n3 = try session.command("NEXTSIBLING")
        XCTAssertEqual(n3["view"] as? [Int], [0], "NEXTSIBLING from 3 must wrap cyclically to 0")

        // Reverse cyclic traversal via PREVSIBLING: [0] -> [3] -> [2] -> [0]
        let p1 = try session.command("PREVSIBLING")
        XCTAssertEqual(p1["view"] as? [Int], [3], "PREVSIBLING from 0 must wrap cyclically to 3")
        let p2 = try session.command("PREVSIBLING")
        XCTAssertEqual(p2["view"] as? [Int], [2], "PREVSIBLING from 3 must land on 2")
        let p3 = try session.command("PREVSIBLING")
        XCTAssertEqual(p3["view"] as? [Int], [0], "PREVSIBLING from 2 must land on 0")

        // Audit defaultShortcuts: ZERO collisions across entire table & CUSTKEY exposure
        let scAudit = try session.command("testShortcutEngine", args: [
            "key": "“", // macOS Option+[ glyph
            "code": "BracketLeft",
            "cmd": true,
            "opt": true,
            "shift": false
        ])
        let defaults = try XCTUnwrap(scAudit["defaultShortcuts"] as? [String: String])
        XCTAssertEqual(defaults["PREVSIBLING"], "CTRL+ALT+[")
        XCTAssertEqual(defaults["NEXTSIBLING"], "CTRL+ALT+]")
        XCTAssertEqual(scAudit["computedShortcut"] as? String, "CTRL+ALT+[")
        XCTAssertEqual(scAudit["resolvedCommand"] as? String, "PREVSIBLING")

        var seenCombos: [String: String] = [:]
        for (cmdID, combo) in defaults {
            let norm = combo.uppercased()
            if let existing = seenCombos[norm] {
                XCTFail("Shortcut collision on \(norm) between \(existing) and \(cmdID)")
            }
            seenCombos[norm] = cmdID
        }

        let custList = try XCTUnwrap(scAudit["customizableCommands"] as? [[String: Any]])
        XCTAssertTrue(custList.contains { ($0["id"] as? String) == "PREVSIBLING" })
        XCTAssertTrue(custList.contains { ($0["id"] as? String) == "NEXTSIBLING" })

        // Rebind NEXTSIBLING via CUSTKEY (`setShortcut`) -> verify unique rebinding & resolution
        let rebound = try session.command("setShortcut", args: ["id": "NEXTSIBLING", "shortcut": "CTRL+ALT+N"])
        XCTAssertEqual(rebound["effectiveShortcut"] as? String, "CTRL+ALT+N")
        let resolveRebound = try session.command("testShortcutEngine", args: [
            "key": "n",
            "code": "KeyN",
            "cmd": true,
            "opt": true,
            "shift": false
        ])
        XCTAssertEqual(resolveRebound["resolvedCommand"] as? String, "NEXTSIBLING")

        // Verify zh_CN & zh_TW localization of PREVSIBLING, NEXTSIBLING, and ROUND0..6
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhCNMenus["PREVSIBLING"]?["title"] as? String, "上一个同级子表")
        XCTAssertEqual(zhCNMenus["NEXTSIBLING"]?["title"] as? String, "下一个同级子表")
        XCTAssertEqual(zhCNMenus["ROUND0"]?["title"] as? String, "圆角 0")
        XCTAssertEqual(zhCNMenus["ROUND6"]?["title"] as? String, "圆角 6")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhTWMenus["PREVSIBLING"]?["title"] as? String, "上一個同級子表")
        XCTAssertEqual(zhTWMenus["NEXTSIBLING"]?["title"] as? String, "下一個同級子表")
        XCTAssertEqual(zhTWMenus["ROUND0"]?["title"] as? String, "圓角 0")
        XCTAssertEqual(zhTWMenus["ROUND6"]?["title"] as? String, "圓角 6")
    }

    // MARK: - 2. Core `BORD0..BORD5` Spacing, Zero-Undo Invariant, Radio Checkmarks & SVG Output

    func testBord0Through5ZeroUndoWhenUnchangedAndSvgVectorParity() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid![0, 0].text = "Border A"
        sheet.root.grid![1, 0].text = "Border B"
        sheet.root.grid![0, 1].text = "Border C"
        sheet.root.grid![1, 1].text = "Border D"
        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion, recovery: false)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // Default spacing is 3 -> BORD2 is checked
        XCTAssertEqual(doc.doc.root.grid?.spacing, 3)
        for d in 0...5 {
            XCTAssertEqual(doc.isCommandChecked("BORD\(d)"), d == 2, "Initial BORD\(d) checkmark")
        }

        // Re-applying unchanged BORD2 must push ZERO undo steps and leave document clean
        try runCoreCommand("BORD2", on: doc)
        XCTAssertFalse(doc.canUndo, "Unchanged BORD2 must not push a no-op undo entry")
        XCTAssertFalse(doc.dirty, "Unchanged BORD2 must not mark document dirty")

        // Apply BORD0 -> spacing = 1 (single undo step)
        try runCoreCommand("BORD0", on: doc)
        XCTAssertEqual(doc.doc.root.grid?.spacing, 1)
        XCTAssertTrue(doc.canUndo)
        for d in 0...5 {
            XCTAssertEqual(doc.isCommandChecked("BORD\(d)"), d == 0)
        }
        let svgBord0 = TreeSheetsVectorSVGRenderer.renderSVG(sheet: doc.doc, options: ViewOptions())
        XCTAssertFalse(svgBord0.contains("stroke-width=\"5\""), "BORD0 (thickness 0) must not emit thick outer border")

        // Apply BORD5 -> spacing = 6
        try runCoreCommand("BORD5", on: doc)
        XCTAssertEqual(doc.doc.root.grid?.spacing, 6)
        for d in 0...5 {
            XCTAssertEqual(doc.isCommandChecked("BORD\(d)"), d == 5)
        }
        let svgBord5 = TreeSheetsVectorSVGRenderer.renderSVG(sheet: doc.doc, options: ViewOptions())
        XCTAssertTrue(svgBord5.contains("stroke-width=\"5\""), "BORD5 (spacing 6) must emit stroke-width=\"5\" in SVG")
        XCTAssertNotEqual(svgBord0, svgBord5, "SVG output for BORD0 vs BORD5 must differ visibly")

        // Thin selection still reports the containing grid's BORD5 radio checkmark (`upstream/src/tsframe.h:1452`)
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        XCTAssertTrue(doc.isCommandChecked("BORD5"), "Thin selection inside grid must report its border spacing")
        XCTAssertFalse(doc.isCommandChecked("BORD0"))

        // Single-step Undo/Redo restores BORD5 -> BORD0 -> BORD2 cleanly
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.spacing, 1)
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.spacing, 3)
        doc.redo()
        XCTAssertEqual(doc.doc.root.grid?.spacing, 1)
        doc.redo()
        XCTAssertEqual(doc.doc.root.grid?.spacing, 6)
    }

    // MARK: - 3. Core `TEXTGRID` & `V_GS..H_LS` Thin-Guard, Shift Non-Recursive & Multi-Cell Checkmarks

    func testTextgridAndLayoutRenderMultiCellCheckmarksAndShiftRecursion() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        var childGrid = try Grid(cols: 1, rows: 1)
        childGrid.cells[0].text = "Nested Child"
        sheet.root.grid![0, 0].text = "Parent A"
        sheet.root.grid![0, 0].grid = childGrid
        sheet.root.grid![1, 0].text = "Parent B"
        let doc = SheetDocument(doc: sheet)

        // Rejects thin selections with NoThin (`upstream/src/document.h:4085`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        XCTAssertThrowsError(try runCoreCommand("TEXTGRID", on: doc))
        XCTAssertThrowsError(try runCoreCommand("H_BS", on: doc))

        // Select BOTH cells (multi-cell selection `w == 2`): default TEXTGRID toggles recursively (`vertical: true -> false`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertTrue(doc.isCommandChecked("V_GS"), "Multi-cell V_GS must report checked when all cells are V_GS")
        XCTAssertFalse(doc.isCommandChecked("TEXTGRID"))

        try runCoreCommand("TEXTGRID", on: doc, recursive: false)
        XCTAssertEqual(doc.doc.root.grid![0, 0].vertical, false)
        XCTAssertEqual(doc.doc.root.grid![1, 0].vertical, false)
        XCTAssertEqual(doc.doc.root.grid![0, 0].grid!.cells[0].vertical, false, "Default TEXTGRID must recurse into subgrid")
        XCTAssertTrue(doc.isCommandChecked("TEXTGRID"), "Multi-cell TEXTGRID must report checked when all cells are horizontal")
        XCTAssertTrue(doc.isCommandChecked("H_GS"))

        // Shift (`recursive: true` option -> non-recursive per `document.h:4087`) toggles ONLY directly selected cell(s)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runCoreCommand("TEXTGRID", on: doc, recursive: true)
        XCTAssertEqual(doc.doc.root.grid![0, 0].vertical, true, "Direct cell toggles back to vertical")
        XCTAssertEqual(doc.doc.root.grid![0, 0].grid!.cells[0].vertical, false, "Shift+TEXTGRID must NOT recurse into subgrid")

        // Mixed multi-cell selection: cell 0 is vertical=true, cell 1 is vertical=false -> layoutRenderState == .mixed
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertEqual(doc.layoutRenderState(for: "TEXTGRID"), .mixed)
        XCTAssertFalse(doc.isCommandChecked("TEXTGRID"))

        // Undo restores non-recursive toggle; second Undo restores recursive toggle
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid![0, 0].vertical, false)
        XCTAssertEqual(doc.doc.root.grid![0, 0].grid!.cells[0].vertical, false)
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid![0, 0].vertical, true)
        XCTAssertEqual(doc.doc.root.grid![1, 0].vertical, true)
        XCTAssertEqual(doc.doc.root.grid![0, 0].grid!.cells[0].vertical, true)
    }

    // MARK: - 4. `BORD0..5`, `ROUND0..6`, `TEXTGRID`/`V_GS..H_LS` Live Menus, SVG & Restart Persistence (E2E)

    func testBordRoundTextgridLiveMenuRadioCheckmarksAndPersistenceE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave49-bordround-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid![0, 0].text = "Bubble 1"
        sheet.root.grid![0, 0].background = 0xffe8cc
        sheet.root.grid![1, 0].text = "Bubble 2"
        sheet.root.grid![1, 0].background = 0xd3f9d8
        let docURL = tempDir.appendingPathComponent("styles.cts")
        try writeSheet(sheet, to: docURL)

        let session1 = try launchHeadlessSession(configDir: tempDir)
        var session1Stopped = false
        defer { if !session1Stopped { session1.stop() } }

        _ = try session1.command("openFile", args: ["path": docURL.path])

        // Multi-cell selection (`w = 2`) -> apply H_BS (Horizontal + Bubble Style) -> check BOTH menu & isCommandChecked!
        _ = try session1.command("selectCell", args: ["grid": "", "x": 0, "y": 0, "w": 2, "h": 1])
        _ = try session1.command("H_BS")

        let menusAfterHBS = flattenMenus(try session1.getMenus())
        XCTAssertEqual(menusAfterHBS["H_BS"]?["checked"] as? Bool, true, "H_BS menu item must be checked across multi-cell selection")
        XCTAssertEqual(menusAfterHBS["BS"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusAfterHBS["TEXTGRID"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusAfterHBS["V_GS"]?["checked"] as? Bool, false)

        let checkedHBS = try session1.command("isCommandChecked", args: ["id": "H_BS"])
        XCTAssertEqual(checkedHBS["checked"] as? Bool, true, "WorkbenchState.isCommandChecked must support multi-cell H_BS")
        let checkedTEXTGRID = try session1.command("isCommandChecked", args: ["id": "TEXTGRID"])
        XCTAssertEqual(checkedTEXTGRID["checked"] as? Bool, true, "WorkbenchState.isCommandChecked must support multi-cell TEXTGRID")

        // Verify ROUND0 vs ROUND6 in live menus AND exported SVG output (`rx="0"` vs `rx="6"`)
        _ = try session1.command("ROUND0")
        let menusR0 = flattenMenus(try session1.getMenus())
        for r in 0...6 {
            XCTAssertEqual(menusR0["ROUND\(r)"]?["checked"] as? Bool, r == 0, "ROUND\(r) radio state at 0")
        }
        let svgR0URL = tempDir.appendingPathComponent("round0.svg")
        _ = try session1.command("exportSVG", args: ["path": svgR0URL.path])
        let svgR0 = try String(contentsOf: svgR0URL, encoding: .utf8)
        XCTAssertTrue(svgR0.contains("rx=\"0\""), "ROUND0 bubble SVG must contain rx=\"0\"")

        _ = try session1.command("ROUND6")
        let menusR6 = flattenMenus(try session1.getMenus())
        for r in 0...6 {
            XCTAssertEqual(menusR6["ROUND\(r)"]?["checked"] as? Bool, r == 6, "ROUND\(r) radio state at 6")
        }
        let svgR6URL = tempDir.appendingPathComponent("round6.svg")
        _ = try session1.command("exportSVG", args: ["path": svgR6URL.path])
        let svgR6 = try String(contentsOf: svgR6URL, encoding: .utf8)
        XCTAssertTrue(svgR6.contains("rx=\"6\""), "ROUND6 bubble SVG must contain rx=\"6\"")
        XCTAssertNotEqual(svgR0, svgR6)

        // Verify BORD0..BORD5 live radio checkmarks + Undo updates menu radio checkmark
        _ = try session1.command("BORD5")
        let menusB5 = flattenMenus(try session1.getMenus())
        for b in 0...5 {
            XCTAssertEqual(menusB5["BORD\(b)"]?["checked"] as? Bool, b == 5)
        }
        _ = try session1.command("UNDO")
        let menusBDefault = flattenMenus(try session1.getMenus())
        for b in 0...5 {
            XCTAssertEqual(menusBDefault["BORD\(b)"]?["checked"] as? Bool, b == 2)
        }

        // Restart session with same user-data-dir -> verify ROUND6 persisted across restart!
        session1.stop()
        session1Stopped = true

        let session2 = try launchHeadlessSession(configDir: tempDir)
        defer { session2.stop() }
        let stateAfterRestart = try session2.command("getState")
        XCTAssertEqual(stateAfterRestart["roundness"] as? Double, 6.0, "ROUND6 must persist across app restart")
        let menusAfterRestart = flattenMenus(try session2.getMenus())
        for r in 0...6 {
            XCTAssertEqual(menusAfterRestart["ROUND\(r)"]?["checked"] as? Bool, r == 6, "ROUND\(r) must remain checked after restart")
        }
    }
}
