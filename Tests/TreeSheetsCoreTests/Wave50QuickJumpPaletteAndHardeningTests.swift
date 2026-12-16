import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 50 (Golden Milestone) Core & Headless E2E tests covering:
/// 1. `quickJumpEntries(for:query:)`: `L0 · Overview` + pre-order subgrid indexing, evaluated formula titles,
///    localized `"Cell (%c, %r)"` fallback, folded flags, multi-token case-insensitive matching across `title`
///    and `breadcrumbTrail`, title-prefix priority with document-order tie-breaking, and `< 25ms` performance
///    on a multi-level 120+-subgrid sheet.
/// 2. `jumpToOutlinePath(_:in:)`: unfolding folded ancestor grids, deep `L0 -> L2` jump, lateral sibling `L2 -> L2`
///    jump, `L2 -> L0` Overview jump, preserving selection when already inside target path, invalid path safety,
///    `View` menu placement under `NEXTSIBLING`, zero-collision `CTRL+SHIFT+O` (`⌘⇧O`), `CUSTKEY` customization,
///    and `zh_CN` / `zh_TW` localization.
/// 3. Headless E2E `QUICKJUMP` dialog lifecycle: open -> inspect entries & localized labels -> filter ->
///    `jumpToOutlinePath` auto-closes dialog & restores canvas focus -> reopen & `dismissDialog` restores focus cleanly.
final class Wave50QuickJumpPaletteAndHardeningTests: XCTestCase {

    // MARK: - Hardened Headless App Session Helper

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

            let connectDeadline = Date().addingTimeInterval(0.25)
            var connectedFD: Int32 = -1
            var lastConnectErrno: Int32 = 0
            while true {
                let attemptFD = socket(AF_UNIX, SOCK_STREAM, 0)
                guard attemptFD >= 0 else {
                    throw NSError(domain: "AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
                }
                let rc = withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                        Darwin.connect(attemptFD, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                    }
                }
                if rc == 0 {
                    connectedFD = attemptFD
                    break
                }
                lastConnectErrno = errno
                Darwin.close(attemptFD)
                let isTransient = (lastConnectErrno == ECONNREFUSED || lastConnectErrno == ENOENT || lastConnectErrno == EAGAIN || lastConnectErrno == EINTR)
                if isTransient && Date() < connectDeadline {
                    usleep(10_000)
                    continue
                }
                throw NSError(
                    domain: "AgentClient",
                    code: Int(lastConnectErrno),
                    userInfo: [NSLocalizedDescriptionKey: "connect(\(socketPath)) failed (errno \(lastConnectErrno))"]
                )
            }
            let fd = connectedFD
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
        let bundleDir = Bundle(for: Wave50QuickJumpPaletteAndHardeningTests.self).bundleURL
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
                throw NSError(domain: "Wave50Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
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
            throw NSError(domain: "Wave50Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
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

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 1. Quick-Jump Indexing, Multi-Token Filtering, Prefix Ranking, Formula Titles & Performance

    func testQuickJumpEntriesIndexingFilteringRankingFormulaTitlesAndPerformanceE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave50-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build a rich multi-level sheet:
        // Root (2x3):
        //   [0] "Engineering" (L1) -> 2x2 subgrid:
        //       [0, 0] "Advanced Metal Shaders" (L2 subgrid, substring match for "metal")
        //       [0, 1] "Metal Renderer" (L2 subgrid, prefix match for "metal" -> must rank ahead of [0, 0]!)
        //       [0, 2] "Leaf Note" (leaf -> must NOT appear in Quick Jump entries)
        //       [0, 3] "Quick Jump" (L2 subgrid, folded = true)
        //   [1] "Budget" (L1) -> 2x1 subgrid:
        //       [1, 0] "Q4 Report" (L2 subgrid)
        //       [1, 1] "Metal Hardware Spend" (L2 subgrid, prefix match for "metal" after [0, 1] -> doc order tie!)
        //   [2] "" (empty title L1 at col=1, row=2 -> fallback "Cell (1, 2)") with 1x1 subgrid
        //   [3] Formula cell (type = 6, text = "SUM") with 2x1 children ["15", "27"] -> evaluated title "42"
        //   [4] "Plain Leaf" (no subgrid)
        //   [5] "Archive" (L1) with 1x1 subgrid
        var sheet = Sheet.makeEmpty(cols: 2, rows: 3)

        var engSub = try Grid(cols: 2, rows: 2)
        engSub.cells[0].text = "Advanced Metal Shaders"
        engSub.cells[0].grid = try Grid(cols: 2, rows: 1)
        engSub.cells[0].grid?.cells[0].text = "Pipeline"

        engSub.cells[1].text = "Metal Renderer"
        engSub.cells[1].grid = try Grid(cols: 3, rows: 2)
        engSub.cells[1].grid?.cells[0].text = "120Hz"

        engSub.cells[2].text = "Leaf Note" // No subgrid

        engSub.cells[3].text = "Quick Jump"
        var qjSub = try Grid(cols: 1, rows: 2)
        qjSub.folded = true
        qjSub.cells[0].text = "Spotlight"
        engSub.cells[3].grid = qjSub

        sheet.root.grid?.cells[0].text = "Engineering"
        sheet.root.grid?.cells[0].grid = engSub

        var budgetSub = try Grid(cols: 2, rows: 1)
        budgetSub.cells[0].text = "Q4 Report"
        budgetSub.cells[0].grid = try Grid(cols: 2, rows: 2)
        budgetSub.cells[0].grid?.cells[0].text = "Summary"

        budgetSub.cells[1].text = "Metal Hardware Spend"
        budgetSub.cells[1].grid = try Grid(cols: 1, rows: 1)
        budgetSub.cells[1].grid?.cells[0].text = "$4000"

        sheet.root.grid?.cells[1].text = "Budget"
        sheet.root.grid?.cells[1].grid = budgetSub

        // Empty-titled subgrid cell at idx 2 -> col=1, row=2 -> "Cell (1, 2)"
        sheet.root.grid?.cells[2].text = ""
        sheet.root.grid?.cells[2].grid = try Grid(cols: 1, rows: 1)
        sheet.root.grid?.cells[2].grid?.cells[0].text = "Untitled child"

        // Formula-titled subgrid cell at idx 3 -> =15+27 = "42"
        sheet.root.grid?.cells[3].type = 6
        sheet.root.grid?.cells[3].text = "=15+27"
        var formulaSub = try Grid(cols: 2, rows: 1)
        formulaSub.cells[0].text = "15"
        formulaSub.cells[1].text = "27"
        sheet.root.grid?.cells[3].grid = formulaSub

        sheet.root.grid?.cells[4].text = "Plain Leaf"

        sheet.root.grid?.cells[5].text = "Archive"
        sheet.root.grid?.cells[5].grid = try Grid(cols: 1, rows: 1)
        sheet.root.grid?.cells[5].grid?.cells[0].text = "Old"

        let outlineURL = tempDir.appendingPathComponent("outline-fixture.cts")
        try writeSheet(sheet, to: outlineURL)

        // Build a larger multi-level sheet (120 subgrids, 1,200+ cells) for < 25ms perf verification
        var perfSheet = Sheet.makeEmpty(cols: 10, rows: 2)
        for i in 0..<20 {
            perfSheet.root.grid?.cells[i].text = "Department \(i)"
            var l1 = try Grid(cols: 5, rows: 1)
            for j in 0..<5 {
                l1.cells[j].text = "Team \(i)-\(j)"
                var l2 = try Grid(cols: 5, rows: 2)
                for k in 0..<10 {
                    l2.cells[k].text = "Task \(i)-\(j)-\(k)"
                }
                l1.cells[j].grid = l2
            }
            perfSheet.root.grid?.cells[i].grid = l1
        }
        let perfURL = tempDir.appendingPathComponent("outline-perf.cts")
        try writeSheet(perfSheet, to: perfURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": outlineURL.path])

        // 1. Empty query: verify L0 Overview + exact pre-order subgrids (leaves excluded), metadata & formula title
        let allRes = try session.command("quickJumpEntries", args: ["query": ""])
        let allEntries = try XCTUnwrap(allRes["entries"] as? [[String: Any]])
        // Expected entries in exact pre-order:
        // [] (Overview), [0] (Engineering), [0,0], [0,1], [0,3], [1] (Budget), [1,0], [1,1], [2] (Cell (1, 2)), [3] (42), [5] (Archive)
        let allPaths = allEntries.compactMap { $0["path"] as? [Int] }
        XCTAssertEqual(allPaths, [[], [0], [0, 0], [0, 1], [0, 3], [1], [1, 0], [1, 1], [2], [3], [5]])

        // Verify L0 Overview entry
        XCTAssertEqual(allEntries[0]["depth"] as? Int, 0)
        XCTAssertEqual(allEntries[0]["title"] as? String, "Overview")
        XCTAssertEqual(allEntries[0]["breadcrumbTrail"] as? String, "Overview")
        XCTAssertEqual(allEntries[0]["childCount"] as? Int, 6)
        XCTAssertEqual(allEntries[0]["isCurrentView"] as? Bool, true)
        XCTAssertEqual(allEntries[0]["isFolded"] as? Bool, false)

        // Verify Metal Renderer L2 entry
        let metalRenderer = try XCTUnwrap(allEntries.first { ($0["path"] as? [Int]) == [0, 1] })
        XCTAssertEqual(metalRenderer["depth"] as? Int, 2)
        XCTAssertEqual(metalRenderer["title"] as? String, "Metal Renderer")
        XCTAssertEqual(metalRenderer["breadcrumbTrail"] as? String, "Overview › Engineering › Metal Renderer")
        XCTAssertEqual(metalRenderer["childCount"] as? Int, 6) // 3x2
        XCTAssertEqual(metalRenderer["isCurrentView"] as? Bool, false)

        // Verify folded badge metadata on [0, 3]
        let foldedEntry = try XCTUnwrap(allEntries.first { ($0["path"] as? [Int]) == [0, 3] })
        XCTAssertEqual(foldedEntry["isFolded"] as? Bool, true)
        XCTAssertEqual(foldedEntry["title"] as? String, "Quick Jump")

        // Verify empty-title fallback "Cell (1, 2)" on [2]
        let emptyEntry = try XCTUnwrap(allEntries.first { ($0["path"] as? [Int]) == [2] })
        XCTAssertEqual(emptyEntry["title"] as? String, "Cell (1, 2)")
        XCTAssertEqual(emptyEntry["breadcrumbTrail"] as? String, "Overview › Cell (1, 2)")

        // Verify evaluated formula title ("42") on [3]
        let formulaEntry = try XCTUnwrap(allEntries.first { ($0["path"] as? [Int]) == [3] })
        XCTAssertEqual(formulaEntry["title"] as? String, "42", "Formula subgrid cell must display evaluated result in Quick Jump")

        // 2. Prefix priority + document-order tie-breaking for query "metal"
        // Prefix matches: [0, 1] ("Metal Renderer") and [1, 1] ("Metal Hardware Spend") -> preserved in doc order!
        // Substring match: [0, 0] ("Advanced Metal Shaders") -> ranked AFTER prefix matches!
        let metalRes = try session.command("quickJumpEntries", args: ["query": "metal"])
        let metalPaths = (metalRes["entries"] as? [[String: Any]])?.compactMap { $0["path"] as? [Int] }
        XCTAssertEqual(metalPaths, [[0, 1], [1, 1], [0, 0]], "Prefix title matches must rank before substring title matches, preserving document order on ties")

        // 3. Case-insensitive multi-token matching across breadcrumbTrail + title
        let multiTokenRes = try session.command("quickJumpEntries", args: ["query": "BUDGET metal"])
        let multiTokenPaths = (multiTokenRes["entries"] as? [[String: Any]])?.compactMap { $0["path"] as? [Int] }
        XCTAssertEqual(multiTokenPaths, [[1, 1]], "Multi-token query must match across breadcrumbTrail and title")

        let engQuickRes = try session.command("quickJumpEntries", args: ["query": "eng jump"])
        let engQuickPaths = (engQuickRes["entries"] as? [[String: Any]])?.compactMap { $0["path"] as? [Int] }
        XCTAssertEqual(engQuickPaths, [[0, 3]])

        // 4. Unmatched query returns empty list
        let noneRes = try session.command("quickJumpEntries", args: ["query": "nonexistent-xyz-token"])
        XCTAssertEqual(noneRes["entryCount"] as? Int, 0)

        // 5. Performance check (< 25ms) on multi-level 121-entry sheet (20 L1 + 100 L2 + L0)
        _ = try session.command("openFile", args: ["path": perfURL.path])
        let perfAll = try session.command("quickJumpEntries", args: ["query": ""])
        XCTAssertEqual(perfAll["entryCount"] as? Int, 121)
        let perfAllMs = try XCTUnwrap(perfAll["elapsedMs"] as? Double)
        XCTAssertLessThan(perfAllMs, 25.0, "Indexing 121 multi-level subgrids must complete well under 25ms (got \(perfAllMs)ms)")

        let perfFiltered = try session.command("quickJumpEntries", args: ["query": "department 17 team 4"])
        XCTAssertEqual(perfFiltered["entryCount"] as? Int, 1)
        let perfFilteredMs = try XCTUnwrap(perfFiltered["elapsedMs"] as? Double)
        XCTAssertLessThan(perfFilteredMs, 25.0, "Filtering 121 multi-level subgrids must complete well under 25ms (got \(perfFilteredMs)ms)")
    }

    // MARK: - 2. jumpToOutlinePath Unfolding, Deep/Lateral/Overview Jumps, Menus, Zero-Collision Shortcut, CUSTKEY & Localization

    func testJumpToOutlinePathUnfoldsAncestorsMenusShortcutsCustkeyAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave50-jump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 2x1 root:
        //   [0] "Branch A" (folded L1!) -> 2x1 subgrid:
        //       [0, 0] "Leaf A0" (no subgrid)
        //       [0, 1] "Deep A1" (folded L2!) -> 2x1 subgrid ["A1-0", "A1-1"]
        //   [1] "Branch B" (L1) -> 2x1 subgrid:
        //       [1, 0] "Deep B0" (L2) -> 2x1 subgrid ["B0-0", "B0-1"]
        //       [1, 1] "Deep B1" (L2) -> 2x1 subgrid ["B1-0", "B1-1"]
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)

        var branchA = try Grid(cols: 2, rows: 1)
        branchA.folded = true
        branchA.cells[0].text = "Leaf A0"
        branchA.cells[1].text = "Deep A1"
        var deepA1 = try Grid(cols: 2, rows: 1)
        deepA1.folded = true
        deepA1.cells[0].text = "A1-0"
        deepA1.cells[1].text = "A1-1"
        branchA.cells[1].grid = deepA1

        sheet.root.grid?.cells[0].text = "Branch A"
        sheet.root.grid?.cells[0].grid = branchA

        var branchB = try Grid(cols: 2, rows: 1)
        branchB.cells[0].text = "Deep B0"
        var deepB0 = try Grid(cols: 2, rows: 1)
        deepB0.cells[0].text = "B0-0"
        deepB0.cells[1].text = "B0-1"
        branchB.cells[0].grid = deepB0

        branchB.cells[1].text = "Deep B1"
        var deepB1 = try Grid(cols: 2, rows: 1)
        deepB1.cells[0].text = "B1-0"
        deepB1.cells[1].text = "B1-1"
        branchB.cells[1].grid = deepB1

        sheet.root.grid?.cells[1].text = "Branch B"
        sheet.root.grid?.cells[1].grid = branchB

        let jumpURL = tempDir.appendingPathComponent("jump-fixture.cts")
        try writeSheet(sheet, to: jumpURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        // Confirm SpatialGatherTransitionPlugin stays #1 default transition plugin
        let bootState = try session.command("getState")
        XCTAssertEqual(bootState["hierarchyTransitionPluginID"] as? String, "spatialGather")
        XCTAssertEqual((bootState["transitionPluginIDs"] as? [String])?.first, "spatialGather")

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": jumpURL.path])

        // Verify View menu placement (right under NEXTSIBLING) & live enablement at root
        let rawMenus = try session.getMenus()
        let viewMenu = try XCTUnwrap(rawMenus.first { ($0["title"] as? String) == "View" })
        let viewItems = try XCTUnwrap(viewMenu["items"] as? [[String: Any]])
        let viewIDs = viewItems.compactMap { $0["id"] as? String }
        let nextSibIdx = try XCTUnwrap(viewIDs.firstIndex(of: "NEXTSIBLING"))
        XCTAssertEqual(viewIDs[nextSibIdx + 1], "QUICKJUMP", "QUICKJUMP must appear right under NEXTSIBLING in View menu")

        let flatMenus = flattenMenus(rawMenus)
        XCTAssertEqual(flatMenus["QUICKJUMP"]?["title"] as? String, "Quick Jump to Subgrid…")
        XCTAssertEqual(flatMenus["QUICKJUMP"]?["enabled"] as? Bool, true, "QUICKJUMP must be enabled whenever a document is open")
        XCTAssertEqual(flatMenus["QUICKJUMP"]?["shortcut"] as? String, "CTRL+SHIFT+O")

        // Audit CTRL+SHIFT+O (⌘⇧O) zero collisions across defaultShortcuts & CUSTKEY exposure
        let scAudit = try session.command("testShortcutEngine", args: [
            "key": "o",
            "code": "KeyO",
            "cmd": true,
            "opt": false,
            "shift": true
        ])
        let defaults = try XCTUnwrap(scAudit["defaultShortcuts"] as? [String: String])
        XCTAssertEqual(defaults["QUICKJUMP"], "CTRL+SHIFT+O")
        XCTAssertEqual(scAudit["computedShortcut"] as? String, "CTRL+SHIFT+O")
        XCTAssertEqual(scAudit["resolvedCommand"] as? String, "QUICKJUMP")

        var seenCombos: [String: String] = [:]
        for (cmdID, combo) in defaults {
            let norm = combo.uppercased()
            if let existing = seenCombos[norm] {
                XCTFail("Shortcut collision on \(norm) between \(existing) and \(cmdID)")
            }
            seenCombos[norm] = cmdID
        }

        let custList = try XCTUnwrap(scAudit["customizableCommands"] as? [[String: Any]])
        XCTAssertTrue(custList.contains { ($0["id"] as? String) == "QUICKJUMP" }, "QUICKJUMP must be customizable in CUSTKEY")

        // Verify Branch A ([0]) and Deep A1 ([0, 1]) start folded
        let preEntries = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ""]))["entries"] as? [[String: Any]])
        XCTAssertEqual(preEntries.first { ($0["path"] as? [Int]) == [0] }?["isFolded"] as? Bool, true)
        XCTAssertEqual(preEntries.first { ($0["path"] as? [Int]) == [0, 1] }?["isFolded"] as? Bool, true)

        // Jump deep L0 -> L2 ([0, 1]): must unfold folded ancestors [0] and [0, 1] and select (0, 0) of [0, 1]
        let deepJump = try session.command("jumpToOutlinePath", args: ["path": [0, 1]])
        XCTAssertEqual(deepJump["jumped"] as? Bool, true)
        XCTAssertEqual(deepJump["view"] as? [Int], [0, 1])
        let deepSel = try XCTUnwrap(deepJump["selection"] as? [String: Any])
        XCTAssertEqual(deepSel["grid"] as? [Int], [0, 1])
        XCTAssertEqual(deepSel["x"] as? Int, 0)
        XCTAssertEqual(deepSel["y"] as? Int, 0)

        let postUnfoldEntries = try XCTUnwrap((try session.command("quickJumpEntries", args: ["query": ""]))["entries"] as? [[String: Any]])
        XCTAssertEqual(postUnfoldEntries.first { ($0["path"] as? [Int]) == [0] }?["isFolded"] as? Bool, false, "Folded ancestor [0] must be unfolded on jump")
        XCTAssertEqual(postUnfoldEntries.first { ($0["path"] as? [Int]) == [0, 1] }?["isFolded"] as? Bool, false, "Target [0, 1] must be unfolded on jump")
        XCTAssertEqual(postUnfoldEntries.first { ($0["path"] as? [Int]) == [0, 1] }?["isCurrentView"] as? Bool, true)

        // Jump laterally from L2 [0, 1] -> L2 [1, 0], then sibling L2 [1, 0] -> L2 [1, 1]
        let crossJump = try session.command("jumpToOutlinePath", args: ["path": [1, 0]])
        XCTAssertEqual(crossJump["jumped"] as? Bool, true)
        XCTAssertEqual(crossJump["view"] as? [Int], [1, 0])

        let sibJump = try session.command("jumpToOutlinePath", args: ["path": [1, 1]])
        XCTAssertEqual(sibJump["jumped"] as? Bool, true)
        XCTAssertEqual(sibJump["view"] as? [Int], [1, 1])

        // Move selection to (1, 0) inside [1, 1], then jump to L0 Overview ([]) -> selection inside [1, 1] is already inside [], so preserved!
        _ = try session.command("selectCell", args: ["path": "1.1.1"])
        let overviewJump = try session.command("jumpToOutlinePath", args: ["path": [Int]()])
        XCTAssertEqual(overviewJump["jumped"] as? Bool, true)
        XCTAssertEqual(overviewJump["view"] as? [Int], [])
        let overviewSel = try XCTUnwrap(overviewJump["selection"] as? [String: Any])
        XCTAssertEqual(overviewSel["grid"] as? [Int], [1, 1], "Jumping to ancestor view [] must preserve existing selection inside []")
        XCTAssertEqual(overviewSel["x"] as? Int, 1)

        // Invalid path (leaf cell [0, 0] with no subgrid, or out-of-bounds [99]) -> safe no-op returning false
        let leafJump = try session.command("jumpToOutlinePath", args: ["path": [0, 0]])
        XCTAssertEqual(leafJump["jumped"] as? Bool, false)
        XCTAssertEqual(leafJump["view"] as? [Int], [])

        let oobJump = try session.command("jumpToOutlinePath", args: ["path": [99]])
        XCTAssertEqual(oobJump["jumped"] as? Bool, false)
        XCTAssertEqual(oobJump["view"] as? [Int], [])

        // CUSTKEY customization: rebind QUICKJUMP to CTRL+ALT+J and verify resolution & menu sync
        let rebound = try session.command("setShortcut", args: ["id": "QUICKJUMP", "shortcut": "CTRL+ALT+J"])
        XCTAssertEqual(rebound["effectiveShortcut"] as? String, "CTRL+ALT+J")
        let resolvedCustom = try session.command("testShortcutEngine", args: [
            "key": "j",
            "code": "KeyJ",
            "cmd": true,
            "opt": true,
            "shift": false
        ])
        XCTAssertEqual(resolvedCustom["resolvedCommand"] as? String, "QUICKJUMP")
        let reboundMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(reboundMenus["QUICKJUMP"]?["shortcut"] as? String, "CTRL+ALT+J")

        // Verify zh_CN localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhCNMenus["QUICKJUMP"]?["title"] as? String, "快速跳转至子网格…")
        let zhCNDialog = try XCTUnwrap((try session.command("QUICKJUMP"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNDialog["title"] as? String, "快速跳转至子网格…")
        XCTAssertEqual(zhCNDialog["placeholder"] as? String, "跳转到子网格或章节…")
        XCTAssertEqual(zhCNDialog["emptyMessage"] as? String, "没有匹配的子网格。")
        XCTAssertEqual(zhCNDialog["currentBadge"] as? String, "当前")
        XCTAssertEqual(zhCNDialog["foldedBadge"] as? String, "已折叠")
        _ = try session.command("dismissDialog")

        // Verify zh_TW localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhTWMenus["QUICKJUMP"]?["title"] as? String, "快速跳轉至子網格…")
        let zhTWDialog = try XCTUnwrap((try session.command("QUICKJUMP"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWDialog["title"] as? String, "快速跳轉至子網格…")
        XCTAssertEqual(zhTWDialog["placeholder"] as? String, "跳轉到子網格或章節…")
        XCTAssertEqual(zhTWDialog["emptyMessage"] as? String, "沒有相符的子網格。")
        XCTAssertEqual(zhTWDialog["currentBadge"] as? String, "目前")
        XCTAssertEqual(zhTWDialog["foldedBadge"] as? String, "已摺疊")
        _ = try session.command("dismissDialog")
    }

    // MARK: - 3. Headless E2E QUICKJUMP Dialog Open -> Filter -> Jump -> Close & Focus Restore

    func testQuickJumpDialogLifecycleFilterJumpCloseAndFocusRestoreE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave50-dialog-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Product"
        var productSub = try Grid(cols: 2, rows: 1)
        productSub.cells[0].text = "Roadmap"
        productSub.cells[0].grid = try Grid(cols: 1, rows: 1)
        productSub.cells[0].grid?.cells[0].text = "Wave 50 Golden Milestone"
        productSub.cells[1].text = "Metrics"
        productSub.cells[1].grid = try Grid(cols: 1, rows: 1)
        productSub.cells[1].grid?.cells[0].text = "120Hz"
        sheet.root.grid?.cells[0].grid = productSub

        sheet.root.grid?.cells[1].text = "Design"
        var designSub = try Grid(cols: 1, rows: 1)
        designSub.cells[0].text = "Spotlight UI"
        sheet.root.grid?.cells[1].grid = designSub

        let dialogURL = tempDir.appendingPathComponent("dialog-fixture.cts")
        try writeSheet(sheet, to: dialogURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": dialogURL.path])

        // 1. Open QUICKJUMP dialog via workbench command
        let opened = try session.command("QUICKJUMP")
        let dlg = try XCTUnwrap(opened["activeDialog"] as? [String: Any], "QUICKJUMP must present activeDialog")
        XCTAssertEqual(dlg["id"] as? String, "quickJump")
        XCTAssertEqual(dlg["kind"] as? String, "quickJump")
        XCTAssertEqual(dlg["title"] as? String, "Quick Jump to Subgrid…")
        XCTAssertEqual(dlg["placeholder"] as? String, "Jump to subgrid or section…")
        XCTAssertEqual(dlg["entryCount"] as? Int, 5) // Overview, Product, Roadmap, Metrics, Design

        // 2. Filter while dialog is open
        let filtered = try session.command("quickJumpEntries", args: ["query": "product road"])
        let filteredEntries = try XCTUnwrap(filtered["entries"] as? [[String: Any]])
        XCTAssertEqual(filteredEntries.count, 1)
        let targetPath = try XCTUnwrap(filteredEntries.first?["path"] as? [Int])
        XCTAssertEqual(targetPath, [0, 0])

        let focusBeforeJump = (filtered["canvasFocusRequestCount"] as? Int) ?? 0

        // 3. Jump via jumpToOutlinePath -> must auto-close dialog, navigate view, and restore focus to MetalCanvasView
        let afterJump = try session.command("jumpToOutlinePath", args: ["path": targetPath])
        XCTAssertEqual(afterJump["jumped"] as? Bool, true)
        XCTAssertTrue(afterJump["activeDialog"] is NSNull, "jumpToOutlinePath must close active QUICKJUMP dialog")
        XCTAssertEqual(afterJump["view"] as? [Int], [0, 0])
        let focusAfterJump = (afterJump["canvasFocusRequestCount"] as? Int) ?? 0
        XCTAssertGreaterThan(focusAfterJump, focusBeforeJump, "jumpToOutlinePath must restore focus cleanly to MetalCanvasView")

        // 4. Reopen QUICKJUMP and cancel via dismissDialog (Esc path) -> view unchanged, dialog closed, focus restored
        let reopened = try session.command("QUICKJUMP")
        let reopenedDlg = try XCTUnwrap(reopened["activeDialog"] as? [String: Any])
        XCTAssertEqual(reopenedDlg["kind"] as? String, "quickJump")
        let focusBeforeDismiss = (reopened["canvasFocusRequestCount"] as? Int) ?? 0

        let afterDismiss = try session.command("dismissDialog")
        XCTAssertTrue(afterDismiss["activeDialog"] is NSNull, "dismissDialog must close QUICKJUMP dialog")
        XCTAssertEqual(afterDismiss["view"] as? [Int], [0, 0], "Dismissing QUICKJUMP must leave current view unchanged")
        let focusAfterDismiss = (afterDismiss["canvasFocusRequestCount"] as? Int) ?? 0
        XCTAssertGreaterThan(focusAfterDismiss, focusBeforeDismiss, "Dismissing QUICKJUMP must restore canvas focus")
    }
}
