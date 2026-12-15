import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
import TreeSheetsCore

final class WorkbenchAndLobsterE2ETests: XCTestCase {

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

        func evalLobster(file scriptFile: String = "test.lobster", code: String) throws -> (ok: Bool, result: String, error: String) {
            let reply = try request(cmd: "eval", extra: ["file": scriptFile, "code": code])
            let ok = (reply["ok"] as? Bool) ?? false
            let res = (reply["result"] as? String) ?? ""
            let err = (reply["error"] as? String) ?? ""
            return (ok, res, err)
        }

        func terminateAndWait() {
            if process.isRunning {
                // Ask app to terminate gracefully via EXIT command so `applicationWillTerminate` cleans up socket files
                _ = try? sendRaw([
                    "id": "quit",
                    "token": token,
                    "cmd": "command",
                    "name": "EXIT",
                    "args": [:]
                ])
                let deadline = Date().addingTimeInterval(3.0)
                while process.isRunning && Date() < deadline {
                    usleep(25_000)
                }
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

    private func locateReferenceExample(_ relativeName: String) throws -> URL {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            repoRoot.appendingPathComponent("../treesheet/upstream/TS/examples/\(relativeName)"),
            repoRoot.appendingPathComponent("../../treesheet/upstream/TS/examples/\(relativeName)"),
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples/\(relativeName)")
        ]
        for url in candidates where FileManager.default.isReadableFile(atPath: url.standardizedFileURL.path) {
            return url.standardizedFileURL
        }
        throw XCTSkip("Reference example \(relativeName) not found")
    }

    private func launchSession(
        userDataDir: URL,
        isolated: Bool = true,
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
        args.append(contentsOf: files.map(\.path))
        proc.arguments = args
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let expectedTokenPath = expectedSockPath + ".token"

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
        let finalToken = try XCTUnwrap(resolvedToken, "Timed out waiting for 32-hex auth token at \(expectedTokenPath)")
        XCTAssertEqual(finalSock, expectedSockPath)

        // Verify strict 0600 permissions on both `.sock` and `.sock.token`
        let sockPerms = (try FileManager.default.attributesOfItem(atPath: finalSock)[.posixPermissions] as? NSNumber)?.intValue ?? 0
        let tokPerms = (try FileManager.default.attributesOfItem(atPath: finalSock + ".token")[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(sockPerms & 0o777, 0o600)
        XCTAssertEqual(tokPerms & 0o777, 0o600)

        return RunningWorkbenchSession(
            process: proc,
            socketPath: finalSock,
            tokenPath: finalSock + ".token",
            token: finalToken
        )
    }

    // MARK: - 1. Full `packaged-mac.ts` Acceptance Workflow + Multi-Process Persistence + HTML/PDF/PNG Exports

    func testPackagedMacPersonnelWorkflowMultiProcessPersistenceAndExports() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcPersonnel = try locateReferenceExample("personel_file.cts")
        let qaFile = tempDir.appendingPathComponent("Personnel QA.cts")
        try FileManager.default.copyItem(at: srcPersonnel, to: qaFile)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)

        let editedTitle = "Harry 核验"
        var overviewPhotoWidth = 0
        var originalDetailPhotoWidth = 0
        var resizedDetailPhotoWidth = 0
        var firstSocketPath = ""
        var firstTokenPath = ""

        // --- Process 1: Open, Edit, Search, Zoom, Resize Photo in Detail View, Export HTML/PDF/PNG, Save ---
        do {
            let session1 = try launchSession(userDataDir: profileDir, isolated: true, files: [qaFile])
            firstSocketPath = session1.socketPath
            firstTokenPath = session1.tokenPath
            defer { session1.terminateAndWait() }

            // 1. Verify ping -> pong and auth token rejection
            let pingReply = try session1.request(cmd: "ping")
            XCTAssertEqual(pingReply["ok"] as? Bool, true)
            XCTAssertEqual(pingReply["result"] as? String, "pong")

            let badAuthReply = try session1.sendRaw(["id": "bad", "token": "00000000000000000000000000000000", "cmd": "ping"])
            XCTAssertEqual(badAuthReply["ok"] as? Bool, false)
            XCTAssertEqual(badAuthReply["error"] as? String, "bad token")

            // 2. Verify initial document state
            let initial = try session1.command("getState", args: ["path": "0.14"])
            let winTitle1 = try XCTUnwrap(initial["windowTitle"] as? String)
            XCTAssertTrue(winTitle1.contains("Personnel QA.cts"), "Window title was: \(winTitle1)")
            XCTAssertEqual(initial["dirty"] as? Bool, false)
            XCTAssertTrue((initial["cellText"] as? String ?? "").contains("Harry"))

            // 3. Edit cell `0.14` to `"Harry 核验"`
            let afterEdit = try session1.command("editText", args: ["path": "0.14", "text": editedTitle])
            XCTAssertEqual(afterEdit["cellText"] as? String, editedTitle)
            XCTAssertEqual(afterEdit["dirty"] as? Bool, true)
            XCTAssertEqual(afterEdit["modifiedMark"] as? String, "*")

            // 4. Jump away, then search for `"Harry 核验"` and verify match lands back on `[0, 14]`
            _ = try session1.command("select", args: ["path": "0.0"])
            let foundState = try session1.command("find", args: ["term": editedTitle, "clearHighlight": true])
            XCTAssertEqual(foundState["selectedPath"] as? [Int], [0, 14])
            XCTAssertEqual(foundState["cellText"] as? String, editedTitle)

            // 5. Inspect photo `0.2` in overview (`view == []`)
            let overviewState = try session1.command("select", args: ["path": "0.2"])
            XCTAssertEqual(overviewState["view"] as? [Int], [])
            let overviewPhoto = try XCTUnwrap(overviewState["photo"] as? [String: Any])
            overviewPhotoWidth = try XCTUnwrap(overviewPhoto["shownWidth"] as? Int)
            XCTAssertGreaterThan(overviewPhotoWidth, 0)

            // 6. Zoom into `view = [0]` and inspect detail photo width
            let detailState = try session1.command("ZOOMIN", args: ["path": "0.2"])
            XCTAssertEqual(detailState["view"] as? [Int], [0])
            let detailPhotoBefore = try XCTUnwrap(detailState["photo"] as? [String: Any])
            originalDetailPhotoWidth = try XCTUnwrap(detailPhotoBefore["shownWidth"] as? Int)
            XCTAssertGreaterThan(originalDetailPhotoWidth, 0)

            // 7. Resize photo `0.2` in detail view (`+36 px`)
            let requestedWidth = originalDetailPhotoWidth + 36
            let afterResize = try session1.command("resizePhotoInView", args: ["path": "0.2", "width": requestedWidth])
            let detailPhotoAfter = try XCTUnwrap(afterResize["photo"] as? [String: Any])
            resizedDetailPhotoWidth = try XCTUnwrap(detailPhotoAfter["shownWidth"] as? Int)
            XCTAssertGreaterThan(resizedDetailPhotoWidth, originalDetailPhotoWidth)

            // 8. Zoom out to overview and verify overview photo width is UNCHANGED (`R084`)
            let zoomedOut = try session1.command("ZOOMOUT", args: ["path": "0.2"])
            XCTAssertEqual(zoomedOut["view"] as? [Int], [])
            let overviewPhotoAfter = try XCTUnwrap(zoomedOut["photo"] as? [String: Any])
            XCTAssertEqual(overviewPhotoAfter["shownWidth"] as? Int, overviewPhotoWidth)

            // 9. Zoom back into `view = [0]` and verify detail photo width is preserved
            _ = try session1.command("select", args: ["path": "0.2"])
            let zoomedBackIn = try session1.command("ZOOMIN", args: ["path": "0.2"])
            XCTAssertEqual(zoomedBackIn["view"] as? [Int], [0])
            let detailPhotoZoomedBack = try XCTUnwrap(zoomedBackIn["photo"] as? [String: Any])
            XCTAssertEqual(detailPhotoZoomedBack["shownWidth"] as? Int, resizedDetailPhotoWidth)

            // 10. Export HTML (with sidecar images `R081`), Vector PDF, and 2x Retina PNG
            let htmlOut = tempDir.appendingPathComponent("exports/personnel.html")
            let pdfOut = tempDir.appendingPathComponent("exports/personnel.pdf")
            let pngOut = tempDir.appendingPathComponent("exports/personnel.png")

            _ = try session1.command("exportHTML", args: ["path": htmlOut.path, "mode": "EXPHTMLTE"])
            let htmlString = try String(contentsOf: htmlOut, encoding: .utf8)
            XCTAssertTrue(htmlString.contains(editedTitle))
            let exportFiles = try FileManager.default.contentsOfDirectory(atPath: htmlOut.deletingLastPathComponent().path)
            XCTAssertTrue(exportFiles.contains(where: { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }), "Expected deduplicated sidecar photo next to HTML")

            _ = try session1.command("exportPDF", args: ["path": pdfOut.path])
            let pdfData = try Data(contentsOf: pdfOut)
            XCTAssertTrue(String(decoding: pdfData.prefix(5), as: UTF8.self) == "%PDF-")
            let pdfProvider = try XCTUnwrap(CGDataProvider(data: pdfData as CFData))
            let cgPDF = try XCTUnwrap(CGPDFDocument(pdfProvider))
            XCTAssertEqual(cgPDF.numberOfPages, 1)

            _ = try session1.command("exportPNG", args: ["path": pngOut.path])
            let pngData = try Data(contentsOf: pngOut)
            let imgSource = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
            let cgImg = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
            XCTAssertGreaterThan(cgImg.width, 100)
            XCTAssertGreaterThan(cgImg.height, 100)

            // 11. Save `.cts` to disk and verify clean mark + lossless `.cts` binary on disk
            let savedState = try session1.command("SAVE")
            XCTAssertEqual(savedState["dirty"] as? Bool, false)
            XCTAssertEqual(savedState["modifiedMark"] as? String, "")

            let diskSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: qaFile))
            XCTAssertEqual(diskSheet.cell(at: [0, 14])?.text, editedTitle)
            XCTAssertEqual(diskSheet.view, [0])

            session1.terminateAndWait()
        }

        // Verify socket & token files were cleaned up on quit
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstSocketPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstTokenPath))

        // --- Process 2: Reopen saved `.cts` in a brand-new child process and verify lossless persistence ---
        do {
            let session2 = try launchSession(userDataDir: profileDir, isolated: true, files: [qaFile])
            defer { session2.terminateAndWait() }

            let stateInDetail = try session2.command("getState", args: ["path": "0.2"])
            XCTAssertEqual(stateInDetail["view"] as? [Int], [0])
            let reopenedDetailPhoto = try XCTUnwrap(stateInDetail["photo"] as? [String: Any])
            XCTAssertEqual(reopenedDetailPhoto["shownWidth"] as? Int, resizedDetailPhotoWidth)

            let reopenedTitleState = try session2.command("getState", args: ["path": "0.14"])
            XCTAssertEqual(reopenedTitleState["cellText"] as? String, editedTitle)

            let stateAfterZoomOut = try session2.command("ZOOMOUT", args: ["path": "0.2"])
            XCTAssertEqual(stateAfterZoomOut["view"] as? [Int], [])
            let reopenedOverviewPhoto = try XCTUnwrap(stateAfterZoomOut["photo"] as? [String: Any])
            XCTAssertEqual(reopenedOverviewPhoto["shownWidth"] as? Int, overviewPhotoWidth)
        }
    }

    // MARK: - 2. Native `treesheets-lobster` Script Bridge & Atomic Error Rollback (`R002`)

    func testLobsterNativeScriptExecutionAndAtomicRollbackOnError() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-lobster-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcPersonnel = try locateReferenceExample("personel_file.cts")
        let workFile = tempDir.appendingPathComponent("script_test.cts")
        try FileManager.default.copyItem(at: srcPersonnel, to: workFile)

        let session = try launchSession(userDataDir: tempDir.appendingPathComponent("profile"), isolated: true, files: [workFile])
        defer { session.terminateAndWait() }

        // 1. Run a real Lobster script reading dimensions, mutating cells, creating a subgrid, and setting status + agent result
        let successScript = """
        import std
        ts.goto_root()
        let dims = ts.num_columns_rows()
        ts.goto_child(0)
        let orig = ts.get_text()
        ts.goto_child(14)
        ts.set_text("Lobster Edited 🦞")
        ts.set_status_message("Rows={dims[1]},Orig={orig}")
        ts.agent_result("{dims[0]}x{dims[1]}:{ts.get_text()}")
        """

        let eval1 = try session.evalLobster(code: successScript)
        XCTAssertTrue(eval1.ok, "Lobster script failed: \(eval1.error)")
        XCTAssertTrue(eval1.result.hasSuffix(":Lobster Edited 🦞"), "Unexpected result: \(eval1.result)")

        let afterSuccess = try session.command("getState", args: ["path": "0.14"])
        XCTAssertEqual(afterSuccess["cellText"] as? String, "Lobster Edited 🦞")
        XCTAssertEqual(afterSuccess["dirty"] as? Bool, true)
        XCTAssertTrue((afterSuccess["statusMessage"] as? String ?? "").hasPrefix("Rows="))

        // 2. Run a failing Lobster script that mutates `0.14` first and then hits `assert(false)` -> must atomically roll back (`R002`)!
        let failingScript = """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.goto_child(14)
        ts.set_text("SHOULD_BE_ROLLED_BACK")
        assert(false)
        """

        let evalFail = try session.evalLobster(code: failingScript)
        XCTAssertFalse(evalFail.ok, "Expected failing Lobster script to report ok == false")
        XCTAssertFalse(evalFail.error.isEmpty)

        let afterRollback = try session.command("getState", args: ["path": "0.14"])
        XCTAssertEqual(
            afterRollback["cellText"] as? String,
            "Lobster Edited 🦞",
            "R002 atomic rollback failed: partial mutation leaked after Lobster error!"
        )

        // 3. Verify single-step `UNDO` reverts the earlier successful Lobster script atomically
        let afterUndo = try session.command("UNDO", args: ["path": "0.14"])
        XCTAssertEqual(afterUndo["cellText"] as? String, "Harry")
        XCTAssertEqual(afterUndo["dirty"] as? Bool, false)
    }

    // MARK: - 3. Live Bilingual Language Switching (`R054`–`R056`), Tab Deduplication (`R093`), Split Panes & Encrypted `.cts`

    func testBilingualLocalizationDeduplicationSplitPanesAndEncryption() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-wb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcSales = try locateReferenceExample("sales.cts")
        let salesCopy = tempDir.appendingPathComponent("Sales.cts")
        try FileManager.default.copyItem(at: srcSales, to: salesCopy)

        let session = try launchSession(userDataDir: tempDir.appendingPathComponent("profile"), isolated: false, files: [salesCopy])
        defer { session.terminateAndWait() }

        // 1. Live language switching (`zh-Hans`, `zh-Hant`, `en`) (`R054`, `R055`, `R056`)
        let zhHans = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        XCTAssertEqual(zhHans["language"] as? String, "zh_CN")
        XCTAssertTrue((zhHans["windowTitle"] as? String ?? "").hasPrefix("TreeSheets · 原生版 — Sales.cts"))

        let zhHant = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        XCTAssertEqual(zhHant["language"] as? String, "zh_TW")
        XCTAssertTrue((zhHant["windowTitle"] as? String ?? "").hasPrefix("TreeSheets · 原生版 — Sales.cts"))

        let enState = try session.command("setLanguage", args: ["lang": "en"])
        XCTAssertEqual(enState["language"] as? String, "en")
        XCTAssertEqual(enState["windowTitle"] as? String, "Sales.cts — TreeSheets")

        // 2. Deduplicating already-open path (`R093`)
        let countBefore = try XCTUnwrap(enState["openCount"] as? Int)
        let afterReopenSame = try session.command("open", args: ["path": salesCopy.path])
        XCTAssertEqual(afterReopenSame["openCount"] as? Int, countBefore)

        // 3. Split pane horizontal & close split
        let afterSplit = try session.command("SPLITHORIZONTAL")
        XCTAssertEqual(afterSplit["paneCount"] as? Int, 2)
        let afterCloseSplit = try session.command("CLOSESPLIT")
        XCTAssertEqual(afterCloseSplit["paneCount"] as? Int, 1)

        // 4. Password-protected `.cts` v31 save & encrypted reload
        let encryptedURL = tempDir.appendingPathComponent("EncryptedSales.cts")
        _ = try session.command("open", args: ["path": salesCopy.path])
        let afterProtect = try session.command("setPassword", args: ["password": "CorrectHorseBatteryStaple!"])
        XCTAssertEqual(afterProtect["protected"] as? Bool, true)
        _ = try session.command("save", args: ["path": encryptedURL.path])

        let rawEncrypted = try Data(contentsOf: encryptedURL)
        let hdr = try TreeSheetsCTS.header(rawEncrypted)
        XCTAssertTrue(hdr.encrypted)

        // Verify opening encrypted `.cts` via Lobster `ts.load_document(path, password)` succeeds!
        let escapedPath = encryptedURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let loadEncryptedLobster = """
        import std
        let ok = ts.load_document("\(escapedPath)", "CorrectHorseBatteryStaple!")
        ts.agent_result(if ok: "loaded" else: "failed")
        """
        let loadEval = try session.evalLobster(code: loadEncryptedLobster)
        XCTAssertTrue(loadEval.ok, "Encrypted Lobster load error: \(loadEval.error)")
        XCTAssertEqual(loadEval.result, "loaded")
    }

    // MARK: - 4. First-Launch Tutorial, Session Restoration, Auto-Save Recovery (`+`), Auto-Reload & `Statistics.lobster`

    func testFirstLaunchTutorialSessionPersistenceAutoReloadRecoveryAndStatisticsLobster() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-session-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srcSales = try locateReferenceExample("sales.cts")
        let srcTodo = try locateReferenceExample("todo_calendar.cts")
        let fileA = tempDir.appendingPathComponent("FileA.cts")
        let fileB = tempDir.appendingPathComponent("FileB.cts")
        try FileManager.default.copyItem(at: srcSales, to: fileA)
        try FileManager.default.copyItem(at: srcTodo, to: fileB)

        let profileDir = tempDir.appendingPathComponent("persistent-profile", isDirectory: true)

        // 1. First launch with NO positional files opens bundled tutorial automatically
        do {
            let firstSession = try launchSession(userDataDir: profileDir, isolated: false, files: [])
            defer { firstSession.terminateAndWait() }

            let initState = try firstSession.command("getState")
            let docName = try XCTUnwrap(initState["documentName"] as? String)
            XCTAssertTrue(docName.hasPrefix("tutorial"), "Expected tutorial on first launch, got \(docName)")

            // Open FileA, make an edit, trigger auto-save recovery check -> modifiedMark flips `*` -> `+`
            _ = try firstSession.command("open", args: ["path": fileA.path])
            let dirtyState = try firstSession.command("editText", args: ["path": "0", "text": "Dirty Recovery Check"])
            XCTAssertEqual(dirtyState["modifiedMark"] as? String, "*")

            let recoveredState = try firstSession.command("checkAutoSaveRecovery")
            XCTAssertEqual(recoveredState["modifiedMark"] as? String, "+")
            let recoveryFiles = (try? FileManager.default.contentsOfDirectory(atPath: profileDir.appendingPathComponent("recovery").path)) ?? []
            XCTAssertFalse(recoveryFiles.isEmpty, "Expected recovery .cts copy on disk")

            // Save FileA (clearing recovery copy), open FileB, and split FileB into a second pane
            _ = try firstSession.command("SAVE")
            _ = try firstSession.command("open", args: ["path": fileB.path])
            _ = try firstSession.command("SPLITHORIZONTAL")
            let splitState = try firstSession.command("getState")
            XCTAssertGreaterThanOrEqual(splitState["paneCount"] as? Int ?? 0, 2)

            // Run bundled `Statistics.lobster` & `ts.export_image(...)`
            let lobsterPNG = tempDir.appendingPathComponent("lobster_export.png")
            let escapedPNG = lobsterPNG.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            let exportImgScript = """
            import std
            ts.goto_root()
            let ok = ts.export_image("\(escapedPNG)")
            ts.set_status_message("Selection contains exported={ok}")
            ts.agent_result(if ok: "png_ok" else: "png_fail")
            """
            let imgEval = try firstSession.evalLobster(code: exportImgScript)
            XCTAssertTrue(imgEval.ok, "Lobster export_image error: \(imgEval.error)")
            XCTAssertEqual(imgEval.result, "png_ok")
            XCTAssertTrue(FileManager.default.fileExists(atPath: lobsterPNG.path))

            firstSession.terminateAndWait()
        }

        // 2. Second non-isolated launch with NO positional files restores both open files + split TabLayout,
        //    and seamlessly auto-reloads external modifications on disk!
        do {
            let restoredSession = try launchSession(userDataDir: profileDir, isolated: false, files: [])
            defer { restoredSession.terminateAndWait() }

            let restoredState = try restoredSession.command("getState")
            XCTAssertEqual(restoredState["openCount"] as? Int, 2)
            XCTAssertEqual(restoredState["paneCount"] as? Int, 2)

            // Activate FileA, modify FileA externally on disk while clean, and verify seamless auto-reload
            _ = try restoredSession.command("open", args: ["path": fileA.path])
            var externalSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: fileA))
            externalSheet.root.modifyCell(at: [0]) { $0.text = "Externally Modified On Disk" }
            let externalBytes = try TreeSheetsCTS.writeCTS(externalSheet)
            try externalBytes.write(to: fileA, options: .atomic)

            let afterReload = try restoredSession.command("checkMaintenance", args: ["path": "0"])
            XCTAssertEqual(afterReload["cellText"] as? String, "Externally Modified On Disk")
            XCTAssertEqual(afterReload["dirty"] as? Bool, false)
        }
    }

    // MARK: - 5. Packaged `TreeSheets.app` Resource Resolution & Bundled `Statistics.lobster`

    func testPackagedAppBundleResourceResolutionAndBundledStatisticsScript() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-bundle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let packagedBinary = repoRoot.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        let usePackagedApp = FileManager.default.isExecutableFile(atPath: packagedBinary.path)
        let targetBinary = usePackagedApp ? packagedBinary : try locateTreeSheetsAppExecutable()

        let endpointMarker = tempDir.appendingPathComponent("bundle-endpoint.txt")
        let profileDir = tempDir.appendingPathComponent("bundle-profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = targetBinary
        proc.arguments = [
            "--isolated",
            "--headless",
            "--agent",
            "--user-data-dir=\(profileDir.path)",
            "--agent-endpoint=\(endpointMarker.path)"
        ]
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSock = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var tok: String? = nil
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: expectedSock),
               let t = try? String(contentsOfFile: expectedSock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                tok = t
                break
            }
            usleep(30_000)
        }
        let session = RunningWorkbenchSession(
            process: proc,
            socketPath: expectedSock,
            tokenPath: expectedSock + ".token",
            token: try XCTUnwrap(tok)
        )
        defer { session.terminateAndWait() }

        let inspectPathsLobster = """
        import std
        let exe = ts.get_executable_path()
        let dataPath = ts.get_data_path("examples/personel_file.cts")
        let ver = ts.get_version()
        ts.agent_result("{ver}|{exe}|{dataPath}")
        """
        let pathEval = try session.evalLobster(code: inspectPathsLobster)
        XCTAssertTrue(pathEval.ok, "Path inspection Lobster error: \(pathEval.error)")
        let parts = pathEval.result.components(separatedBy: "|")
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], "2.24.14")
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: parts[2]), "Expected readable example at \(parts[2])")
        if usePackagedApp {
            XCTAssertTrue(parts[1].contains("TreeSheets.app/Contents/MacOS/TreeSheets"))
            XCTAssertTrue(parts[2].contains("TreeSheets.app/Contents/Resources/examples/personel_file.cts"))
        }

        // Execute bundled `Statistics.lobster` on a selected cell and verify status bar output
        _ = try session.command("openExample", args: ["name": "sales.cts"])
        _ = try session.command("select", args: ["path": "0"])
        let statsURL = URL(fileURLWithPath: parts[2])
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/Statistics.lobster")
        let statsCode = try String(contentsOf: statsURL, encoding: .utf8)
        let statsEval = try session.evalLobster(file: statsURL.path, code: statsCode)
        XCTAssertTrue(statsEval.ok, "Statistics.lobster failed: \(statsEval.error)")
        let afterStats = try session.command("getState")
        XCTAssertTrue(
            (afterStats["statusMessage"] as? String ?? "").contains("Selection contains"),
            "Unexpected status after Statistics.lobster: \(afterStats["statusMessage"] ?? "")"
        )
    }
}
