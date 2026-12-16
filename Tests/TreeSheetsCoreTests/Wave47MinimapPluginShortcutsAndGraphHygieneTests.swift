import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 47 E2E tests covering:
/// 1. Interactive Spatial Context Minimap (`SHOWMINIMAP`): default `true`, 0-document enabled menu item
///    in `View > Hierarchy Transition`, `isCommandChecked("SHOWMINIMAP")`, `MANAGEPLUGINS` dialog state,
///    persistence across restart, and `zh_CN` / `zh_TW` localization parity.
/// 2. `WorkbenchState.jumpToSiblingCellInParentGrid(childIndex:in:)` (`jumpToSiblingInMinimap`):
///    lateral sibling subgrid jump (`[0]` -> `[1]` with first child selected), leaf sibling jump
///    (`[1]` -> zooms out to `[]` and selects `[2]`), deep 2-level sibling jump, and safe no-ops on root
///    or out-of-bounds indices.
/// 3. Custom keyboard shortcuts for drop-in `"kind": "script"` plugins (`pluginscript:<id>`):
///    dynamic inclusion in `CUSTKEY` (`AppMenuController.customizableCommands`), `setCustomShortcut`,
///    `Script` menu & `Plugins…` Manager shortcut badge exposure, `ShortcutManager` + `localKeyMonitor`
///    keystroke dispatch mutating the active sheet via Lobster, unique rebinding (`R100`), and disabled guard.
final class Wave47MinimapPluginShortcutsAndGraphHygieneTests: XCTestCase {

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
        let bundleDir = Bundle(for: Wave47MinimapPluginShortcutsAndGraphHygieneTests.self).bundleURL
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

    private func launchHeadlessSession(configDir: URL, extraArgs: [String] = []) throws -> RunningWorkbenchSession {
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
        ] + extraArgs
        try proc.run()

        let deadline = Date().addingTimeInterval(10.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave47Tests", code: -1, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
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
            throw NSError(domain: "Wave47Tests", code: -2, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok)
    }

    private func findMenu(titled title: String, in menus: [[String: Any]]) -> [String: Any]? {
        menus.first { ($0["title"] as? String) == title }
    }

    private func findSubmenu(titled title: String, in items: [[String: Any]]) -> [String: Any]? {
        items.first { ($0["title"] as? String) == title && $0["items"] != nil }
    }

    private func findItem(id: String, in items: [[String: Any]]) -> [String: Any]? {
        items.first { ($0["id"] as? String) == id }
    }

    // MARK: - 1. `SHOWMINIMAP` Toggle, 0-Doc Menu Validation, Persistence & Localization

    func testShowSpatialMinimapTogglePersistenceMenusAndLocalizationE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave47-minimap-toggle-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Session 1: verify default true, SpatialGather default intact, 0-doc menu enabled, toggle OFF, and persist
        do {
            let session1 = try launchHeadlessSession(configDir: configDir)
            defer { session1.stop() }
            _ = try session1.command("runCommand", args: ["id": "lang:en"])

            let state0 = try session1.command("getState")
            if (state0["openCount"] as? Int ?? 0) > 0 {
                _ = try session1.command("closeTab", args: ["allowFallback": false])
            }

            let zeroDocState = try session1.command("getState")
            XCTAssertEqual(zeroDocState["openCount"] as? Int, 0)
            XCTAssertEqual(zeroDocState["hierarchyTransitionPluginID"] as? String, "spatialGather", "Spatial Gather must remain the #1 default transition plugin")
            XCTAssertEqual(zeroDocState["showSpatialMinimap"] as? Bool, true)
            XCTAssertEqual(zeroDocState["checkedSHOWMINIMAP"] as? Bool, true)

            let checkTrue = try session1.command("isCommandChecked", args: ["id": "SHOWMINIMAP"])
            XCTAssertEqual(checkTrue["checked"] as? Bool, true)

            let zeroMenus = try session1.getMenus()
            let viewMenu = try XCTUnwrap(findMenu(titled: "View", in: zeroMenus))
            let transSub = try XCTUnwrap(findSubmenu(titled: "Hierarchy Transition", in: (viewMenu["items"] as? [[String: Any]]) ?? []))
            let minimapItem = try XCTUnwrap(findItem(id: "SHOWMINIMAP", in: (transSub["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(minimapItem["title"] as? String, "Show Spatial Minimap")
            XCTAssertEqual(minimapItem["enabled"] as? Bool, true, "SHOWMINIMAP must be enabled with 0 open documents")
            XCTAssertEqual(minimapItem["checked"] as? Bool, true)

            // Verify `MANAGEPLUGINS` exposes `showSpatialMinimap`
            let mgrBefore = try session1.command("runCommand", args: ["id": "MANAGEPLUGINS"])
            let dlgBefore = try XCTUnwrap(mgrBefore["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlgBefore["showSpatialMinimap"] as? Bool, true)

            // Toggle `SHOWMINIMAP` OFF
            _ = try session1.command("runCommand", args: ["id": "SHOWMINIMAP"])
            let afterOff = try session1.command("getState")
            XCTAssertEqual(afterOff["showSpatialMinimap"] as? Bool, false)
            XCTAssertEqual(afterOff["checkedSHOWMINIMAP"] as? Bool, false)

            let checkFalse = try session1.command("isCommandChecked", args: ["id": "SHOWMINIMAP"])
            XCTAssertEqual(checkFalse["checked"] as? Bool, false)

            let menusAfterOff = try session1.getMenus()
            let viewMenuOff = try XCTUnwrap(findMenu(titled: "View", in: menusAfterOff))
            let transSubOff = try XCTUnwrap(findSubmenu(titled: "Hierarchy Transition", in: (viewMenuOff["items"] as? [[String: Any]]) ?? []))
            let minimapItemOff = try XCTUnwrap(findItem(id: "SHOWMINIMAP", in: (transSubOff["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(minimapItemOff["checked"] as? Bool, false)

            // Confirm `preferences.json` persisted `showSpatialMinimap = false`
            let prefsURL = configDir.appendingPathComponent("preferences.json")
            let prefsObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: prefsURL)) as? [String: Any])
            XCTAssertEqual(prefsObj["showSpatialMinimap"] as? Bool, false)
        }

        // Session 2: relaunch on same `configDir` -> verify `showSpatialMinimap == false` persisted across restart
        do {
            let session2 = try launchHeadlessSession(configDir: configDir)
            defer { session2.stop() }
            _ = try session2.command("NEW")

            let relaunched = try session2.command("getState")
            XCTAssertEqual(relaunched["showSpatialMinimap"] as? Bool, false)
            XCTAssertEqual(relaunched["checkedSHOWMINIMAP"] as? Bool, false)
            let prefs = try XCTUnwrap(relaunched["preferences"] as? [String: Bool])
            XCTAssertEqual(prefs["SHOWMINIMAP"], false)

            // Toggle back ON -> verify state & `MANAGEPLUGINS` sync
            _ = try session2.command("runCommand", args: ["id": "SHOWMINIMAP"])
            let backOn = try session2.command("getState")
            XCTAssertEqual(backOn["showSpatialMinimap"] as? Bool, true)
            XCTAssertEqual(backOn["checkedSHOWMINIMAP"] as? Bool, true)

            let mgrOn = try session2.command("runCommand", args: ["id": "MANAGEPLUGINS"])
            let dlgOn = try XCTUnwrap(mgrOn["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlgOn["showSpatialMinimap"] as? Bool, true)

            // Verify `zh_CN` and `zh_TW` localization
            _ = try session2.command("runCommand", args: ["id": "lang:zh_CN"])
            let cnMenus = try session2.getMenus()
            let cnView = try XCTUnwrap(findMenu(titled: "视图", in: cnMenus))
            let cnTrans = try XCTUnwrap(findSubmenu(titled: "层级切换动画", in: (cnView["items"] as? [[String: Any]]) ?? []))
            let cnMinimap = try XCTUnwrap(findItem(id: "SHOWMINIMAP", in: (cnTrans["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(cnMinimap["title"] as? String, "显示空间上下文小地图")
            XCTAssertEqual(cnMinimap["checked"] as? Bool, true)

            _ = try session2.command("runCommand", args: ["id": "lang:zh_TW"])
            let twMenus = try session2.getMenus()
            let twView = try XCTUnwrap(findMenu(titled: "顯示方式", in: twMenus))
            let twTrans = try XCTUnwrap(findSubmenu(titled: "層級切換動畫", in: (twView["items"] as? [[String: Any]]) ?? []))
            let twMinimap = try XCTUnwrap(findItem(id: "SHOWMINIMAP", in: (twTrans["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(twMinimap["title"] as? String, "顯示空間上下文小地圖")
            XCTAssertEqual(twMinimap["checked"] as? Bool, true)
        }
    }

    // MARK: - 2. `jumpToSiblingCellInParentGrid` Lateral, Leaf & Guard Navigation

    func testJumpToSiblingCellInParentGridLateralLeafAndGuardsE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave47-minimap-jump-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Build a structured sheet with 3 top-level cells:
        // [0] "Branch A" -> 3×1 subgrid: [0,0] "Deep A1" (subgrid), [0,1] "Deep A2" (subgrid), [0,2] "Deep Leaf"
        // [1] "Branch B" -> 2×1 subgrid: [1,0] "B First", [1,1] "B Second"
        // [2] "Leaf C"   -> plain leaf cell (no subgrid)
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1, defaultWidth: 100)
        var deepA1Grid = try Grid(cols: 1, rows: 1)
        deepA1Grid.cells[0].text = "A1 Inner"
        var deepA2Grid = try Grid(cols: 1, rows: 1)
        deepA2Grid.cells[0].text = "A2 Inner"
        var branchAGrid = try Grid(cols: 3, rows: 1)
        branchAGrid.cells[0].text = "Deep A1"
        branchAGrid.cells[0].grid = deepA1Grid
        branchAGrid.cells[1].text = "Deep A2"
        branchAGrid.cells[1].grid = deepA2Grid
        branchAGrid.cells[2].text = "Deep Leaf"

        var branchBGrid = try Grid(cols: 2, rows: 1)
        branchBGrid.cells[0].text = "B First"
        branchBGrid.cells[1].text = "B Second"

        sheet.root.modifyCell(at: [0]) {
            $0.text = "Branch A"
            $0.grid = branchAGrid
        }
        sheet.root.modifyCell(at: [1]) {
            $0.text = "Branch B"
            $0.grid = branchBGrid
        }
        sheet.root.modifyCell(at: [2]) {
            $0.text = "Leaf C"
        }

        let ctsURL = tempDir.appendingPathComponent("minimap_nav.cts")
        try TreeSheetsCTS.writeCTS(sheet).write(to: ctsURL)

        let session = try launchHeadlessSession(configDir: configDir, extraArgs: [ctsURL.path])
        defer { session.stop() }

        // 1. Safe no-op on root Overview (`doc.doc.view == []`)
        let rootJump = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 1])
        XCTAssertEqual(rootJump["jumped"] as? Bool, false, "Jumping on root overview must be a safe no-op")
        XCTAssertEqual(rootJump["view"] as? [Int], [])

        // 2. Zoom into `[0]` ("Branch A")
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let zoomedA = try session.command("ZOOMIN")
        XCTAssertEqual(zoomedA["view"] as? [Int], [0])

        // 3. Safe no-op on out-of-bounds indices (`-1` and `99`)
        let oobNeg = try session.command("jumpToSiblingInMinimap", args: ["childIndex": -1])
        XCTAssertEqual(oobNeg["jumped"] as? Bool, false)
        XCTAssertEqual(oobNeg["view"] as? [Int], [0])

        let oobHigh = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 99])
        XCTAssertEqual(oobHigh["jumped"] as? Bool, false)
        XCTAssertEqual(oobHigh["view"] as? [Int], [0])

        // 4. Lateral jump from zoomed `[0]` directly into sibling subgrid `[1]` ("Branch B")
        let jumpedToB = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 1])
        XCTAssertEqual(jumpedToB["jumped"] as? Bool, true)
        XCTAssertEqual(jumpedToB["view"] as? [Int], [1], "Must switch doc.doc.view directly to sibling subgrid [1]")
        XCTAssertEqual(jumpedToB["selectedPath"] as? [Int], [1, 0], "Must select first cell of sibling subgrid")
        XCTAssertEqual(jumpedToB["cellText"] as? String, "B First")

        // 5. Jump from `[1]` to leaf sibling `[2]` ("Leaf C") -> zooms out to `[]` and selects `[2]`!
        let jumpedToLeaf = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 2])
        XCTAssertEqual(jumpedToLeaf["jumped"] as? Bool, true)
        XCTAssertEqual(jumpedToLeaf["view"] as? [Int], [], "Clicking leaf sibling must zoom out to parentPath []")
        XCTAssertEqual(jumpedToLeaf["selectedPath"] as? [Int], [2], "Clicking leaf sibling must select cell [2]")
        XCTAssertEqual(jumpedToLeaf["cellText"] as? String, "Leaf C")

        // 6. Deep 2-level lateral jump: zoom into `[0, 0]` -> jump laterally to `[0, 1]` -> jump to leaf `[0, 2]` (view becomes `[0]`)
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ZOOMIN")
        _ = try session.command("select", args: ["grid": [0], "x": 0, "y": 0, "w": 1, "h": 1])
        let deepIn = try session.command("ZOOMIN")
        XCTAssertEqual(deepIn["view"] as? [Int], [0, 0])

        let deepLateral = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 1])
        XCTAssertEqual(deepLateral["jumped"] as? Bool, true)
        XCTAssertEqual(deepLateral["view"] as? [Int], [0, 1])
        XCTAssertEqual(deepLateral["selectedPath"] as? [Int], [0, 1, 0])
        XCTAssertEqual(deepLateral["cellText"] as? String, "A2 Inner")

        let deepLeaf = try session.command("jumpToSiblingInMinimap", args: ["childIndex": 2])
        XCTAssertEqual(deepLeaf["jumped"] as? Bool, true)
        XCTAssertEqual(deepLeaf["view"] as? [Int], [0])
        XCTAssertEqual(deepLeaf["selectedPath"] as? [Int], [0, 2])
        XCTAssertEqual(deepLeaf["cellText"] as? String, "Deep Leaf")
    }

    // MARK: - 3. Drop-In Script Plugin Custom Shortcuts (`CUSTKEY`, `R100`, Menu Badge & Lobster Dispatch)

    func testDropInScriptPluginCustomShortcutsCustKeyR100AndKeyDispatchE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave47-plugin-shortcut-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Install a drop-in `"kind": "script"` plugin in `plugins/`
        let lobsterCode = """
        import std
        ts.goto_root()
        ts.goto_column_row(0, 0)
        ts.set_text("StampedByShortcut!")
        ts.set_status_message("Wave47 Stamp OK")
        """
        let scriptURL = pluginsDir.appendingPathComponent("wave47_stamp.lobster")
        try lobsterCode.write(to: scriptURL, atomically: true, encoding: .utf8)

        let manifest: [String: Any] = [
            "id": "wave47Stamp",
            "kind": "script",
            "displayName": "Wave 47 Quick Stamp",
            "description": "Stamps cell [0] via custom shortcut",
            "version": "1.0.0",
            "author": "Wave47",
            "scriptFile": "wave47_stamp.lobster"
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted])
        try manifestData.write(to: pluginsDir.appendingPathComponent("wave47_stamp.tsplugin.json"))

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "OriginalCell"])

        // 1. Verify `CUSTKEY` dialog dynamically lists `"pluginscript:wave47Stamp"` labeled `"Plugin: Wave 47 Quick Stamp"`
        let custOpen = try session.command("CUSTKEY")
        let custDlg = try XCTUnwrap(custOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(custDlg["kind"] as? String, "customizeShortcuts")
        let custCommands = try XCTUnwrap(custDlg["customizableCommands"] as? [[String: Any]])
        let pluginEntry = try XCTUnwrap(custCommands.first { ($0["id"] as? String) == "pluginscript:wave47Stamp" })
        XCTAssertEqual(pluginEntry["title"] as? String, "Plugin: Wave 47 Quick Stamp")

        // Verify `zh_CN` & `zh_TW` localized `"Plugin: %s"` labels in `CUSTKEY`
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let custCN = try session.command("CUSTKEY")
        let cnCommands = try XCTUnwrap((custCN["activeDialog"] as? [String: Any])?["customizableCommands"] as? [[String: Any]])
        let cnEntry = try XCTUnwrap(cnCommands.first { ($0["id"] as? String) == "pluginscript:wave47Stamp" })
        XCTAssertEqual(cnEntry["title"] as? String, "插件：Wave 47 Quick Stamp")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let custTW = try session.command("CUSTKEY")
        let twCommands = try XCTUnwrap((custTW["activeDialog"] as? [String: Any])?["customizableCommands"] as? [[String: Any]])
        let twEntry = try XCTUnwrap(twCommands.first { ($0["id"] as? String) == "pluginscript:wave47Stamp" })
        XCTAssertEqual(twEntry["title"] as? String, "外掛：Wave 47 Quick Stamp")

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("cancelCustomizeShortcuts")

        // 2. Bind `CTRL+ALT+K` to `"pluginscript:wave47Stamp"` via `setShortcut` (`setCustomShortcut`)
        let bound = try session.command("setShortcut", args: [
            "id": "pluginscript:wave47Stamp",
            "shortcut": "CTRL+ALT+K"
        ])
        XCTAssertEqual(bound["effectiveShortcut"] as? String, "CTRL+ALT+K")

        // 3. Verify `ShortcutManager` resolves `⌘⌥K` (`keyCode: 40`, macOS Option+K glyph `"˚"`) -> `"pluginscript:wave47Stamp"`
        let resolved = try session.command("testShortcutEngine", args: [
            "key": "˚",
            "keyCode": 40,
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(resolved["computedShortcut"] as? String, "CTRL+ALT+K")
        XCTAssertEqual(resolved["resolvedCommand"] as? String, "pluginscript:wave47Stamp")

        // 4. Verify `Script` menu item & `MANAGEPLUGINS` row both expose the bound shortcut & display badge
        let menus = try session.getMenus()
        let scriptMenu = try XCTUnwrap(findMenu(titled: "Script", in: menus))
        let scriptItems = (scriptMenu["items"] as? [[String: Any]]) ?? []
        let pluginMenuItem = try XCTUnwrap(findItem(id: "pluginscript:wave47Stamp", in: scriptItems))
        XCTAssertEqual(pluginMenuItem["shortcut"] as? String, "CTRL+ALT+K")
        XCTAssertEqual(pluginMenuItem["shortcutDisplay"] as? String, "⌘⌥K")
        XCTAssertEqual(pluginMenuItem["keyEquivalent"] as? String, "k")

        let mgr = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let mgrScripts = try XCTUnwrap((mgr["activeDialog"] as? [String: Any])?["scriptPlugins"] as? [[String: Any]])
        let mgrRow = try XCTUnwrap(mgrScripts.first { ($0["id"] as? String) == "wave47Stamp" })
        XCTAssertEqual(mgrRow["shortcut"] as? String, "CTRL+ALT+K")
        XCTAssertEqual(mgrRow["shortcutDisplay"] as? String, "⌘⌥K")

        // Close `MANAGEPLUGINS` modal before sending keystroke
        _ = try session.command("cancelActiveDialog")

        // 5. Fire `⌘⌥K` via `localKeyMonitor` (`sendCanvasKeyDown`) -> Lobster plugin mutates cell `[0]`!
        let afterKey = try session.command("sendCanvasKeyDown", args: [
            "characters": "˚",
            "charactersIgnoringModifiers": "k",
            "keyCode": 40,
            "cmd": true,
            "opt": true,
            "useLocalMonitor": true
        ])
        XCTAssertEqual(afterKey["statusMessage"] as? String, "Wave47 Stamp OK")
        let cell0 = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(cell0["cellText"] as? String, "StampedByShortcut!", "Custom shortcut CTRL+ALT+K must dispatch Lobster script plugin")

        // 6. Verify `R100` unique rebinding:
        //    (a) Reassign `CTRL+ALT+K` to `BOLD` -> `pluginscript:wave47Stamp` loses `CTRL+ALT+K`
        _ = try session.command("setShortcut", args: ["id": "BOLD", "shortcut": "CTRL+ALT+K"])
        let checkReboundBold = try session.command("testShortcutEngine", args: [
            "key": "˚",
            "keyCode": 40,
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(checkReboundBold["resolvedCommand"] as? String, "BOLD")
        let scriptsAfterSteal = try XCTUnwrap(checkReboundBold["scriptPlugins"] as? [[String: Any]])
        let rowAfterSteal = try XCTUnwrap(scriptsAfterSteal.first { ($0["id"] as? String) == "wave47Stamp" })
        XCTAssertEqual(rowAfterSteal["shortcut"] as? String, "")

        //    (b) Reassign `BOLD`'s default `CTRL+B` to `pluginscript:wave47Stamp` -> plugin becomes sole owner!
        _ = try session.command("setShortcut", args: ["id": "BOLD", "shortcut": ""])
        _ = try session.command("setShortcut", args: ["id": "pluginscript:wave47Stamp", "shortcut": "CTRL+B"])
        let checkPluginStoleCmdB = try session.command("testShortcutEngine", args: [
            "key": "b",
            "keyCode": 11,
            "cmd": true
        ])
        XCTAssertEqual(checkPluginStoleCmdB["resolvedCommand"] as? String, "pluginscript:wave47Stamp")
        let custAfterSteal = try XCTUnwrap(checkPluginStoleCmdB["customizableCommands"] as? [[String: Any]])
        let boldEntry = try XCTUnwrap(custAfterSteal.first { ($0["id"] as? String) == "BOLD" })
        XCTAssertEqual(boldEntry["shortcut"] as? String, "", "R100: BOLD must lose CTRL+B when claimed by script plugin")

        // 7. Disabling the script plugin removes it from `CUSTKEY` & prevents shortcut dispatch
        _ = try session.command("toggleScriptPlugin", args: ["id": "wave47Stamp", "enabled": false])
        let checkDisabled = try session.command("testShortcutEngine", args: [
            "key": "b",
            "keyCode": 11,
            "cmd": true
        ])
        XCTAssertTrue(checkDisabled["resolvedCommand"] is NSNull, "Disabled script plugin must not capture keyboard shortcuts")
        let custWhenDisabled = try XCTUnwrap(checkDisabled["customizableCommands"] as? [[String: Any]])
        XCTAssertNil(custWhenDisabled.first { ($0["id"] as? String) == "pluginscript:wave47Stamp" })
    }
}
