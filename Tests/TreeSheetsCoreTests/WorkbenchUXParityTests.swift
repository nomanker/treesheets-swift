import CoreGraphics
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

final class WorkbenchUXParityTests: XCTestCase {

    // MARK: - Child App Process & Unix Socket Harness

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
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            repoRoot.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(
        userDataDir: URL,
        isolated: Bool = false,
        minimizedCLI: Bool = false,
        files: [URL] = []
    ) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointMarker.path)"
        ]
        if isolated {
            args.insert("--isolated", at: 0)
        }
        if minimizedCLI {
            args.append("-m")
        }
        args.append(contentsOf: files.map(\.path))
        proc.arguments = args
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var resolvedSockPath: String? = nil
        var resolvedToken: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                XCTFail("TreeSheetsApp exited prematurely with status \(proc.terminationStatus)")
                break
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
            usleep(30_000)
        }

        let finalSock = try XCTUnwrap(resolvedSockPath, "Timed out waiting for Agent Unix socket at \(expectedSockPath)")
        let finalToken = try XCTUnwrap(resolvedToken, "Timed out waiting for 32-hex auth token")
        return RunningWorkbenchSession(
            process: proc,
            socketPath: finalSock,
            tokenPath: finalSock + ".token",
            token: finalToken
        )
    }

    private func makeSingleCellCTS(_ value: String) throws -> Data {
        var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 80)
        s.root.modifyCell(at: [0]) { $0.text = value }
        return try TreeSheetsCTS.writeCTS(s)
    }

    private func makeNestedTabFixtureCTS(_ name: String) throws -> Data {
        var s = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 90)
        var sub1 = try Grid(cols: 1, rows: 1, defaultWidth: 90)
        var sub2 = try Grid(cols: 1, rows: 1, defaultWidth: 90)
        sub2.cells[0].text = "Detail"
        sub1.cells[0].text = "\(name) notes"
        sub1.cells[0].grid = sub2
        s.root.modifyCell(at: [0]) {
            $0.text = name
            $0.grid = sub1
        }
        return try TreeSheetsCTS.writeCTS(s)
    }

    // MARK: - 1. `desktop-window.ts` Full Window Lifecycle, `MINCLOSE`, `SAVEDISMISS`, Cancel-Safe Recovery & `GLOBALKEY`

    func testDesktopWindowLifecycleMinimizeOnCloseSaveOnDismissCancelSafeRecoveryAndGlobalHotKey() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-win-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let firstURL = tempDir.appendingPathComponent("first.cts").standardizedFileURL
        let secondURL = tempDir.appendingPathComponent("second.cts").standardizedFileURL
        try makeSingleCellCTS("A").write(to: firstURL)
        try makeSingleCellCTS("B").write(to: secondURL)

        // --- Launch 1: `-m` CLI minimized flag, `MINCLOSE`, `SAVEDISMISS` with in-progress `=1+2` formula, untitled dirty tab & cancel-safe recovery ---
        do {
            let session = try launchSession(
                userDataDir: profileDir,
                isolated: false,
                minimizedCLI: true,
                files: [firstURL, secondURL]
            )
            defer { session.terminateAndWait() }

            // 1. `-m` starts minimized for THIS launch without overwriting persisted `STARTMINIMIZED` preference
            let initial = try session.command("getState")
            XCTAssertEqual(initial["windowMinimized"] as? Bool, true)
            let initPrefs = try XCTUnwrap(initial["preferences"] as? [String: Bool])
            XCTAssertEqual(initPrefs["STARTMINIMIZED"], false)

            let restored = try session.command("windowRestore")
            XCTAssertEqual(restored["windowMinimized"] as? Bool, false)

            // 2. Enable `MINCLOSE`, `SAVEDISMISS`, `STARTMINIMIZED`, disable `AUTOSAVE`, and test `GLOBALKEY` registration + toggle
            _ = try session.command("setPreference", args: ["id": "AUTOSAVE", "value": false])
            _ = try session.command("setPreference", args: ["id": "SAVEDISMISS", "value": true])
            _ = try session.command("setPreference", args: ["id": "MINCLOSE", "value": true])
            _ = try session.command("setPreference", args: ["id": "STARTMINIMIZED", "value": true])

            let afterGlobalOn = try session.command("setPreference", args: ["id": "GLOBALKEY", "value": true])
            let hkRegistered = (afterGlobalOn["globalHotKeyRegistered"] as? Bool) ?? false
            if !hkRegistered {
                XCTAssertTrue(
                    (afterGlobalOn["statusMessage"] as? String ?? "").contains("Ctrl+Alt+Shift+Space"),
                    "Expected status message mentioning Ctrl+Alt+Shift+Space when hotkey registration is unavailable"
                )
            }
            let afterGlobalTrigger1 = try session.command("triggerGlobalHotKey")
            XCTAssertEqual(afterGlobalTrigger1["windowMinimized"] as? Bool, true)
            let afterGlobalTrigger2 = try session.command("triggerGlobalHotKey")
            XCTAssertEqual(afterGlobalTrigger2["windowMinimized"] as? Bool, false)

            let afterGlobalOff = try session.command("setPreference", args: ["id": "GLOBALKEY", "value": false])
            XCTAssertEqual(afterGlobalOff["globalHotKeyRegistered"] as? Bool, false)

            // 3. Begin in-progress inline formula edit `=1+2` with caret at index 2 on `first.cts`, then click red close button (`MINCLOSE` + `SAVEDISMISS`)!
            _ = try session.command("activateTab", args: ["path": firstURL.path])
            let inlineState = try session.command("setInlineEdit", args: [
                "path": "0",
                "text": "=1+2",
                "caretStart": 2,
                "caretEnd": 2
            ])
            XCTAssertEqual(inlineState["isEditing"] as? Bool, true)

            let afterCloseBox1 = try session.command("windowCloseButton")
            XCTAssertEqual(afterCloseBox1["windowMinimized"] as? Bool, true)

            // Disk `.cts` MUST have `=1+2` saved with `type == 6` (formula), while in-memory inline editor & caret `(2, 2)` remain untouched!
            let savedFirstDuringEdit = try TreeSheetsCTS.readCTS(Data(contentsOf: firstURL))
            XCTAssertEqual(savedFirstDuringEdit.cell(at: [0])?.text, "=1+2")
            XCTAssertEqual(savedFirstDuringEdit.cell(at: [0])?.type, 6)

            let afterUnminimize = try session.command("windowRestore")
            XCTAssertEqual(afterUnminimize["isEditing"] as? Bool, true)
            XCTAssertEqual(afterUnminimize["editingText"] as? String, "=1+2")
            let caretDict = try XCTUnwrap(afterUnminimize["editingCaret"] as? [String: Any])
            XCTAssertEqual(caretDict["start"] as? Int, 2)
            XCTAssertEqual(caretDict["end"] as? Int, 2)

            // 4. Commit `"A written on minimize"`, edit `second.cts` to `"B written on minimize"`, and add a dirty untitled tab `"Untitled work"`
            _ = try session.command("editText", args: ["path": "0", "text": "A written on minimize"])
            _ = try session.command("activateTab", args: ["path": secondURL.path])
            _ = try session.command("editText", args: ["path": "0", "text": "B written on minimize"])
            _ = try session.command("NEW")
            let untitledEdited = try session.command("editText", args: ["path": "0", "text": "Untitled work"])
            XCTAssertEqual(untitledEdited["openCount"] as? Int, 3)
            XCTAssertEqual(untitledEdited["dirty"] as? Bool, true)

            // Minimize via red close button: both named `.cts` files write to disk, untitled dirty tab stays unprompted in memory!
            let afterCloseBox2 = try session.command("windowCloseButton")
            XCTAssertEqual(afterCloseBox2["windowMinimized"] as? Bool, true)
            XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: firstURL)).cell(at: [0])?.text, "A written on minimize")
            XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: secondURL)).cell(at: [0])?.text, "B written on minimize")
            XCTAssertEqual(afterCloseBox2["openCount"] as? Int, 3)
            XCTAssertEqual(afterCloseBox2["dirty"] as? Bool, true)

            // 5. `⌘Q` (`requestQuit`) brings minimized window back into view to prompt for untitled dirty tab; `Cancel` aborts termination!
            let quitCanceled = try session.command("requestQuit", args: ["responses": ["cancel"]])
            XCTAssertEqual(quitCanceled["quitConfirmed"] as? Bool, false)
            XCTAssertEqual(quitCanceled["windowMinimized"] as? Bool, false)
            XCTAssertEqual(quitCanceled["openCount"] as? Int, 3)

            // Close untitled dirty tab with `discard` -> 2 named tabs remain
            let afterCloseUntitled = try session.command("closeTab", args: ["response": "discard"])
            XCTAssertEqual(afterCloseUntitled["openCount"] as? Int, 2)

            // 6. Disable `SAVEDISMISS`, dirty both named tabs, write recovery copies, and verify cancel-safe recovery preservation!
            _ = try session.command("setPreference", args: ["id": "SAVEDISMISS", "value": false])
            _ = try session.command("activateTab", args: ["path": firstURL.path])
            _ = try session.command("editText", args: ["path": "0", "text": "Unsaved A"])
            _ = try session.command("activateTab", args: ["path": secondURL.path])
            _ = try session.command("editText", args: ["path": "0", "text": "Unsaved B"])
            _ = try session.command("checkAutoSaveRecovery")

            let recoveryDir = profileDir.appendingPathComponent("recovery")
            let recFilesBefore = try FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
            XCTAssertEqual(recFilesBefore.count, 2, "Expected 2 recovery copies before quit prompt")

            // User clicks `Discard` on tab 1, then `Cancel` on tab 2 -> BOTH recovery files MUST remain intact!
            let abortedMultiQuit = try session.command("requestQuit", args: ["responses": ["discard", "cancel"]])
            XCTAssertEqual(abortedMultiQuit["quitConfirmed"] as? Bool, false)
            let recFilesAfterCancel = try FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)
            XCTAssertEqual(recFilesAfterCancel.count, 2, "Cancel during multi-tab quit must preserve all recovery files!")
            XCTAssertEqual(abortedMultiQuit["openCount"] as? Int, 2)

            // User confirms `Discard` on both tabs with `terminate: true` -> recovery files cleaned up & app exits!
            _ = try session.command("activateTab", args: ["path": firstURL.path])
            let confirmedQuit = try session.command("requestQuit", args: [
                "responses": ["discard", "discard"],
                "terminate": true
            ])
            XCTAssertEqual(confirmedQuit["quitConfirmed"] as? Bool, true)
            session.waitForExit()
            let recFilesAfterQuit = (try? FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)) ?? []
            XCTAssertTrue(recFilesAfterQuit.isEmpty, "Expected recovery files to be deleted after confirmed quit")
        }

        // --- Launch 2: Verify persisted `STARTMINIMIZED`, `MINCLOSE`, session restore, and last-tab `×` close button ---
        do {
            let session2 = try launchSession(
                userDataDir: profileDir,
                isolated: false,
                minimizedCLI: false,
                files: []
            )
            defer { session2.terminateAndWait() }

            let state2 = try session2.command("getState")
            XCTAssertEqual(state2["openCount"] as? Int, 2)
            XCTAssertEqual(state2["filePath"] as? String, firstURL.path)
            XCTAssertEqual(state2["windowMinimized"] as? Bool, true, "Persisted STARTMINIMIZED must start minimized without -m flag")
            let prefs2 = try XCTUnwrap(state2["preferences"] as? [String: Bool])
            XCTAssertEqual(prefs2["MINCLOSE"], true)

            _ = try session2.command("windowRestore")
            _ = try session2.command("closeTab", args: ["path": secondURL.path])

            // Clicking `×` on the LAST open tab follows `MINCLOSE` and minimizes the window!
            let afterLastTabCloseBox = try session2.command("closeTab", args: ["fromCloseBox": true])
            XCTAssertEqual(afterLastTabCloseBox["openCount"] as? Int, 1)
            XCTAssertEqual(afterLastTabCloseBox["windowMinimized"] as? Bool, true)
        }
    }

    // MARK: - 2. `desktop-tabs.ts` Edge-Split Panes, Keyboard `±5%` Divider Resize, Independent Zoom, Session Restore & External Reload

    func testDesktopTabsEdgeSplittingKeyboardDividerResizeIndependentZoomSessionRestoreAndExternalReload() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-tabs-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let oneURL = tempDir.appendingPathComponent("one.cts").standardizedFileURL
        let twoURL = tempDir.appendingPathComponent("two.cts").standardizedFileURL
        let threeURL = tempDir.appendingPathComponent("three.cts").standardizedFileURL

        try makeNestedTabFixtureCTS("First").write(to: oneURL)
        try makeNestedTabFixtureCTS("Second").write(to: twoURL)
        var longSheet = Sheet.makeEmpty(cols: 1, rows: 40, defaultWidth: 90)
        for r in 0..<40 {
            longSheet.root.modifyCell(at: [r]) { $0.text = "Row \(r)" }
        }
        try TreeSheetsCTS.writeCTS(longSheet).write(to: threeURL)

        // --- Session 1: Reorder tabs, drag-split right edge, independent zoom & edit, keyboard ±5% divider resize (`50% -> 60%`) ---
        do {
            let session1 = try launchSession(
                userDataDir: profileDir,
                isolated: false,
                files: [oneURL, twoURL, threeURL]
            )
            defer { session1.terminateAndWait() }

            // 1. Reorder `three.cts` `before` `one.cts` -> `[three, one, two]`
            let reordered = try session1.command("moveTab", args: [
                "source": threeURL.path,
                "target": oneURL.path,
                "position": "before"
            ])
            XCTAssertEqual(reordered["paneCount"] as? Int, 1)
            let panes1 = try XCTUnwrap(reordered["panes"] as? [[String: Any]])
            XCTAssertEqual(panes1.first?["tabs"] as? [String], [threeURL.path, oneURL.path, twoURL.path])

            // 2. Drag `two.cts` onto the `right` edge of `one.cts` -> horizontal split (`[three, one]` | `[two]`, `50%`)
            let splitRight = try session1.command("moveTab", args: [
                "source": twoURL.path,
                "target": oneURL.path,
                "position": "right"
            ])
            XCTAssertEqual(splitRight["paneCount"] as? Int, 2)
            XCTAssertEqual(splitRight["splitPercent"] as? Int, 50)
            let splitPanes = try XCTUnwrap(splitRight["panes"] as? [[String: Any]])
            XCTAssertEqual(splitPanes[0]["tabs"] as? [String], [threeURL.path, oneURL.path])
            XCTAssertEqual(splitPanes[1]["tabs"] as? [String], [twoURL.path])

            // 3. Activate `one.cts` in left pane, zoom into `[0]`, edit `[0, 0]` to `"Edited on the left"`, and save
            _ = try session1.command("activateTab", args: ["path": oneURL.path])
            _ = try session1.command("select", args: ["path": "0.0"])
            let leftZoomed = try session1.command("ZOOMIN", args: ["path": "0.0"])
            XCTAssertEqual(leftZoomed["view"] as? [Int], [0])
            _ = try session1.command("editText", args: ["path": "0.0", "text": "Edited on the left"])
            _ = try session1.command("SAVE")
            XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: oneURL)).cell(at: [0, 0])?.text, "Edited on the left")

            // 4. Activate `two.cts` in right pane and zoom 2 levels deep (`view == [0, 0]`), while left pane stays at `view == [0]`!
            _ = try session1.command("activateTab", args: ["path": twoURL.path])
            _ = try session1.command("select", args: ["path": "0.0"])
            _ = try session1.command("ZOOMIN")
            _ = try session1.command("select", args: ["path": "0.0.0"])
            let rightZoomed = try session1.command("ZOOMIN")
            XCTAssertEqual(rightZoomed["view"] as? [Int], [0, 0])
            let panesAfterZoom = try XCTUnwrap(rightZoomed["panes"] as? [[String: Any]])
            XCTAssertEqual(panesAfterZoom[0]["view"] as? [Int], [0])
            XCTAssertEqual(panesAfterZoom[1]["view"] as? [Int], [0, 0])

            // 5. Focus left pane (`one.cts`) and press ArrowRight twice on divider (`+5%` × 2 -> `60%`)!
            _ = try session1.command("activateTab", args: ["path": oneURL.path])
            _ = try session1.command("nudgeSplit", args: ["delta": 0.05])
            let nudged = try session1.command("nudgeSplit", args: ["delta": 0.05])
            XCTAssertEqual(nudged["splitPercent"] as? Int, 60)

            session1.terminateAndWait()
        }

        // Verify `session.json` on disk recorded `activeFile`, `layout` (`0.6`), and `perFileViews`!
        let sessionJSONData = try Data(contentsOf: profileDir.appendingPathComponent("session.json"))
        let sessionObj = try XCTUnwrap(JSONSerialization.jsonObject(with: sessionJSONData) as? [String: Any])
        XCTAssertEqual(sessionObj["activeFile"] as? String, oneURL.path)
        let layoutObj = try XCTUnwrap(sessionObj["layout"] as? [String: Any])
        XCTAssertEqual(layoutObj["axis"] as? String, "x")
        XCTAssertEqual((layoutObj["fraction"] as? Double) ?? 0.0, 0.60, accuracy: 0.001)

        // --- Session 2: Restart restore (`60%` divider), inactive-pane external reload, bottom vertical split (3 panes), collapse & same-doc split ---
        do {
            let session2 = try launchSession(
                userDataDir: profileDir,
                isolated: false,
                files: []
            )
            defer { session2.terminateAndWait() }

            let restored = try session2.command("getState", args: ["path": "0.0"])
            XCTAssertEqual(restored["paneCount"] as? Int, 2)
            XCTAssertEqual(restored["splitPercent"] as? Int, 60)
            XCTAssertEqual(restored["filePath"] as? String, oneURL.path)
            XCTAssertEqual(restored["cellText"] as? String, "Edited on the left")
            XCTAssertEqual(restored["view"] as? [Int], [0])

            // 1. Externally modify `two.cts` on disk while `one.cts` is active in the left pane -> inactive right pane auto-reloads!
            try makeNestedTabFixtureCTS("Reloaded").write(to: twoURL, options: .atomic)
            let afterExternalMod = try session2.command("checkMaintenance")
            XCTAssertEqual(afterExternalMod["filePath"] as? String, oneURL.path, "Active pane focus must remain on one.cts")
            let checkRight = try session2.command("activateTab", args: ["path": twoURL.path])
            let rightNote = try session2.command("getState", args: ["path": "0.0"])
            XCTAssertEqual(checkRight["filePath"] as? String, twoURL.path)
            XCTAssertEqual(rightNote["cellText"] as? String, "Reloaded notes")
            _ = try session2.command("activateTab", args: ["path": oneURL.path])

            // 2. Drag `three.cts` onto the `bottom` edge of `one.cts` -> vertical split creating 3 panes!
            let threePanes = try session2.command("moveTab", args: [
                "source": threeURL.path,
                "target": oneURL.path,
                "position": "bottom"
            ])
            XCTAssertEqual(threePanes["paneCount"] as? Int, 3)

            // 3. Merge `two.cts` `before` `three.cts` -> collapses back to 2 panes!
            let mergedTwoPanes = try session2.command("moveTab", args: [
                "source": twoURL.path,
                "target": threeURL.path,
                "position": "before"
            ])
            XCTAssertEqual(mergedTwoPanes["paneCount"] as? Int, 2)

            // 4. Close `three.cts` and `two.cts` -> split divider collapses cleanly back to 1 pane (`one.cts`)!
            _ = try session2.command("closeTab", args: ["path": threeURL.path])
            let collapsedSingle = try session2.command("closeTab", args: ["path": twoURL.path])
            XCTAssertEqual(collapsedSingle["paneCount"] as? Int, 1)
            XCTAssertEqual(collapsedSingle["filePath"] as? String, oneURL.path)

            // 5. Split single open document (`SPLITHORIZONTAL`) -> views the SAME document in 2 panes with independent zoom & live synced edits!
            let sameDocSplit = try session2.command("SPLITHORIZONTAL")
            XCTAssertEqual(sameDocSplit["paneCount"] as? Int, 2)
            let zoomedOutClone = try session2.command("ZOOMOUT")
            XCTAssertEqual(zoomedOutClone["view"] as? [Int], [])
            _ = try session2.command("editText", args: ["path": "1", "text": "Synced Across Panes"])

            // Switch back to pane 0: verify its independent `view == [0]` is intact AND cell `[1]` received `"Synced Across Panes"`!
            _ = try session2.command("activateTab", args: ["index": 0])
            let pane0State = try session2.command("getState", args: ["path": "1"])
            XCTAssertEqual(pane0State["view"] as? [Int], [0])
            XCTAssertEqual(pane0State["cellText"] as? String, "Synced Across Panes")
        }
    }

    // MARK: - 3. Custom Shortcuts (`R057`, `R058`, `R059`, `R100`), Templates, Print Preview PDF, Menus & Status Bar Parity

    func testCustomShortcutsR057R058R059R100TemplatesPrintPreviewMenusAndStatusBarParity() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-ux-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        // R059: Pre-write partially incompatible / legacy preferences (`shortcuts: null`, `scripts: "obsolete"`, `toolbar: false`)
        let corruptedPrefsJSON = """
        {
          "shortcuts": null,
          "scripts": "obsolete",
          "toolbar": false
        }
        """
        try Data(corruptedPrefsJSON.utf8).write(to: profileDir.appendingPathComponent("preferences.json"))

        let docURL = tempDir.appendingPathComponent("workbench.cts").standardizedFileURL
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 80)
        sheet.root.grid?.widths = [80, 110]
        sheet.root.modifyCell(at: [0]) {
            $0.text = "Alpha"
            $0.size = 0
            $0.edited = 1_735_000_000_000
        }
        sheet.root.modifyCell(at: [1]) {
            $0.text = "Beta"
            $0.size = -2 // relative size +2
            $0.edited = 1_736_000_000_000
        }
        sheet.root.modifyCell(at: [2]) {
            $0.text = "Hello 🌍"
            $0.edited = 1_735_500_000_000
        }
        try TreeSheetsCTS.writeCTS(sheet).write(to: docURL)

        let session = try launchSession(userDataDir: profileDir, isolated: false, files: [docURL])
        defer { session.terminateAndWait() }

        // 1. Verify R059 resilient preference loading preserved `SHOWTBAR == false` while sanitizing `shortcuts` and `userScripts`!
        let initState = try session.command("getState")
        let prefs = try XCTUnwrap(initState["preferences"] as? [String: Bool])
        XCTAssertEqual(prefs["SHOWTBAR"], false)
        XCTAssertEqual((initState["shortcuts"] as? [String: String])?.count, 0)
        XCTAssertEqual((initState["userScripts"] as? [String])?.count, 0)

        // 2. Verify R057 (Cyrillic keyboard layout physical `KeyC` with Cmd -> `CTRL+C` -> `COPY`)
        let cyrillicTest = try session.command("testShortcutEngine", args: [
            "key": "с", // Cyrillic small letter es (U+0441)
            "code": "KeyC",
            "cmd": true
        ])
        XCTAssertEqual(cyrillicTest["computedShortcut"] as? String, "CTRL+C")
        XCTAssertEqual(cyrillicTest["resolvedCommand"] as? String, "COPY")

        // 3. Verify R058 (`CTRL+SHIFT++` retains literal `+` key when normalized & bound)
        let plusComboTest = try session.command("testShortcutEngine", args: ["combo": "CTRL+SHIFT++"])
        XCTAssertEqual(plusComboTest["normalizedCombo"] as? String, "CTRL+SHIFT++")
        let boundPlus = try session.command("setShortcut", args: ["id": "INCFONTSIZE", "shortcut": "CTRL+SHIFT++"])
        XCTAssertEqual(boundPlus["effectiveShortcut"] as? String, "CTRL+SHIFT++")

        // 4. Verify R100 (reassigning a custom shortcut makes the most recent command its SOLE owner!)
        _ = try session.command("setShortcut", args: ["id": "NEW", "shortcut": "CTRL+SHIFT+F4"])
        let afterRebind = try session.command("setShortcut", args: ["id": "FIND", "shortcut": "CTRL+SHIFT+F4"])
        let activeShortcuts = try XCTUnwrap(afterRebind["shortcuts"] as? [String: String])
        let ownersOfF4 = activeShortcuts.filter { $0.value == "CTRL+SHIFT+F4" }.map(\.key)
        XCTAssertEqual(ownersOfF4, ["FIND"], "R100: Reassigned shortcut must have FIND as its sole owner")

        // 5. Verify Upstream Menu Bar Hierarchy (`TreeSheets`, `File`, `Edit`, `Search`, `View`, `Options`, `Script`, `Program`, `Window`, `Help`)
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let menuState = try session.command("getMenus")
        let topMenus = try XCTUnwrap(menuState["menus"] as? [[String: Any]])
        let topTitles = topMenus.compactMap { $0["title"] as? String }
        XCTAssertEqual(
            topTitles,
            ["TreeSheets", "File", "Edit", "Search", "View", "Options", "Script", "Program", "Window", "Help"]
        )

        // 6. Templates workflow: save current document as template -> instantiate new untitled sheet from template -> remove template
        let savedTpl = try session.command("saveTemplate", args: ["name": "CustomCardTemplate"])
        let tplPath = try XCTUnwrap(savedTpl["templatePath"] as? String)
        XCTAssertTrue((savedTpl["templates"] as? [String] ?? []).contains(tplPath))

        let instantiated = try session.command("instantiateTemplate", args: ["path": tplPath, "path_inspect": "0"])
        XCTAssertEqual(instantiated["openCount"] as? Int, 2)
        XCTAssertEqual(instantiated["filePath"] as? String, "", "Template instantiation must create an untitled document")
        let tplCellState = try session.command("getState", args: ["path": "1"])
        XCTAssertEqual(tplCellState["cellText"] as? String, "Beta")

        let afterRemoveTpl = try session.command("removeTemplate", args: ["path": tplPath])
        XCTAssertFalse((afterRemoveTpl["templates"] as? [String] ?? []).contains(tplPath))
        _ = try session.command("closeTab") // close instantiated untitled tab -> back to `workbench.cts`

        // 7. Interactive Print Preview Vector PDF Generation (`A4 Landscape`, `12mm` margin, `500px` scale)
        let previewPDFURL = tempDir.appendingPathComponent("preview_a4_landscape.pdf")
        let previewState = try session.command("generatePrintPreview", args: [
            "paper": "A4",
            "landscape": true,
            "marginMM": 12,
            "scaleWidthPixels": 500,
            "saveToPath": previewPDFURL.path
        ])
        XCTAssertEqual(previewState["printPreviewOpen"] as? Bool, true)
        let pdfMetrics = try XCTUnwrap(previewState["printPreviewPDF"] as? [String: Any])
        XCTAssertEqual(pdfMetrics["pageCount"] as? Int, 1)
        XCTAssertEqual((pdfMetrics["pageWidth"] as? Double) ?? 0.0, 841.89, accuracy: 0.5)
        XCTAssertEqual((pdfMetrics["pageHeight"] as? Double) ?? 0.0, 595.28, accuracy: 0.5)
        let pdfBytes = try Data(contentsOf: previewPDFURL)
        XCTAssertEqual(String(decoding: pdfBytes.prefix(5), as: UTF8.self), "%PDF-")

        // 8. Status Bar 5-Field Accuracy (`statusMessage`, `Edited`, `Width 80-110`, `Size 0-2`, `4 cells` vs `7 characters`)
        let multiSelState = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 2])
        let sbMulti = try XCTUnwrap(multiSelState["statusBarFields"] as? [String])
        XCTAssertEqual(sbMulti.count, 5)
        XCTAssertTrue(sbMulti[1].hasPrefix("Edited "), "Expected Edited timestamp field, got: \(sbMulti[1])")
        XCTAssertEqual(sbMulti[2], "Width 80-110")
        XCTAssertEqual(sbMulti[3], "Size 0-2")
        XCTAssertEqual(sbMulti[4], "4 cells")

        // Select `"Hello 🌍"` (UTF-16 length 8, Unicode scalar count 7) in inline edit mode -> `"7 characters"`!
        let charSelState = try session.command("setInlineEdit", args: [
            "path": "2",
            "text": "Hello 🌍",
            "caretStart": 0,
            "caretEnd": 8
        ])
        let sbChars = try XCTUnwrap(charSelState["statusBarFields"] as? [String])
        XCTAssertEqual(sbChars[4], "7 characters")
    }

    // MARK: - Wave 10: Localized Canvas `Edit` Context Menu, `⌘ + Right-Click` Quick Tag Popup & Find/Formula Keyboard Parity

    func testLocalizedEditContextMenuQuickTagPopupAndFindFormulaKeyboardTransitions() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave10-context-ux-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.setTag("Urgent", background: 0xffd0d0, foreground: 0x900000)
        sheet.setTag("Done", background: 0xd0ffd0, foreground: 0x006000)
        sheet.root.modifyCell(at: [0]) {
            $0.text = "Urgent"
            $0.style = TextStyleFlags.bold.rawValue
        }
        sheet.root.modifyCell(at: [1]) { $0.text = "match target one" }
        sheet.root.modifyCell(at: [2]) { $0.text = "match target two" }
        sheet.root.modifyCell(at: [3]) { $0.text = "Plain cell" }

        let docURL = tempDir.appendingPathComponent("wave10.cts")
        try TreeSheetsCTS.writeCTS(sheet).write(to: docURL)

        let session = try launchSession(userDataDir: profileDir, isolated: true, files: [docURL])
        defer { session.terminateAndWait() }

        func flattenItems(_ items: [[String: Any]]) -> [[String: Any]] {
            var out: [[String: Any]] = []
            for item in items {
                out.append(item)
                if let sub = item["items"] as? [[String: Any]] {
                    out.append(contentsOf: flattenItems(sub))
                }
            }
            return out
        }

        // 1. Switch locale to `zh_CN` (`Simplified Chinese`), select bold `"Urgent"` cell `[0]`,
        //    and verify BOTH plain Right-Click AND macOS `Control + Left-Click` open the full localized `Edit` menu
        //    with Chinese titles, submenus, and live checkmarks!
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])

        let zhEditReply = try session.command("getCanvasContextMenu", args: [
            "eventType": "rightMouseDown",
            "command": false,
            "control": false,
            "clickCellPath": "0"
        ])
        XCTAssertEqual(zhEditReply["isQuickTagPopup"] as? Bool, false)
        let zhTopItems = try XCTUnwrap(zhEditReply["contextMenu"] as? [[String: Any]])
        let zhAllItems = flattenItems(zhTopItems)

        let cutItem = try XCTUnwrap(zhTopItems.first(where: { ($0["id"] as? String) == "CUT" }))
        let copyItem = try XCTUnwrap(zhTopItems.first(where: { ($0["id"] as? String) == "COPY" }))
        let pasteItem = try XCTUnwrap(zhTopItems.first(where: { ($0["id"] as? String) == "PASTE" }))
        XCTAssertEqual(cutItem["title"] as? String, "剪切")
        XCTAssertEqual(copyItem["title"] as? String, "拷贝")
        XCTAssertEqual(pasteItem["title"] as? String, "粘贴")
        XCTAssertEqual(cutItem["enabled"] as? Bool, true)

        let textStyleSubmenu = try XCTUnwrap(zhTopItems.first(where: { ($0["title"] as? String) == "文本样式" }))
        XCTAssertNotNil(textStyleSubmenu["items"] as? [[String: Any]])
        let boldItem = try XCTUnwrap(zhAllItems.first(where: { ($0["id"] as? String) == "BOLD" }))
        let italicItem = try XCTUnwrap(zhAllItems.first(where: { ($0["id"] as? String) == "ITALIC" }))
        XCTAssertEqual(boldItem["title"] as? String, "粗体")
        XCTAssertEqual(boldItem["checked"] as? Bool, true)
        XCTAssertEqual(italicItem["title"] as? String, "斜体")
        XCTAssertEqual(italicItem["checked"] as? Bool, false)

        let urgentInSubmenu = try XCTUnwrap(zhAllItems.first(where: { ($0["id"] as? String) == "tag:Urgent" }))
        XCTAssertEqual(urgentInSubmenu["checked"] as? Bool, true)

        // Standard macOS `Control + Left-Click` (`eventType: "leftMouseDown", control: true, command: false`)
        // must ALSO return the full localized `Edit` menu (`isQuickTagPopup == false`)!
        let ctrlClickReply = try session.command("getCanvasContextMenu", args: [
            "eventType": "leftMouseDown",
            "command": false,
            "control": true,
            "clickCellPath": "0"
        ])
        XCTAssertEqual(ctrlClickReply["isQuickTagPopup"] as? Bool, false)
        let ctrlClickTop = try XCTUnwrap(ctrlClickReply["contextMenu"] as? [[String: Any]])
        XCTAssertEqual(ctrlClickTop.first(where: { ($0["id"] as? String) == "CUT" })?["title"] as? String, "剪切")

        // 2. `⌘ + Right-Click` (`command: true`) opens the localized Quick Tag Popup Menu
        //    (`[tag:Urgent, tag:Done, separator, TAGADD, TAGREMOVE]`), and clicking `"tag:Done"` applies it with full Undo!
        let zhTagPopupReply = try session.command("getCanvasContextMenu", args: [
            "eventType": "rightMouseDown",
            "command": true,
            "clickCellPath": "0"
        ])
        XCTAssertEqual(zhTagPopupReply["isQuickTagPopup"] as? Bool, true)
        let zhTagItems = try XCTUnwrap(zhTagPopupReply["contextMenu"] as? [[String: Any]])
        XCTAssertEqual(zhTagItems.count, 5)
        XCTAssertEqual(zhTagItems[0]["id"] as? String, "tag:Urgent")
        XCTAssertEqual(zhTagItems[0]["checked"] as? Bool, true)
        XCTAssertEqual(zhTagItems[1]["id"] as? String, "tag:Done")
        XCTAssertEqual(zhTagItems[1]["checked"] as? Bool, false)
        XCTAssertEqual(zhTagItems[2]["separator"] as? Bool, true)
        XCTAssertEqual(zhTagItems[3]["id"] as? String, "TAGADD")
        XCTAssertEqual(zhTagItems[3]["title"] as? String, "将单元格文字设为标签")
        XCTAssertEqual(zhTagItems[4]["id"] as? String, "TAGREMOVE")
        XCTAssertEqual(zhTagItems[4]["title"] as? String, "从标签中移除单元格文字")

        // Invoke `"tag:Done"` directly through `AppMenuController`'s real `NSMenuItem` action on cell `[3]`!
        let afterInvokeTag = try session.command("invokeCanvasContextMenuItem", args: [
            "eventType": "rightMouseDown",
            "command": true,
            "clickCellPath": "3",
            "itemId": "tag:Done",
            "path": "3"
        ])
        XCTAssertEqual(afterInvokeTag["cellText"] as? String, "Done")

        let afterUndoTag = try session.command("UNDO", args: ["path": "3"])
        XCTAssertEqual(afterUndoTag["cellText"] as? String, "Plain cell")
        let afterRedoTag = try session.command("REDO", args: ["path": "3"])
        XCTAssertEqual(afterRedoTag["cellText"] as? String, "Done")

        // 3. Also verify a GNU gettext `.mo` locale (`de`) localizes the Edit context menu & Quick Tag Popup via `.mo` catalog!
        _ = try session.command("setLanguage", args: ["lang": "de"])
        let deEditReply = try session.command("getCanvasContextMenu", args: [
            "eventType": "rightMouseDown",
            "command": false,
            "clickCellPath": "0"
        ])
        let deTopItems = try XCTUnwrap(deEditReply["contextMenu"] as? [[String: Any]])
        let deCutTitle = try XCTUnwrap(deTopItems.first(where: { ($0["id"] as? String) == "CUT" })?["title"] as? String)
        XCTAssertNotEqual(deCutTitle, "Cut", "Expected localized German title for CUT in de .mo catalog")

        // 4. Exercise `FindBarView` & `FormatInspectorView` keyboard transitions (`Enter`, `Shift+Enter`, `Tab`, `Shift+Tab`, `Escape`)
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let kbReply = try session.command("testFindAndFormulaKeyboard", args: [
            "searchQuery": "match target",
            "replaceText": "replaced match",
            "formulaCommit": "=10+32"
        ])
        let report = try XCTUnwrap(kbReply["keyboardReport"] as? [String: Any])
        XCTAssertEqual(report["replaceFocusedInitially"] as? Bool, true)
        XCTAssertEqual(report["backtabMovedToSearch"] as? Bool, true)
        XCTAssertEqual(report["pathAfterSearchEnter"] as? String, "1")
        XCTAssertEqual(report["pathAfterSecondSearchEnter"] as? String, "2")
        XCTAssertEqual(report["pathAfterSearchShiftEnter"] as? String, "1", "Shift+Enter in FindBar must step backward via SEARCHPREV")
        XCTAssertEqual(report["tabMovedToReplace"] as? Bool, true)
        XCTAssertEqual(report["replacedOnEnter"] as? Bool, true)
        XCTAssertEqual(report["findClosedOnEscape"] as? Bool, true)
        XCTAssertEqual(report["canvasFocusedAfterFindEscape"] as? Bool, true)

        XCTAssertEqual(report["textUnchangedAfterFormulaEscape"] as? Bool, true)
        XCTAssertEqual(report["inspectorStayedOpenAfterFormulaEscape"] as? Bool, true)
        XCTAssertEqual(report["canvasFocusedAfterFormulaEscape"] as? Bool, true)
        XCTAssertEqual(report["textUnchangedAfterFormulaTab"] as? Bool, true)
        XCTAssertEqual(report["canvasFocusedAfterFormulaTab"] as? Bool, true)
        XCTAssertEqual(report["committedFormulaText"] as? String, "=10+32")
        XCTAssertEqual(report["committedFormulaType"] as? Int, 6)
        XCTAssertEqual(report["canvasFocusedAfterFormulaEnter"] as? Bool, true)
    }

    // MARK: - Wave 11: Unified Clipboard Routing, Zero Duplicate Default Shortcuts, Alt+Shift Parity, Cross-Tab LASTIMAGE & Cropped COPYBM

    func testWave11ClipboardRoutingShortcutParityAndCrossTabLastImage() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave11-parity-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngPixels: [UInt8] = [
            255,  40,  40, 255,   40, 200,  80, 255,
             40,  80, 240, 255,  250, 200,  20, 255
        ]
        let tinyPNG = try TreeSheetsImageResampler.encode(
            try RGBAPixelBuffer(width: 2, height: 2, data: pngPixels),
            format: .png
        )
        let customPNGURL = tempDir.appendingPathComponent("wave11-custom.png")
        try tinyPNG.write(to: customPNGURL)

        var seedSheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 100)
        let imgIdx = TreeSheetsPictures.pictureIndex(
            in: &seedSheet,
            picture: Picture(format: .png, scale: 1.0, bytes: tinyPNG)
        )
        seedSheet.root.modifyCell(at: [0]) {
            $0.text = "=20+22"
            $0.type = 6
            $0.background = 0xffe4b5
            $0.color = 0x224488
            $0.style = TextStyleFlags.bold.rawValue
            $0.image = imgIdx
        }
        var subGrid = try Grid(cols: 1, rows: 1, defaultWidth: 80)
        subGrid.cells[0].text = "NestedHiddenUnderFlatCopy"
        seedSheet.root.modifyCell(at: [1]) {
            $0.text = "TopVisible"
            $0.grid = subGrid
            $0.size = -3
        }
        seedSheet.root.modifyCell(at: [2]) {
            $0.text = "Hello World"
        }
        seedSheet.root.modifyCell(at: [3]) {
            $0.text = "TargetCell"
        }
        let docAURL = tempDir.appendingPathComponent("tabA.cts").standardizedFileURL
        try TreeSheetsCTS.writeCTS(seedSheet).write(to: docAURL)

        let session = try launchSession(userDataDir: profileDir, isolated: true, files: [docAURL])
        defer { session.terminateAndWait() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "clearExternal": true
        ])

        // 1. Audit `AppMenuController.defaultShortcuts`: zero duplicate normalized shortcut bindings!
        let scAudit = try session.command("testShortcutEngine", args: ["combo": "CTRL+SHIFT+S"])
        let defaultShortcuts = try XCTUnwrap(scAudit["defaultShortcuts"] as? [String: String])
        XCTAssertGreaterThanOrEqual(defaultShortcuts.count, 150)

        var ownersByCombo: [String: [String]] = [:]
        for (cmdID, rawCombo) in defaultShortcuts {
            let normReply = try session.command("testShortcutEngine", args: ["combo": rawCombo])
            let norm = try XCTUnwrap(normReply["normalizedCombo"] as? String)
            ownersByCombo[norm, default: []].append(cmdID)
        }
        let duplicates = ownersByCombo.filter { $0.value.count > 1 }
        XCTAssertTrue(duplicates.isEmpty, "Duplicate default shortcut bindings found: \(duplicates)")
        XCTAssertEqual(ownersByCombo["CTRL+SHIFT+S"], ["RESETSIZE"], "CTRL+SHIFT+S must belong solely to RESETSIZE")
        XCTAssertNil(defaultShortcuts["SAVEAS"], "SAVEAS must not collide with RESETSIZE on CTRL+SHIFT+S")
        XCTAssertEqual(ownersByCombo["CTRL+G"], ["ENTERGRID"])
        XCTAssertEqual(ownersByCombo["ALT+SHIFT+C"], ["LASTCELLCOLOR"])
        XCTAssertEqual(ownersByCombo["ALT+SHIFT+T"], ["LASTTEXTCOLOR"])
        XCTAssertEqual(ownersByCombo["ALT+SHIFT+B"], ["LASTBORDCOLOR"])
        XCTAssertEqual(ownersByCombo["ALT+SHIFT+I"], ["LASTIMAGE"])

        // 2. Grid-mode `⌘C` (`COPY`) vs `⌘⌥C` (`COPYWI`) on `MetalCanvasView` with `WorkbenchState` delegate (`flatCopy` + formula values!)
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        _ = try session.command("setPreference", args: ["id": "FLATCOPY", "value": true])
        let afterCmdCFlat = try session.command("sendCanvasKeyDown", args: [
            "characters": "c",
            "keyCode": 8,
            "cmd": true
        ])
        XCTAssertEqual(afterCmdCFlat["pasteboardText"] as? String, "42\tTopVisible\n", "⌘C on MetalCanvasView must evaluate formulas and honor FLATCOPY")
        let htmlWithoutImages = try XCTUnwrap(afterCmdCFlat["pasteboardHTML"] as? String)
        XCTAssertFalse(htmlWithoutImages.contains("data:image/png;base64,"), "Plain ⌘C must use EXPHTMLT without embedded data URI images")
        XCTAssertFalse(htmlWithoutImages.contains("NestedHiddenUnderFlatCopy"), "FLATCOPY must omit subgrid cells from HTML")

        let afterCmdOptC = try session.command("sendCanvasKeyDown", args: [
            "characters": "ç",
            "charactersIgnoringModifiers": "c",
            "keyCode": 8,
            "cmd": true,
            "opt": true
        ])
        let htmlWithImages = try XCTUnwrap(afterCmdOptC["pasteboardHTML"] as? String)
        XCTAssertTrue(htmlWithImages.contains("data:image/png;base64,"), "⌘⌥C (COPYWI) must embed base64 images via EXPHTMLTI")
        _ = try session.command("setPreference", args: ["id": "FLATCOPY", "value": false])

        // 3. `⌘⇧V` (`PASTESTYLE`) & `⌘⌥V` (`PASTETSV`) & `⌘X` / `⌘V` on `MetalCanvasView`
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("sendCanvasKeyDown", args: ["characters": "c", "keyCode": 8, "cmd": true])

        // Select `[3]` ("TargetCell") and press `⌘⇧V` -> copies background & bold style while preserving `"TargetCell"` text!
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 1, "w": 1, "h": 1])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "V",
            "charactersIgnoringModifiers": "v",
            "keyCode": 9,
            "cmd": true,
            "shift": true
        ])
        let targetAfterPasteStyle = try session.command("getState", args: ["path": "3"])
        XCTAssertEqual(targetAfterPasteStyle["cellText"] as? String, "TargetCell")
        XCTAssertEqual(targetAfterPasteStyle["cellBackground"] as? Int, 0xffe4b5)
        XCTAssertEqual(targetAfterPasteStyle["cellColor"] as? Int, 0x224488)
        XCTAssertEqual(targetAfterPasteStyle["cellStyle"] as? Int, Int(TextStyleFlags.bold.rawValue))

        // Put single-line TSV `"Col1\tCol2"` on clipboard and press `⌘⌥V` (`PASTETSV`, `hasOpt && !hasShift`) on empty cell!
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "Col1\tCol2"
        ])
        _ = try session.command("setCellText", args: ["path": [3], "text": "Heading"])
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 1, "w": 1, "h": 1])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "√",
            "charactersIgnoringModifiers": "v",
            "keyCode": 9,
            "cmd": true,
            "opt": true
        ])
        let tsvSub0 = try session.command("getState", args: ["path": "3.0"])
        let tsvSub1 = try session.command("getState", args: ["path": "3.1"])
        XCTAssertEqual(tsvSub0["cellText"] as? String, "Col1", "⌘⌥V (PASTETSV) must split single-line tab text into a subgrid")
        XCTAssertEqual(tsvSub1["cellText"] as? String, "Col2")

        // 4. Inline editing (`doc.editing != nil`, `main.tsx:38-53, 68` parity):
        //    - Collapsed caret `⌘C` and `⌘X` are no-ops!
        //    - Selected slice `⌘C`, `⌘X`, `⌘V` copy/cut/paste plain text inside the inline editor!
        //    - `⌘⇧C` (`RESETCOLOR`), `⌘⇧X` (`TOGGLECHECK`), `⌘⇧V` (`PASTESTYLE`), `⌘⌥C` (`COPYWI`), `⌘⌥V` (`PASTETSV`) run TreeSheets commands even while editing!
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "KeepClipboard"
        ])
        _ = try session.command("setInlineEdit", args: [
            "path": "2",
            "text": "Hello World",
            "caretStart": 5,
            "caretEnd": 5
        ])
        let afterCollapsedCopy = try session.command("sendCanvasKeyDown", args: ["characters": "c", "keyCode": 8, "cmd": true])
        XCTAssertEqual(afterCollapsedCopy["pasteboardText"] as? String, "KeepClipboard", "Collapsed caret ⌘C while editing must be a no-op")
        let afterCollapsedCut = try session.command("sendCanvasKeyDown", args: ["characters": "x", "keyCode": 7, "cmd": true])
        XCTAssertEqual(afterCollapsedCut["pasteboardText"] as? String, "KeepClipboard", "Collapsed caret ⌘X while editing must be a no-op")
        XCTAssertEqual(afterCollapsedCut["isEditing"] as? Bool, true)
        XCTAssertEqual((try session.command("getState", args: ["path": "2"]))["cellText"] as? String, "Hello World")

        // Select `"World"` (`[6, 11]`), `⌘C` copies `"World"`, `⌘X` cuts `"World"` leaving `"Hello "`, `⌘V` pastes `"Swift"` -> `"Hello Swift"`!
        _ = try session.command("setInlineEdit", args: [
            "path": "2",
            "text": "Hello World",
            "caretStart": 6,
            "caretEnd": 11
        ])
        let afterSliceCopy = try session.command("sendCanvasKeyDown", args: ["characters": "c", "keyCode": 8, "cmd": true])
        XCTAssertEqual(afterSliceCopy["pasteboardText"] as? String, "World")
        let afterSliceCut = try session.command("sendCanvasKeyDown", args: ["characters": "x", "keyCode": 7, "cmd": true])
        XCTAssertEqual(afterSliceCut["pasteboardText"] as? String, "World")
        XCTAssertEqual(afterSliceCut["isEditing"] as? Bool, true)
        XCTAssertEqual(afterSliceCut["editingText"] as? String, "Hello ")

        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "Swift"
        ])
        let afterInlinePaste = try session.command("sendCanvasKeyDown", args: ["characters": "v", "keyCode": 9, "cmd": true])
        XCTAssertEqual(afterInlinePaste["isEditing"] as? Bool, true)
        XCTAssertEqual(afterInlinePaste["editingText"] as? String, "Hello Swift")

        // While STILL inline editing `[2]`, press `⌘⇧X` (`TOGGLECHECK`) -> runs TreeSheets command (`"☐ Hello Swift"`)!
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "X",
            "charactersIgnoringModifiers": "x",
            "keyCode": 7,
            "cmd": true,
            "shift": true
        ])
        XCTAssertEqual((try session.command("getState", args: ["path": "2"]))["cellText"] as? String, "☐ Hello Swift")

        // Enter inline editing on `[0]` (which has background `0xffe4b5`, text color `0x224488`, and an embedded image):
        // Press `⌘⌥C` (`COPYWI`) while editing -> copies cell with embedded base64 image;
        // then press `⌘⇧C` (`RESETCOLOR`) while editing -> resets cell colors to white/black (`0xffffff` / `0x000000`)!
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "=20+22",
            "caretStart": 0,
            "caretEnd": 2
        ])
        let copyWIWhileEditing = try session.command("sendCanvasKeyDown", args: [
            "characters": "ç",
            "charactersIgnoringModifiers": "c",
            "keyCode": 8,
            "cmd": true,
            "opt": true
        ])
        XCTAssertTrue(((copyWIWhileEditing["pasteboardHTML"] as? String) ?? "").contains("data:image/png;base64,"))

        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "C",
            "charactersIgnoringModifiers": "c",
            "keyCode": 8,
            "cmd": true,
            "shift": true
        ])
        let cell0AfterResetColor = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(cell0AfterResetColor["cellBackground"] as? Int, 0xffffff, "⌘⇧C must execute RESETCOLOR")
        XCTAssertEqual(cell0AfterResetColor["cellColor"] as? Int, 0x000000)

        // 5. `⌘⇧S` (`RESETSIZE`), `⌘G` (`ENTERGRID`), `⌘T` (`STRIKETHROUGH`), `⌘⌥T` (`TT`), `⌘⇧T` (`TRANSPOSE`)
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 1, "h": 1]) // cell [1] has `size == -3`
        XCTAssertEqual((try session.command("getState", args: ["path": "1"]))["cellSize"] as? Int, -3)
        let afterCmdShiftS = try session.command("sendCanvasKeyDown", args: [
            "characters": "S",
            "charactersIgnoringModifiers": "s",
            "keyCode": 1,
            "cmd": true,
            "shift": true
        ])
        XCTAssertTrue(afterCmdShiftS["activeDialog"] is NSNull, "⌘⇧S must run RESETSIZE, not SAVEAS")
        XCTAssertEqual((try session.command("getState", args: ["path": "1"]))["cellSize"] as? Int, 0, "⌘⇧S must reset cell text size to 0")

        // `⌘T` (`STRIKETHROUGH` = 16) and `⌘⌥T` (`TT` = 4) on cell `[2]`
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 1])
        _ = try session.command("sendCanvasKeyDown", args: ["characters": "t", "keyCode": 17, "cmd": true])
        XCTAssertEqual((try session.command("getState", args: ["path": "2"]))["cellStyle"] as? Int, Int(TextStyleFlags.strikethrough.rawValue))
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "†",
            "charactersIgnoringModifiers": "t",
            "keyCode": 17,
            "cmd": true,
            "opt": true
        ])
        XCTAssertEqual(
            (try session.command("getState", args: ["path": "2"]))["cellStyle"] as? Int,
            Int(TextStyleFlags([.strikethrough, .fixed]).rawValue)
        )

        // `⌘G` (`ENTERGRID`) on a plain cell creates & enters a 1×1 subgrid
        _ = try session.command("newDocument", args: ["cols": 3, "rows": 1])
        _ = try session.command("setCellText", args: ["path": [0], "text": "RowA"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "RowB"])
        _ = try session.command("setCellText", args: ["path": [2], "text": "RowC"])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let afterCmdG = try session.command("sendCanvasKeyDown", args: ["characters": "g", "keyCode": 5, "cmd": true])
        XCTAssertEqual(afterCmdG["selectedPath"] as? [Int], [0, 0], "⌘G must execute ENTERGRID on macOS")

        // `⌘⇧T` (`TRANSPOSE`) on full 3×1 root grid transposes it to 1×3!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 3, "h": 1])
        let afterTranspose = try session.command("sendCanvasKeyDown", args: [
            "characters": "T",
            "charactersIgnoringModifiers": "t",
            "keyCode": 17,
            "cmd": true,
            "shift": true
        ])
        XCTAssertEqual(afterTranspose["rootCols"] as? Int, 1)
        XCTAssertEqual(afterTranspose["rootRows"] as? Int, 3)

        // 6. `⌥⇧C` (`LASTCELLCOLOR`), `⌥⇧T` (`LASTTEXTCOLOR`), `⌥⇧B` (`LASTBORDCOLOR`), `⌥⇧I` (`LASTIMAGE`)
        //    Verify BOTH `localKeyMonitor` (`useLocalMonitor: true`) AND direct `MetalCanvasView` (`useLocalMonitor: false`)
        //    apply last colors/image with ZERO `"Ç"` / `"ˇ"` / `"ı"` / `"ˆ"` text corruption, AND cross-tab `LASTIMAGE` after Nuvola icon!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("applyColor", args: ["target": "cell", "color": 0x11aa55])
        _ = try session.command("applyColor", args: ["target": "text", "color": 0xaa2266])
        _ = try session.command("applyColor", args: ["target": "border", "color": 0x3366cc])
        _ = try session.command("insertSymbolIcon", args: ["name": "bookmark.png"])
        let tabAIconState = try session.command("getState", args: ["path": "0"])
        let bookmarkImageName = try XCTUnwrap(tabAIconState["cellImageName"] as? String)
        XCTAssertEqual(tabAIconState["lastIconName"] as? String, "bookmark.png")

        // Open a brand-new Tab B (`2×2` with nested subgrid under `[1]`) so `LASTIMAGE` & `LAST*COLOR` are tested cross-tab!
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "CleanCell0"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "CleanCell1"])
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["path": [1, 0], "text": "CleanSubChild"])

        // Test via `localKeyMonitor` (`useLocalMonitor: true`) on `[0]` ("CleanCell0")
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "Ç",
            "charactersIgnoringModifiers": "C",
            "keyCode": 8,
            "opt": true,
            "shift": true,
            "useLocalMonitor": true
        ])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "ˇ",
            "charactersIgnoringModifiers": "T",
            "keyCode": 17,
            "opt": true,
            "shift": true,
            "useLocalMonitor": true
        ])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "ı",
            "charactersIgnoringModifiers": "B",
            "keyCode": 11,
            "opt": true,
            "shift": true,
            "useLocalMonitor": true
        ])
        _ = try session.command("sendCanvasKeyDown", args: [
            "characters": "ˆ",
            "charactersIgnoringModifiers": "I",
            "keyCode": 34,
            "opt": true,
            "shift": true,
            "useLocalMonitor": true
        ])
        let cell0AfterMonitorAltShift = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(cell0AfterMonitorAltShift["cellText"] as? String, "CleanCell0", "⌥⇧C/T/B/I must never corrupt cell text with Ç/ˇ/ı/ˆ")
        XCTAssertEqual(cell0AfterMonitorAltShift["cellBackground"] as? Int, 0x11aa55)
        XCTAssertEqual(cell0AfterMonitorAltShift["cellColor"] as? Int, 0xaa2266)
        XCTAssertEqual(cell0AfterMonitorAltShift["gridBorder"] as? Int, 0x3366cc)
        XCTAssertEqual(
            cell0AfterMonitorAltShift["cellImageName"] as? String,
            bookmarkImageName,
            "Cross-tab LASTIMAGE (⌥⇧I) must repeat Nuvola symbol icon inserted in previous tab"
        )

        // Test direct `MetalCanvasView` (`useLocalMonitor: false`) on `[1]` (which has nested subgrid `[1, 0]` — `repeatPicture` applies recursively!)
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 1, "h": 1])
        for (ch, code) in [("Ç", 8), ("ˇ", 17), ("ˆ", 34)] {
            _ = try session.command("sendCanvasKeyDown", args: [
                "characters": ch,
                "keyCode": code,
                "opt": true,
                "shift": true,
                "useLocalMonitor": false
            ])
        }
        let cell1Direct = try session.command("getState", args: ["path": "1"])
        let cell1ChildDirect = try session.command("getState", args: ["path": "1.0"])
        XCTAssertEqual(cell1Direct["cellText"] as? String, "CleanCell1", "Direct MetalCanvasView ⌥⇧C/T/I must never type Ç/ˇ/ˆ")
        XCTAssertEqual(cell1Direct["cellBackground"] as? Int, 0x11aa55)
        XCTAssertEqual(cell1Direct["cellColor"] as? Int, 0xaa2266)
        XCTAssertEqual(cell1Direct["cellImageName"] as? String, bookmarkImageName)
        XCTAssertEqual(cell1ChildDirect["cellImageName"] as? String, bookmarkImageName, "LASTIMAGE must apply recursively to subgrid cells")

        // Also paste a new PNG image in Tab B (`PASTE` updates workbench `lastPicture`) -> switch back to original `tabA.cts` -> `LASTIMAGE` applies it!
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGPath": customPNGURL.path
        ])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 1])
        let pastedInTabB = try session.command("PASTE", args: ["path": "2"])
        let customImageName = try XCTUnwrap(pastedInTabB["cellImageName"] as? String)
        XCTAssertNotEqual(customImageName, bookmarkImageName)

        _ = try session.command("activateTab", args: ["path": docAURL.path])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 1])
        let repeatedInTabA = try session.command("LASTIMAGE", args: ["path": "2"])
        XCTAssertEqual(repeatedInTabA["cellImageName"] as? String, customImageName, "Cross-tab LASTIMAGE must reflect image pasted in Tab B")

        // 7. `COPYBM` selection cropping parity with `COPYSVG` (vs full-view `EXPIMAGE`)
        let fullPNGURL = tempDir.appendingPathComponent("full-view.png")
        _ = try session.command("exportFile", args: ["format": "EXPIMAGE", "path": fullPNGURL.path])
        let fullPNGDecoded = try TreeSheetsImageResampler.decodeRGBA(Data(contentsOf: fullPNGURL))

        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let afterCopyBM = try session.command("COPYBM")
        XCTAssertEqual(afterCopyBM["statusMessage"] as? String, "Bitmap copied to clipboard")
        let croppedSize = try XCTUnwrap(afterCopyBM["pasteboardPNGSize"] as? [Int])
        XCTAssertEqual(croppedSize.count, 2)
        XCTAssertGreaterThan(croppedSize[0], 0)
        XCTAssertLessThan(croppedSize[0], fullPNGDecoded.width, "COPYBM must crop PNG width to selected cell rather than full 2-column sheet")

        // 8. `localKeyMonitor` must NOT treat macOS arrow PUA scalars (`0xF700...0xF8FF`) as non-Latin letter shortcuts:
        //    `⌥+←` during inline editing must route to `MetalCanvasView` and jump caret left by word instead of scrolling canvas!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("setCellText", args: ["text": "Hello World"])
        _ = try session.command("beginEdit", args: ["mode": "end"])
        let afterOptLeft = try session.command("sendCanvasKeyDown", args: [
            "characters": "\u{F702}",
            "charactersIgnoringModifiers": "\u{F702}",
            "keyCode": 123,
            "opt": true,
            "useLocalMonitor": true
        ])
        XCTAssertEqual(afterOptLeft["isEditing"] as? Bool, true)
        let optLeftEdit = try XCTUnwrap(afterOptLeft["editingCaret"] as? [String: Any])
        XCTAssertEqual(optLeftEdit["start"] as? Int, 6, "⌥+← during inline edit must jump caret to start of 'World' (offset 6) instead of being hijacked to ALEFT scroll")
        XCTAssertEqual(optLeftEdit["end"] as? Int, 6)
    }

    // MARK: - 6. Wave 13: Print Preview Escape Isolation, Dialog Focus Restore, `NEW` Rows/Cols Auto-Sync, Inspector Image/Swatches/Formula Parity

    func testWave13PrintPreviewEscapeDialogFocusRestoreAndFormatInspectorMicroUXParity() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-wave13-ux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let docURL = tempDir.appendingPathComponent("wave13-ux.cts").standardizedFileURL

        // Create a sheet with a 120x80 embedded PNG in cell [0] + a child cell [0, 0] to test recursive formatting & live image metrics!
        var rgba = [UInt8](repeating: 255, count: 120 * 80 * 4)
        for p in 0..<(120 * 80) {
            rgba[p * 4] = 48
            rgba[p * 4 + 1] = 128
            rgba[p * 4 + 2] = 212
            rgba[p * 4 + 3] = 255
        }
        let pngData = try TreeSheetsImageResampler.encode(
            try RGBAPixelBuffer(width: 120, height: 80, data: rgba),
            format: .png
        )
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 80)
        let imgIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: pngData))
        var childGrid = try Grid(cols: 1, rows: 1, defaultWidth: 80)
        childGrid.cells[0].text = "ChildCell"
        sheet.root.modifyCell(at: [0]) {
            $0.text = "PhotoParent"
            $0.image = imgIdx
            $0.grid = childGrid
        }
        sheet.root.modifyCell(at: [1]) { $0.text = "Sibling" }
        try TreeSheetsCTS.writeCTS(sheet).write(to: docURL)

        let session = try launchSession(userDataDir: profileDir, isolated: true, files: [docURL])
        defer { session.terminateAndWait() }

        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        let auditReply = try session.command("testMicroUXAudit")
        let report = try XCTUnwrap(auditReply["microUXReport"] as? [String: Any])

        // 1. Print Preview modal: Escape closes Print Preview, restores MetalCanvasView focus, and stray typing behind Print Preview is blocked!
        XCTAssertEqual(report["printPreviewOpened"] as? Bool, true)
        XCTAssertEqual(report["strayKeyBlockedDuringPrintPreview"] as? Bool, true, "Keystrokes must not reach underlying MetalCanvasView while Print Preview is open")
        XCTAssertEqual(report["textUnchangedDuringPrintPreview"] as? Bool, true)
        XCTAssertEqual(report["printPreviewEscapeConsumed"] as? Bool, true)
        XCTAssertEqual(report["printPreviewClosedOnEscape"] as? Bool, true)
        XCTAssertEqual(report["canvasFocusedAfterPrintPreviewEscape"] as? Bool, true, "Escape on Print Preview must restore firstResponder to MetalCanvasView")

        // 2. Dialogs (`NEW` rows/cols auto-sync, `RESIZEVIEW`, `IMGDIM`, `HYPERLINK`, `EDITNOTE`) open & restore canvas focus
        XCTAssertEqual(report["newDialogAutoSyncedCols"] as? String, "15", "Editing rows in NEW dialog must auto-sync columns")
        XCTAssertEqual(report["newDialogIndependentColsKept"] as? String, "7", "Editing columns independently must break row->col auto-sync")
        XCTAssertEqual(report["newDialogIndependentRows"] as? String, "12")
        XCTAssertEqual(report["canvasFocusedAfterNewCancel"] as? Bool, true)

        XCTAssertEqual(report["dialogOpened_RESIZEVIEW"] as? String, "resizeImageInView")
        XCTAssertEqual(report["canvasFocusedAfter_RESIZEVIEW"] as? Bool, true)
        XCTAssertEqual(report["dialogOpened_IMGDIM"] as? String, "scaleOrResampleImage:resampleWidth")
        XCTAssertEqual(report["canvasFocusedAfter_IMGDIM"] as? Bool, true)
        XCTAssertEqual(report["dialogOpened_HYPERLINK"] as? String, "editHyperlink")
        XCTAssertEqual(report["canvasFocusedAfter_HYPERLINK"] as? Bool, true)
        XCTAssertEqual(report["dialogOpened_EDITNOTE"] as? String, "editNote")
        XCTAssertEqual(report["canvasFocusedAfter_EDITNOTE"] as? Bool, true)

        // 3. Format Inspector Image live metrics (`Resize in this view…` -> `Reset` -> `Remove`)
        XCTAssertEqual(report["photoShownBefore"] as? Int, 120)
        XCTAssertEqual(report["photoOriginalWidth"] as? Int, 120)
        XCTAssertEqual(report["photoShownAfterResize"] as? Int, 80)
        XCTAssertEqual(report["photoShownAfterReset"] as? Int, 120)
        XCTAssertEqual(report["photoRemovedMetricsNil"] as? Bool, true)

        // 4. Formula bar Escape reverts even with picker open; custom color & symbol icon recursive apply + outside click dismisses picker
        XCTAssertEqual(report["formulaRevertedEvenWithPickerOpen"] as? Bool, true)
        XCTAssertEqual(report["pickerClosedWhenFormulaFocused"] as? Bool, true)
        XCTAssertEqual(report["canvasFocusedAfterFormulaEscapeWithPicker"] as? Bool, true)
        XCTAssertEqual(report["customColorAppliedToCell"] as? Bool, true)
        XCTAssertEqual(report["lastIconUpdated"] as? Bool, true)
        XCTAssertEqual(report["lastPicturePopulated"] as? Bool, true)
        XCTAssertEqual(report["pickerClosedOnCanvasActivate"] as? Bool, true)

        // Verify recursive custom color & symbol icon actually reached child cell `[0, 0]`!
        let childState = try session.command("getState", args: ["path": "0.0"])
        XCTAssertEqual(childState["cellBackground"] as? Int, 0x2233cc, "Recursive custom color must apply to child subgrid cells")
        XCTAssertNotNil(childState["cellImageName"] as? String, "Recursive symbol icon must apply to child subgrid cells")
    }

    // MARK: - Wave 14: Tray (`TOTRAY`/`SINGLETRAY`), Recent Files Canonical Dedup, Explicit `RELOAD`, & `IMPOPML`/`EXPMD` Parity

    func testWave14TrayTOTRAYSINGLETRAYRecentFilesCanonicalDedupReloadAndExchangeParity() throws {
        // 1. Unit checks for `IMPOPML` case-insensitive tags + `_note` attribute & `EXPMD` root formula evaluation
        let opmlXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <OPML version="2.0">
          <Head><Title>Wave14</Title></Head>
          <Body>
            <Outline text="Project Alpha" _note="Important OPML note">
              <Outline title="Child Item"/>
            </Outline>
          </Body>
        </OPML>
        """
        let opmlSheet = try TreeSheetsExchange.fromXML(opmlXML)
        XCTAssertEqual(opmlSheet.cell(at: [0])?.text, "Project Alpha")
        XCTAssertEqual(opmlSheet.cell(at: [0])?.note, "Important OPML note")
        XCTAssertEqual(opmlSheet.cell(at: [0, 0])?.text, "Child Item")

        var formulaRootSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        formulaRootSheet.root.text = "=21*2"
        formulaRootSheet.root.type = 6
        formulaRootSheet.root.modifyCell(at: [0]) { $0.text = "Leaf" }
        let mdOut = TreeSheetsExchange.exportMarkdown(formulaRootSheet)
        XCTAssertTrue(mdOut.hasPrefix("# 42\n"), "EXPMD must evaluate root formula cell for top-level heading, got: \(mdOut)")

        // 2. End-to-end headless `TreeSheetsApp` checks for `TOTRAY`, `SINGLETRAY`, Recent Files symlink dedup, `FILE1`, `CLEARRECENT`, & `RELOAD`
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave14-desktop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let realCTS = tempDir.appendingPathComponent("alpha.cts")
        let symlinkCTS = tempDir.appendingPathComponent("alpha-link.cts")

        var initialSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        initialSheet.root.modifyCell(at: [0]) { $0.text = "OriginalDiskText" }
        initialSheet.root.modifyCell(at: [1]) { $0.text = "Col2" }
        try TreeSheetsCTS.writeCTS(initialSheet).write(to: realCTS)
        try FileManager.default.createSymbolicLink(at: symlinkCTS, withDestinationURL: realCTS)

        let session = try launchSession(userDataDir: configDir, isolated: false, files: [realCTS])
        defer { session.terminateAndWait() }

        // 2a. `TOTRAY` + `SINGLETRAY` double-click vs single-click restore (`upstream/src/tsframe.h:2085-2112, 2286-2294`)
        _ = try session.command("setPreference", args: ["id": "TOTRAY", "value": true])
        _ = try session.command("setPreference", args: ["id": "SINGLETRAY", "value": false])
        let afterMinTray = try session.command("windowMinimize")
        XCTAssertEqual(afterMinTray["windowMinimized"] as? Bool, true)
        XCTAssertEqual(afterMinTray["trayVisible"] as? Bool, true, "Minimizing with TOTRAY=true must activate tray icon")

        // Single click must NOT restore when `SINGLETRAY == false`
        let afterSingleClick = try session.command("triggerTrayClick", args: ["clickCount": 1])
        XCTAssertEqual(afterSingleClick["windowMinimized"] as? Bool, true)
        XCTAssertEqual(afterSingleClick["trayVisible"] as? Bool, true)

        // Double click restores window and hides tray icon!
        let afterDoubleClick = try session.command("triggerTrayClick", args: ["clickCount": 2])
        XCTAssertEqual(afterDoubleClick["windowMinimized"] as? Bool, false)
        XCTAssertEqual(afterDoubleClick["trayVisible"] as? Bool, false)

        // Enable `SINGLETRAY = true`: single click restores immediately!
        _ = try session.command("setPreference", args: ["id": "SINGLETRAY", "value": true])
        let afterMinTray2 = try session.command("windowMinimize")
        XCTAssertEqual(afterMinTray2["trayVisible"] as? Bool, true)
        let afterSingleClickEnabled = try session.command("triggerTrayClick", args: ["clickCount": 1])
        XCTAssertEqual(afterSingleClickEnabled["windowMinimized"] as? Bool, false)
        XCTAssertEqual(afterSingleClickEnabled["trayVisible"] as? Bool, false)

        // 2b. Recent Files canonical symlink deduplication & `CLEARRECENT`
        _ = try session.command("openFile", args: ["path": symlinkCTS.path])
        let stateAfterSymlink = try session.command("getState")
        let recents = (stateAfterSymlink["recentFiles"] as? [String]) ?? []
        XCTAssertEqual(recents.count, 1, "Opening same file via symlink must deduplicate Recent Files canonically, got: \(recents)")

        // 2c. Explicit `RELOAD` command reloads external disk update on clean tab & prompts conflict on dirty tab
        var updatedSheet = initialSheet
        updatedSheet.root.modifyCell(at: [0]) { $0.text = "ReloadedFromDisk" }
        try TreeSheetsCTS.writeCTS(updatedSheet).write(to: realCTS)
        _ = try session.command("runCommand", args: ["id": "RELOAD"])
        let stateAfterReload = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(stateAfterReload["cellText"] as? String, "ReloadedFromDisk", "RELOAD must reload clean tab from disk")

        // Make tab dirty, edit disk again, run `RELOAD` -> must open `dirtyReloadConflict` dialog rather than silently discarding edits!
        _ = try session.command("setCellText", args: ["path": [0], "text": "UnsavedLocalEdit"])
        updatedSheet.root.modifyCell(at: [0]) { $0.text = "ThirdDiskVersion" }
        try TreeSheetsCTS.writeCTS(updatedSheet).write(to: realCTS)
        _ = try session.command("runCommand", args: ["id": "RELOAD"])
        let stateConflict = try session.command("getState")
        let dialogDict = try XCTUnwrap(stateConflict["activeDialog"] as? [String: Any])
        XCTAssertEqual(dialogDict["kind"] as? String, "dirtyReloadConflict")

        // 2d. `CLEARRECENT` empties Recent Files cleanly
        _ = try session.command("runCommand", args: ["id": "CLEARRECENT"])
        let stateCleared = try session.command("getState")
        XCTAssertEqual((stateCleared["recentFiles"] as? [String]) ?? ["nonempty"], [])
    }

    /// Wave 15: End-to-end headless `TreeSheetsApp` checks for Live Hover Status Bar preview (`upstream/src/tscanvas.h:102-104`,
    /// `tsframe.h:2431-2473`), `SEARCHNEXT` empty-search cell seeding (`document.h:2807-2821`), `FILTEREDITRANGE`/`TAGFILTER` aliases,
    /// live `FILTERSHOWROWS`/`FILTERSHOWSUBGRIDS` re-expansion (`document.h:2962-2979`), and `REPLACE*` status messages.
    func testWave15HoverStatusBarLivePreviewFilterAliasesLiveExpansionAndSearchSeeding() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave15-wb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let ctsURL = tempDir.appendingPathComponent("wave15.cts")

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 60)
        sheet.root.grid!.widths = [45, 95]
        sheet.root.grid![0, 0].text = "Alpha"
        sheet.root.grid![0, 0].size = 0
        sheet.root.grid![0, 0].edited = 1_700_000_000_000
        sheet.root.grid![1, 0].text = "Bravo"
        sheet.root.grid![1, 0].size = -3 // display Size = 3
        sheet.root.grid![1, 0].edited = 1_700_086_400_000
        var nested = try Grid(cols: 1, rows: 1, defaultWidth: 33)
        nested.cells[0].text = "NestedCell"
        nested.cells[0].size = 2 // display Size = -2
        nested.cells[0].edited = 1_700_172_800_000
        sheet.root.grid![1, 0].grid = nested
        sheet.root.grid![0, 1].text = "Charlie"
        sheet.root.grid![1, 1].text = "Alpha"
        sheet.setTag("Alpha", background: 0xffe0e0, foreground: 0xcc0000)
        try TreeSheetsCTS.writeCTS(sheet).write(to: ctsURL)

        let session = try launchSession(userDataDir: configDir, isolated: true, files: [ctsURL])
        defer { session.terminateAndWait() }
        _ = try session.command("setLanguage", args: ["lang": "en"])

        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let baseState = try session.command("setStatusMessage", args: ["text": "Transient Saved Message"])
        let revBeforeHover = try XCTUnwrap(baseState["revisionToken"] as? Int)
        let selFields = try XCTUnwrap(baseState["statusBarFields"] as? [String])
        XCTAssertEqual(selFields[0], "Transient Saved Message")
        XCTAssertEqual(selFields[2], "Width 45-95")
        XCTAssertEqual(selFields[3], "Size 0-3")
        XCTAssertEqual(selFields[4], "2 cells")

        // 1. Hover over nested cell `[1, 0]` (`Width 33`, `Size -2`):
        //    - MUST update Fields 1–3 to hovered nested cell
        //    - MUST preserve Field 0 (`Transient Saved Message`) and Field 4 (`2 cells`) (`UpdateStatus(doc->hover, false)`)
        //    - MUST NOT bump `workbench.revisionToken` (zero SwiftUI full-window / Metal redraw thrash!)
        let hoverState = try session.command("setHoverSelection", args: ["grid": [1], "x": 0, "y": 0, "w": 1, "h": 1])
        XCTAssertEqual(hoverState["revisionToken"] as? Int, revBeforeHover, "Hover status preview must NOT bump revisionToken")
        let hoverFields = try XCTUnwrap(hoverState["statusBarFields"] as? [String])
        XCTAssertEqual(hoverFields[0], "Transient Saved Message", "Hover must NOT overwrite transient Field 0 status message")
        XCTAssertEqual(hoverFields[2], "Width 33", "Hover over nested cell must resolve Width from hovered cell's own grid")
        XCTAssertEqual(hoverFields[3], "Size -2")
        XCTAssertEqual(hoverFields[4], "2 cells", "Hover must preserve selection count in Field 4 (updateamount == false)")

        // 2. Clearing hover (mouse exit) restores selection fields cleanly without bumping revisionToken
        let clearedHover = try session.command("setHoverSelection", args: ["clear": true])
        XCTAssertEqual(clearedHover["revisionToken"] as? Int, revBeforeHover)
        XCTAssertEqual(clearedHover["statusBarFields"] as? [String], selFields)

        // 3. Re-hover, then selecting/mutating restores selection status (`UpdateStatus(doc->selected, true)`)
        let hoverRight = try session.command("setHoverSelection", args: ["grid": [], "x": 1, "y": 0, "w": 1, "h": 1])
        XCTAssertEqual((hoverRight["statusBarFields"] as? [String])?[2], "Width 95")
        let afterSelect = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        XCTAssertEqual((afterSelect["statusBarFields"] as? [String])?[2], "Width 45")

        // 4. `SEARCHNEXT` with empty search string seeds search from single selected cell (`upstream/src/document.h:2807-2821`)
        _ = try session.command("setSearch", args: ["text": ""])
        let afterSeed = try session.command("runCommand", args: ["id": "SEARCHNEXT"])
        XCTAssertEqual(afterSeed["searchQuery"] as? String, "Alpha", "SEARCHNEXT with empty query must seed search from selected cell")
        XCTAssertEqual(afterSeed["findMode"] as? String, "find")
        let afterNext = try session.command("runCommand", args: ["id": "SEARCHNEXT"])
        XCTAssertEqual(afterNext["selectedPath"] as? [Int], [3], "Second SEARCHNEXT must jump to next 'Alpha' match at [3]")

        // 5. `FILTERS` + live `FILTERSHOWROWS` / `FILTERSHOWSUBGRIDS` toggle re-expansion (`upstream/src/document.h:2962-2979`)
        _ = try session.command("setSearch", args: ["text": "Bravo"])
        _ = try session.command("setPreference", args: ["id": "FILTERSHOWROWS", "value": false])
        _ = try session.command("setPreference", args: ["id": "FILTERSHOWSUBGRIDS", "value": false])
        let afterFilterS = try session.command("runCommand", args: ["id": "FILTERS"])
        XCTAssertEqual(afterFilterS["filteredPaths"] as? [String], ["1"])
        let afterShowSub = try session.command("runCommand", args: ["id": "FILTERSHOWSUBGRIDS"])
        XCTAssertEqual(afterShowSub["filteredPaths"] as? [String], ["1", "1.0"], "Toggling FILTERSHOWSUBGRIDS must immediately expand active filter")
        let afterShowRows = try session.command("runCommand", args: ["id": "FILTERSHOWROWS"])
        XCTAssertEqual(afterShowRows["filteredPaths"] as? [String], ["0", "1", "1.0"], "Toggling FILTERSHOWROWS must immediately expand active filter row")
        _ = try session.command("runCommand", args: ["id": "FILTERSHOWROWS"])
        let afterCollapsed = try session.command("runCommand", args: ["id": "FILTERSHOWSUBGRIDS"])
        XCTAssertEqual(afterCollapsed["filteredPaths"] as? [String], ["1"], "Toggling both options off must collapse back to raw matches")

        // 6. `FILTEREDITRANGE` & `TAGFILTER` aliases dispatch cleanly (`upstream/src/document.h:2908, 2940`)
        let afterRangeCmd = try session.command("runCommand", args: ["id": "FILTEREDITRANGE"])
        XCTAssertEqual((afterRangeCmd["activeDialog"] as? [String: Any])?["kind"] as? String, "filterDateRange")
        let afterTagCmd = try session.command("runCommand", args: ["id": "TAGFILTER"])
        XCTAssertEqual((afterTagCmd["activeDialog"] as? [String: Any])?["kind"] as? String, "filterByTag")
        let afterMultiTag = try session.command("filterByTag", args: ["tags": ["Alpha"]])
        XCTAssertEqual(afterMultiTag["filteredPaths"] as? [String], ["0", "3"])

        // 7. `REPLACEALL` status messages & control-char filtering (`upstream/src/document.h:2866-2887`)
        _ = try session.command("setSearch", args: ["text": ""])
        let noSearchResp = try session.command("runCommand", args: ["id": "REPLACEALL"])
        XCTAssertEqual(noSearchResp["statusMessage"] as? String, "No search.")
        _ = try session.command("setSearch", args: ["text": "Alpha"])
        _ = try session.command("setReplace", args: ["text": "Omega\u{0007}"])
        _ = try session.command("runCommand", args: ["id": "REPLACEALL"])
        let replacedCell = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(replacedCell["cellText"] as? String, "Omega ", "REPLACEALL must filter control chars to spaces one-for-one (upstream/src/document.h:2871, text.h:24-29)")
        XCTAssertEqual(replacedCell["statusMessage"] as? String, "Text has been replaced.")
    }
}
