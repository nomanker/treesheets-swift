import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 35 regression & E2E suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_SETPASSWORD` exact `"The passwords differ."` & cancel `"Password unchanged."` hygiene (`upstream/src/document.h:2514-2533`).
/// 2. `A_FILTERBYTAGS` exact `"There are no tags in this document."` + persisted `filtertags` pre-selection (`upstream/src/document.h:2940-2957`).
/// 3. `INCWIDTH*`/`DECWIDTH*`/`INCSIZE*`/`DECSIZE*`/`ZOOMIN`/`ZOOMOUT` exact status messages & vertical-thin `"nothing to resize"` guard (`upstream/src/document.h:1376-1436, 2692-2705`).
/// 4. `Save()` timed localized status `"Saved %s successfully (in %lld milliseconds)."` (`upstream/src/document.h:384-385`).
/// 5. `A_HELP_EXAMPLES` multi-file picker, `examplesDirectoryURL()`, and localized `"Please select example file(s) to load:"` (`upstream/src/document.h:2650-2658`).
final class Wave35UpstreamCppParityTests: XCTestCase {

    // MARK: - Headless Agent Harness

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

    private func builtAppBinaryURL() throws -> URL {
        let testBundleURL = Bundle(for: type(of: self)).bundleURL
        let buildDir = testBundleURL.deletingLastPathComponent()
        let direct = buildDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let parent = buildDir.deletingLastPathComponent().appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: parent.path) {
            return parent
        }
        throw XCTSkip("TreeSheetsApp executable not found next to test bundle at \(buildDir.path)")
    }

    private func launchHeadlessSession(
        userDataDir: URL,
        isolated: Bool = true
    ) throws -> RunningWorkbenchSession {
        let appURL = try builtAppBinaryURL()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointFile = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = appURL
        var launchArgs = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        if isolated {
            launchArgs.append("--isolated")
        }
        proc.arguments = launchArgs
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let deadline = Date().addingTimeInterval(15.0)
        var socketPath: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                XCTFail("TreeSheetsApp exited prematurely with status \(proc.terminationStatus)")
                break
            }
            if let text = try? String(contentsOf: endpointFile, encoding: .utf8) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, FileManager.default.fileExists(atPath: trimmed + ".token") {
                    socketPath = trimmed
                    break
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        guard let sock = socketPath else {
            proc.terminate()
            throw NSError(domain: "Wave35Tests", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless agent socket"])
        }
        let tokPath = sock + ".token"
        let token = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: tokPath, token: token)
    }

    // MARK: - 1. Core Unit Tests: FilterByTags & Resize/Zoom Status + Vertical Thin Guard

    func testFilterByTagsCoreExactErrorAndPersistedFilterTags() throws {
        // 1A. Document with no tags throws exact C++ `"There are no tags in this document."` (`document.h:2941`)
        let noTagDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        XCTAssertThrowsError(try noTagDoc.applyFilter(.tags(["Alpha"]))) { err in
            XCTAssertEqual(err.localizedDescription, "There are no tags in this document.")
        }
        XCTAssertThrowsError(try noTagDoc.applyFilter(.tag("Alpha"))) { err in
            XCTAssertEqual(err.localizedDescription, "There are no tags in this document.")
        }

        // 1B. Persisted `filterTags`, empty-selection no-op, and preservation across FILTEROFF (`document.h:2940-2957`)
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        sheet.setTag("Alpha", background: 0xffe0e0, foreground: 0xaa0000)
        sheet.setTag("Beta", background: 0xe0ffe0, foreground: 0x00aa00)
        sheet.setTag("Gamma", background: 0xe0e0ff, foreground: 0x0000aa)
        sheet.root.grid!.cells[0].text = "Alpha"
        sheet.root.grid!.cells[1].text = "Beta"
        sheet.root.grid!.cells[2].text = "Gamma"
        let doc = SheetDocument(doc: sheet)
        XCTAssertTrue(doc.filterTags.isEmpty)

        try doc.applyFilter(.tags(["Alpha", "Gamma"]))
        XCTAssertEqual(doc.filterTags, Set(["Alpha", "Gamma"]))
        XCTAssertEqual(doc.filtered, Set([[0], [2]]))

        // Empty selection must leave prior `filterTags` and `filtered` untouched (`wxGetSelectedChoices(...) <= 0`)
        try doc.applyFilter(.tags([]))
        XCTAssertEqual(doc.filterTags, Set(["Alpha", "Gamma"]))
        XCTAssertEqual(doc.filtered, Set([[0], [2]]))

        // Turning filter off clears `filtered` while keeping `filterTags` remembered for next dialog reopen
        try doc.applyFilter(.off)
        XCTAssertNil(doc.filtered)
        XCTAssertEqual(doc.filterTags, Set(["Alpha", "Gamma"]))
    }

    func testResizeAndZoomCoreStatusMessagesAndVerticalThinGuard() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        var sub = try Grid(cols: 1, rows: 1)
        sub.widths[0] = 60
        sub.cells[0].text = "Child"
        sheet.root.grid!.widths[0] = 80
        sheet.root.grid!.cells[0].text = "Parent"
        sheet.root.grid!.cells[0].grid = sub
        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion, recovery: false)

        func run(_ cmd: String) throws -> String {
            var captured = ""
            var opts = EditCommandOptions(message: { captured = $0 })
            let handled = try TreeSheetsEditCommands.execute(cmd, on: doc, options: &opts)
            XCTAssertTrue(handled, "Command \(cmd) must be handled")
            return captured
        }

        // 2A. Vertical thin selection (`w == 0, h == 1`): `"nothing to resize"`, zero dirty, zero undo (`document.h:1381-1399`)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        for cmd in ["INCWIDTH", "DECWIDTH", "INCWIDTHNH", "DECWIDTHNH"] {
            let msg = try run(cmd)
            XCTAssertEqual(msg, "nothing to resize", "\(cmd) on vertical thin selection must emit 'nothing to resize'")
            XCTAssertFalse(doc.dirty, "\(cmd) on vertical thin selection must not dirty document")
            XCTAssertFalse(doc.canUndo, "\(cmd) on vertical thin selection must not push undo")
            XCTAssertEqual(doc.doc.root.grid?.widths[0], 80)
        }

        // 2B. Horizontal thin selection (`w == 1, h == 0`): `selected.xs > 0` resizes width cleanly
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0))
        XCTAssertEqual(try run("INCWIDTH"), "Column width increased.")
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 85)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.widths[0], 65)
        XCTAssertEqual(try run("DECWIDTHNH"), "Column width decreased.")
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 80)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.widths[0], 65, "DECWIDTHNH must leave subgrid widths untouched")

        // 2C. Normal cell selection: INCWIDTHNH / INCSIZE / DECSIZE / INCSIZENH / DECSIZENH / ZOOMIN / ZOOMOUT
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(try run("INCWIDTHNH"), "Column width increased.")
        XCTAssertEqual(doc.doc.root.grid?.widths[0], 85)
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.widths[0], 65)

        XCTAssertEqual(try run("INCSIZE"), "Text size increased.")
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, -1)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, -1)
        XCTAssertEqual(try run("DECSIZENH"), "Text size decreased.")
        XCTAssertEqual(doc.doc.cell(at: [0])?.size, 0)
        XCTAssertEqual(doc.doc.cell(at: [0, 0])?.size, -1, "DECSIZENH must leave subgrid text size untouched")
        XCTAssertEqual(try run("INCSIZENH"), "Text size increased.")
        XCTAssertEqual(try run("DECSIZE"), "Text size decreased.")

        XCTAssertEqual(try run("ZOOMIN"), "Zoomed in.")
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(try run("ZOOMOUT"), "Zoomed out.")
        XCTAssertEqual(doc.doc.view, [])
    }

    // MARK: - 2. Headless E2E: `A_SETPASSWORD` Mismatch, Cancel, Empty & Localization

    func testSetPasswordDialogMismatchCancelEmptyAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave35-pw-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        // 2A. Open Set Password dialog & Cancel -> `"Password unchanged."` without dirtying (`document.h:2519`)
        let openedDlg = try session.command("SETPASSWORD")
        XCTAssertEqual((openedDlg["activeDialog"] as? [String: Any])?["kind"] as? String, "setPassword")

        let cancelledEN = try session.command("cancelSetPasswordDialog")
        XCTAssertTrue(cancelledEN["activeDialog"] is NSNull)
        XCTAssertEqual(cancelledEN["statusMessage"] as? String, "Password unchanged.")
        XCTAssertEqual(cancelledEN["dirty"] as? Bool, false)
        XCTAssertEqual(cancelledEN["canUndo"] as? Bool, false)
        XCTAssertEqual(cancelledEN["protected"] as? Bool, false)

        // 2B. Mismatch -> exact C++ `"The passwords differ."`, dialog stays open, no dirty/encryption (`document.h:2527`)
        _ = try session.command("SETPASSWORD")
        let mismatchEN = try session.command("submitSetPasswordDialog", args: ["password": "secret1", "confirm": "secret2"])
        XCTAssertEqual(mismatchEN["setPasswordError"] as? String, "The passwords differ.")
        XCTAssertEqual(mismatchEN["statusMessage"] as? String, "The passwords differ.")
        XCTAssertEqual((mismatchEN["activeDialog"] as? [String: Any])?["kind"] as? String, "setPassword")
        XCTAssertEqual(mismatchEN["dirty"] as? Bool, false)
        XCTAssertEqual(mismatchEN["protected"] as? Bool, false)

        // 2C. Localization in `zh_CN` and `zh_TW`
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let mismatchZH = try session.command("submitSetPasswordDialog", args: ["password": "a", "confirm": "b"])
        XCTAssertEqual(mismatchZH["setPasswordError"] as? String, "两次输入的密码不一致。")
        XCTAssertEqual(mismatchZH["statusMessage"] as? String, "两次输入的密码不一致。")
        let cancelZH = try session.command("cancelSetPasswordDialog")
        XCTAssertEqual(cancelZH["statusMessage"] as? String, "密码未更改。")
        XCTAssertEqual(cancelZH["dirty"] as? Bool, false)

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        _ = try session.command("SETPASSWORD")
        let mismatchTW = try session.command("submitSetPasswordDialog", args: ["password": "a", "confirm": "b"])
        XCTAssertEqual(mismatchTW["setPasswordError"] as? String, "兩次輸入的密碼不一致。")
        let cancelTW = try session.command("cancelSetPasswordDialog")
        XCTAssertEqual(cancelTW["statusMessage"] as? String, "密碼未變更。")

        // 2D. Empty password on unencrypted doc -> `"Password unchanged."` with zero dirtying (`document.h:2521-2522`)
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("SETPASSWORD")
        let emptyUnenc = try session.command("submitSetPasswordDialog", args: ["password": "", "confirm": ""])
        XCTAssertTrue(emptyUnenc["setPasswordError"] is NSNull)
        XCTAssertTrue(emptyUnenc["activeDialog"] is NSNull)
        XCTAssertEqual(emptyUnenc["statusMessage"] as? String, "Password unchanged.")
        XCTAssertEqual(emptyUnenc["dirty"] as? Bool, false)
        XCTAssertEqual(emptyUnenc["protected"] as? Bool, false)

        // 2E. Matching password -> encrypted transition; empty password -> unencrypted transition (`document.h:2531-2532`)
        _ = try session.command("SETPASSWORD")
        let setMatch = try session.command("submitSetPasswordDialog", args: ["password": "wave35-pw", "confirm": "wave35-pw"])
        XCTAssertTrue(setMatch["setPasswordError"] is NSNull)
        XCTAssertTrue(setMatch["activeDialog"] is NSNull)
        XCTAssertEqual(setMatch["statusMessage"] as? String, "The document will be encrypted when saved.")
        XCTAssertEqual(setMatch["dirty"] as? Bool, true)
        XCTAssertEqual(setMatch["protected"] as? Bool, true)

        _ = try session.command("SETPASSWORD")
        let cleared = try session.command("submitSetPasswordDialog", args: ["password": "", "confirm": ""])
        XCTAssertTrue(cleared["setPasswordError"] is NSNull)
        XCTAssertEqual(cleared["statusMessage"] as? String, "The document will be saved unencrypted.")
        XCTAssertEqual(cleared["protected"] as? Bool, false)
    }

    // MARK: - 3. Headless E2E: `A_FILTERBYTAGS` Exact Error & Persisted `filterTags` Pre-selection

    func testFilterByTagsExactErrorAndPersistedPreselectionE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave35-tags-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 3, "rows": 1])

        // 3A. Empty tags -> exact C++ `"There are no tags in this document."` in en / zh_CN / zh_TW (`document.h:2941`)
        let noTagsEN = try session.command("FILTERBYTAGS")
        XCTAssertTrue(noTagsEN["activeDialog"] is NSNull)
        XCTAssertEqual(noTagsEN["statusMessage"] as? String, "There are no tags in this document.")

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let noTagsZH = try session.command("FILTERBYTAGS")
        XCTAssertEqual(noTagsZH["statusMessage"] as? String, "此文档中没有标签。")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let noTagsTW = try session.command("FILTERBYTAGS")
        XCTAssertEqual(noTagsTW["statusMessage"] as? String, "此文件中沒有標籤。")

        // 3B. Add tags & verify initial preselected is empty, then persists across apply / FILTEROFF / cancel / empty submit
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha"])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("TAGADD")
        _ = try session.command("setCellText", args: ["path": [1], "text": "Beta"])
        _ = try session.command("selectCell", args: ["path": [1]])
        _ = try session.command("TAGADD")
        _ = try session.command("setCellText", args: ["path": [2], "text": "Gamma"])
        _ = try session.command("selectCell", args: ["path": [2]])
        _ = try session.command("TAGADD")

        let firstOpen = try session.command("FILTERBYTAGS")
        let firstDlg = try XCTUnwrap(firstOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(firstDlg["kind"] as? String, "filterByTag")
        XCTAssertEqual(firstDlg["prompt"] as? String, "Show cells with any of these tags:")
        XCTAssertEqual(firstDlg["preselected"] as? [String], [])

        // Apply `["Alpha", "Gamma"]`
        let applied = try session.command("submitFilterByTagsDialog", args: ["tags": ["Alpha", "Gamma"]])
        XCTAssertTrue(applied["activeDialog"] is NSNull)
        XCTAssertEqual(applied["filteredPaths"] as? [String], ["0", "2"])
        XCTAssertEqual(applied["filterTags"] as? [String], ["Alpha", "Gamma"])

        // Turn filter off, reopen dialog -> previously chosen tags MUST be pre-checked!
        _ = try session.command("FILTEROFF")
        let secondOpen = try session.command("FILTERBYTAGS")
        let secondDlg = try XCTUnwrap(secondOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(secondDlg["preselected"] as? [String], ["Alpha", "Gamma"])

        // Cancel leaves `filterTags` untouched
        let afterCancel = try session.command("cancelFilterByTagsDialog")
        XCTAssertTrue(afterCancel["activeDialog"] is NSNull)
        XCTAssertEqual(afterCancel["filterTags"] as? [String], ["Alpha", "Gamma"])

        // Re-apply and submit empty selection `[]` -> leaves active filter & `filterTags` untouched!
        _ = try session.command("submitFilterByTagsDialog", args: ["tags": ["Alpha", "Gamma"]])
        _ = try session.command("FILTERBYTAGS")
        let afterEmptySubmit = try session.command("submitFilterByTagsDialog", args: ["tags": []])
        XCTAssertTrue(afterEmptySubmit["activeDialog"] is NSNull)
        XCTAssertEqual(afterEmptySubmit["filterTags"] as? [String], ["Alpha", "Gamma"])
        XCTAssertEqual(afterEmptySubmit["filteredPaths"] as? [String], ["0", "2"])

        // Remove tag `"Gamma"` from document and reopen `FILTERBYTAGS` -> preselection pruned to valid tags only!
        _ = try session.command("FILTEROFF")
        _ = try session.command("selectCell", args: ["path": [2]])
        _ = try session.command("TAGREMOVE")
        let prunedOpen = try session.command("FILTERBYTAGS")
        let prunedDlg = try XCTUnwrap(prunedOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(prunedDlg["preselected"] as? [String], ["Alpha"])
    }

    // MARK: - 4. Headless E2E: Resize/Zoom Status Messages, Vertical-Thin Guard & Timed Save Status

    func testResizeZoomStatusAndTimedSaveStatusE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave35-resize-save-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        // 4A. Vertical thin selection on clean doc -> `"nothing to resize"`, no dirty, no undo (`document.h:1399`)
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 0, "h": 1])
        let thinIncEN = try session.command("INCWIDTH")
        XCTAssertEqual(thinIncEN["statusMessage"] as? String, "nothing to resize")
        XCTAssertEqual(thinIncEN["dirty"] as? Bool, false)
        XCTAssertEqual(thinIncEN["canUndo"] as? Bool, false)

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let thinDecZH = try session.command("DECWIDTHNH")
        XCTAssertEqual(thinDecZH["statusMessage"] as? String, "没有可调整大小的内容")
        XCTAssertEqual(thinDecZH["dirty"] as? Bool, false)
        XCTAssertEqual(thinDecZH["canUndo"] as? Bool, false)

        // 4B. Normal selection resize & zoom status messages in English and zh_CN
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("ENTERGRID")
        _ = try session.command("selectCell", args: ["path": [0]])

        XCTAssertEqual((try session.command("INCWIDTH"))["statusMessage"] as? String, "Column width increased.")
        XCTAssertEqual((try session.command("DECWIDTH"))["statusMessage"] as? String, "Column width decreased.")
        XCTAssertEqual((try session.command("INCWIDTHNH"))["statusMessage"] as? String, "Column width increased.")
        XCTAssertEqual((try session.command("DECWIDTHNH"))["statusMessage"] as? String, "Column width decreased.")
        XCTAssertEqual((try session.command("INCSIZE"))["statusMessage"] as? String, "Text size increased.")
        XCTAssertEqual((try session.command("DECSIZE"))["statusMessage"] as? String, "Text size decreased.")
        XCTAssertEqual((try session.command("INCSIZENH"))["statusMessage"] as? String, "Text size increased.")
        XCTAssertEqual((try session.command("DECSIZENH"))["statusMessage"] as? String, "Text size decreased.")
        XCTAssertEqual((try session.command("ZOOMIN"))["statusMessage"] as? String, "Zoomed in.")
        XCTAssertEqual((try session.command("ZOOMOUT"))["statusMessage"] as? String, "Zoomed out.")

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        XCTAssertEqual((try session.command("INCWIDTH"))["statusMessage"] as? String, "列宽已增大。")
        XCTAssertEqual((try session.command("DECWIDTH"))["statusMessage"] as? String, "列宽已减小。")
        XCTAssertEqual((try session.command("INCSIZE"))["statusMessage"] as? String, "文本大小已增大。")
        XCTAssertEqual((try session.command("DECSIZE"))["statusMessage"] as? String, "文本大小已减小。")
        XCTAssertEqual((try session.command("ZOOMIN"))["statusMessage"] as? String, "已放大。")
        XCTAssertEqual((try session.command("ZOOMOUT"))["statusMessage"] as? String, "已缩小。")

        // 4C. `Save()` timed localized status (`document.h:384-385`) in en, zh_CN, zh_TW, plus companion export error
        let saveURL = tempDir.appendingPathComponent("timed_sheet.cts")
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let savedEN = try session.command("saveFile", args: ["path": saveURL.path])
        let statusEN = (savedEN["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            statusEN.range(
                of: #"^Saved .+timed_sheet\.cts successfully \(in \d+ milliseconds\)\.$"#,
                options: .regularExpression
            ) != nil,
            "Expected exact C++ timed save status, got: \(statusEN)"
        )

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let savedZH = try session.command("saveFile")
        let statusZH = (savedZH["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            statusZH.range(
                of: #"^已成功保存 .+timed_sheet\.cts（用时 \d+ 毫秒）。$"#,
                options: .regularExpression
            ) != nil,
            "Expected zh_CN timed save status, got: \(statusZH)"
        )

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let savedTW = try session.command("saveFile")
        let statusTW = (savedTW["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            statusTW.range(
                of: #"^已成功儲存 .+timed_sheet\.cts（耗時 \d+ 毫秒）。$"#,
                options: .regularExpression
            ) != nil,
            "Expected zh_TW timed save status, got: \(statusTW)"
        )

        // Companion auto-export error preserved alongside timed save status
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let blockerHTMLDir = tempDir.appendingPathComponent("timed_sheet.html")
        try FileManager.default.createDirectory(at: blockerHTMLDir, withIntermediateDirectories: true)
        _ = try session.command("AUTOEXPORT_HTML_WITHOUT_IMAGES")
        let savedWithCompanionErr = try session.command("saveFile")
        let companionStatus = (savedWithCompanionErr["statusMessage"] as? String) ?? ""
        XCTAssertTrue(companionStatus.contains("successfully (in "), "Timed save status must remain present; got: \(companionStatus)")
        XCTAssertTrue(companionStatus.contains("Export failed"), "Companion export error must remain reported; got: \(companionStatus)")
    }

    // MARK: - 5. Headless E2E: `A_HELP_EXAMPLES` Multi-File Picker & `examplesDirectoryURL()`

    func testHelpExamplesMultiFilePickerAndExamplesDirectoryE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave35-examples-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        // 5A. `HELP_EXAMPLES` opens `.openExamplePicker` with multi-select support, `examples/` directory, and localized prompt
        let pickerEN = try session.command("HELP_EXAMPLES")
        let dlgEN = try XCTUnwrap(pickerEN["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgEN["kind"] as? String, "openExamplePicker")
        XCTAssertEqual(dlgEN["allowsMultipleSelection"] as? Bool, true)
        XCTAssertEqual(dlgEN["prompt"] as? String, "Please select example file(s) to load:")
        let examplesList = try XCTUnwrap(dlgEN["examples"] as? [String])
        XCTAssertGreaterThan(examplesList.count, 5)
        let examplesDirPath = try XCTUnwrap(dlgEN["examplesDirectory"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: examplesDirPath))

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let pickerZH = try session.command("HELP_EXAMPLES")
        let dlgZH = try XCTUnwrap(pickerZH["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgZH["prompt"] as? String, "请选择要加载的示例文件：")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let pickerTW = try session.command("HELP_EXAMPLES")
        let dlgTW = try XCTUnwrap(pickerTW["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgTW["prompt"] as? String, "請選擇要載入的範例檔案：")

        // 5B. Multi-file opening via `openExamples(names:)` opens all selected examples cleanly
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let afterMultiNames = try session.command("openExamples", args: ["names": ["sales.cts", "todo_calendar.cts"]])
        let tabsAfterNames = (afterMultiNames["tabFiles"] as? [String]) ?? []
        XCTAssertTrue(tabsAfterNames.contains("sales.cts"), "Expected sales.cts tab; got: \(tabsAfterNames)")
        XCTAssertTrue(tabsAfterNames.contains("todo_calendar.cts"), "Expected todo_calendar.cts tab; got: \(tabsAfterNames)")
        XCTAssertEqual(afterMultiNames["documentName"] as? String, "todo_calendar.cts")

        // 5C. Multi-file opening via `openExamples(paths:)` with real URLs in `examples/` + empty list no-op
        let examplesDirURL = URL(fileURLWithPath: examplesDirPath)
        let urlA = examplesDirURL.appendingPathComponent("sales.cts")
        let urlB = examplesDirURL.appendingPathComponent("expenses.cts")
        let countBeforeEmpty = (afterMultiNames["openCount"] as? Int) ?? 0
        let afterEmpty = try session.command("openExamples", args: ["paths": []])
        XCTAssertEqual(afterEmpty["openCount"] as? Int, countBeforeEmpty)

        if FileManager.default.fileExists(atPath: urlB.path) {
            let afterPaths = try session.command("openExamples", args: ["paths": [urlA.path, urlB.path]])
            let tabsAfterPaths = (afterPaths["tabFiles"] as? [String]) ?? []
            XCTAssertTrue(tabsAfterPaths.contains("expenses.cts"), "Expected expenses.cts opened from URL; got: \(tabsAfterPaths)")
            XCTAssertEqual(afterPaths["documentName"] as? String, "expenses.cts")
        }
    }
}
