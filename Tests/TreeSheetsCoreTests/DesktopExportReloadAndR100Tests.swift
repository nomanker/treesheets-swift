import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import XCTest
import TreeSheetsCore

final class DesktopExportReloadAndR100Tests: XCTestCase {

    // MARK: - Headless App Process & Agent Unix Socket Harness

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

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            try request(cmd: "command", extra: ["name": name, "args": args])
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

    private var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func locateTreeSheetsReferenceRepo() throws -> URL {
        let candidates = [
            repoRootURL.appendingPathComponent("../treesheet"),
            repoRootURL.appendingPathComponent("../../treesheet"),
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet")
        ]
        for url in candidates {
            let std = url.standardizedFileURL
            if FileManager.default.isReadableFile(atPath: std.appendingPathComponent("src/core/html.ts").path) {
                return std
            }
        }
        throw XCTSkip("Reference treesheet repository not found")
    }

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let directCandidate = binDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: directCandidate.path) {
            return directCandidate
        }

        let fallbacks = [
            repoRootURL.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(
        userDataDir: URL,
        isolated: Bool = true,
        minimizedCLI: Bool = true,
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

    private func atomicReplaceFile(at targetURL: URL, with bytes: Data) throws {
        let incomingURL = URL(fileURLWithPath: targetURL.path + ".incoming-\(UUID().uuidString)")
        try bytes.write(to: incomingURL, options: .atomic)
        guard Darwin.rename(incomingURL.path, targetURL.path) == 0 else {
            let err = errno
            try? FileManager.default.removeItem(at: incomingURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    private func pdfPageMediaBoxSize(_ pdfData: Data, file: StaticString = #filePath, line: UInt = #line) throws -> (width: Double, height: Double) {
        let latin1 = String(data: pdfData, encoding: .isoLatin1) ?? ""
        XCTAssertTrue(latin1.hasPrefix("%PDF-"), "Expected %PDF- header", file: file, line: line)
        guard let provider = CGDataProvider(data: pdfData as CFData),
              let doc = CGPDFDocument(provider) else {
            XCTFail("Failed to parse generated PDF document", file: file, line: line)
            return (0, 0)
        }
        XCTAssertEqual(doc.numberOfPages, 1, "Expected 1-page vector PDF", file: file, line: line)
        let page = try XCTUnwrap(doc.page(at: 1), file: file, line: line)
        let box = page.getBoxRect(.mediaBox)
        return (Double(box.width), Double(box.height))
    }

    private func makeTestPNG(width: Int, height: Int, rgba: (UInt8, UInt8, UInt8, UInt8) = (0x20, 0x80, 0xd0, 0xff)) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = rgba.0
            pixels[i + 1] = rgba.1
            pixels[i + 2] = rgba.2
            pixels[i + 3] = rgba.3
        }
        let img = try RGBAPixelBuffer(width: width, height: height, data: pixels)
        return try TreeSheetsImageResampler.encode(img, format: .png)
    }

    private func makeTestJPEG(width: Int, height: Int) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                pixels[o] = UInt8((x * 7) & 0xff)
                pixels[o + 1] = UInt8((y * 11) & 0xff)
                pixels[o + 2] = 0x55
                pixels[o + 3] = 0xff
            }
        }
        let img = try RGBAPixelBuffer(width: width, height: height, data: pixels)
        return try TreeSheetsImageResampler.encode(img, format: .jpeg)
    }

    // MARK: - 1. `desktop.ts` Full Desktop Workflow Parity

    func testDesktopTSFullWorkflowParity() throws {
        let tsRepo = try locateTreeSheetsReferenceRepo()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TSDesktopTS-\(UUID().uuidString)")
        let profileDir = tempDir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let keyboardCTS = tempDir.appendingPathComponent("keyboard.cts")
        let encryptedCTS = tempDir.appendingPathComponent("protected.cts")
        let exportedPNG = tempDir.appendingPathComponent("cell.png")
        let hswapSavedCTS = tempDir.appendingPathComponent("hswap.cts")

        let session = try launchSession(userDataDir: profileDir, isolated: true, minimizedCLI: true)
        defer { session.terminateAndWait() }

        // 1. First-launch tutorial & native menu availability (`desktop.ts` lines 32–35)
        let initState = try session.command("inspect")
        let winTitle = (initState["windowTitle"] as? String) ?? ""
        XCTAssertTrue(winTitle.contains("tutorial"), "Expected tutorial window title on isolated launch, got: \(winTitle)")

        // 2. Golden macOS layout dimensions (`desktop.ts` lines 38–57)
        let expectedExamples: [(String, String)] = [
            ("tutorial.cts", "int2{729, 1921}"),
            ("tutorial-zh.cts", "int2{877, 1617}"),
            ("todo_calendar.cts", "int2{650, 703}")
        ]
        for (name, expectedSize) in expectedExamples {
            let exURL = tsRepo.appendingPathComponent("upstream/TS/examples/\(name)")
            _ = try session.command("openFile", args: ["path": exURL.path])
            let rectEval = try session.evalLobster(code: """
            ts.goto_root()
            let p,s = ts.get_screen_rect()
            ts.agent_result(string(s))
            """)
            XCTAssertTrue(rectEval.ok, rectEval.error)
            XCTAssertEqual(rectEval.result, expectedSize, "Layout screen rect mismatch on \(name)")
        }

        // 3. New 2x3 grid, Chinese + emoji text `"项目🦊"`, nested subgrid formula `"=20+22"` -> `"42"`, 3-level zoom (`desktop.ts` lines 59–90)
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 3])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("setCellText", args: ["path": [0], "text": "项目🦊"])
        _ = try session.command("ENTERGRID") // Shift+Enter creates nested subgrid
        _ = try session.command("selectCell", args: ["path": [0, 0]])
        let afterFormula = try session.command("setCellText", args: ["path": [0, 0], "text": "=20+22"])
        XCTAssertEqual(afterFormula["displayText"] as? String, "42")

        // Create 3 levels so we verify 3-level zoom in & out cleanly
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["path": [0, 0, 0], "text": "Level2"])
        _ = try session.command("selectCell", args: ["path": [0, 0, 0]])
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["path": [0, 0, 0, 0], "text": "Level3"])

        _ = try session.command("selectCell", args: ["path": [0]])
        let z1 = try session.command("ZOOMIN")
        XCTAssertEqual(z1["view"] as? [Int], [0])
        _ = try session.command("selectCell", args: ["path": [0, 0]])
        let z2 = try session.command("ZOOMIN")
        XCTAssertEqual(z2["view"] as? [Int], [0, 0])
        _ = try session.command("selectCell", args: ["path": [0, 0, 0]])
        let z3 = try session.command("ZOOMIN")
        XCTAssertEqual(z3["view"] as? [Int], [0, 0, 0])
        _ = try session.command("ZOOMOUT")
        _ = try session.command("ZOOMOUT")
        let z0 = try session.command("ZOOMOUT")
        XCTAssertEqual(z0["view"] as? [Int], [])

        // Save to `keyboard.cts` and verify on-disk CTS structure
        let savedKeyboard = try session.command("saveFile", args: ["path": keyboardCTS.path])
        XCTAssertTrue(((savedKeyboard["windowTitle"] as? String) ?? "").hasSuffix("keyboard.cts"))
        let diskKeyboard = try TreeSheetsCTS.readCTS(Data(contentsOf: keyboardCTS))
        XCTAssertEqual(diskKeyboard.root.grid?.cols, 2)
        XCTAssertEqual(diskKeyboard.root.grid?.rows, 3)
        let headerCell = try XCTUnwrap(diskKeyboard.root.grid?.cells[0])
        XCTAssertEqual(headerCell.text, "项目🦊")
        XCTAssertEqual(headerCell.grid?.cells[0].text, "=20+22")
        XCTAssertEqual(headerCell.grid?.cells[0].type, 6)

        // 4. Lobster VM UTF-8 byte-offset span styles, internal link, note, cropped PNG export, encrypted `.cts` save (`desktop.ts` lines 93–131)
        let spanEval = try session.evalLobster(code: """
        ts.goto_child(0)
        ts.set_span_style_bits(6, 4, 1)
        ts.set_link(6, 4, "fox", true)
        ts.set_note("Notes")
        ts.goto_child(0)
        ts.agent_result(ts.get_text())
        """)
        XCTAssertTrue(spanEval.ok, spanEval.error)
        XCTAssertEqual(spanEval.result, "42")

        let bitsEval = try session.evalLobster(code: """
        ts.goto_child(0)
        ts.agent_result(string(ts.get_span_style_bits(6)))
        """)
        XCTAssertTrue(bitsEval.ok, bitsEval.error)
        XCTAssertEqual(bitsEval.result, "1")

        let escapedPNGPath = exportedPNG.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let pngEval = try session.evalLobster(code: """
        ts.goto_child(0)
        ts.agent_result(string(ts.export_image("\(escapedPNGPath)")))
        """)
        XCTAssertTrue(pngEval.ok, pngEval.error)
        XCTAssertEqual(pngEval.result, "true")
        let pngBytes = try Data(contentsOf: exportedPNG)
        XCTAssertGreaterThan(pngBytes.count, 32)
        XCTAssertEqual(String(decoding: pngBytes.subdata(in: 1..<4), as: UTF8.self), "PNG")

        let escapedEncPath = encryptedCTS.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let encEval = try session.evalLobster(code: """
        ts.set_password("test-password")
        ts.agent_result(string(ts.save_document_as("\(escapedEncPath)")))
        """)
        XCTAssertTrue(encEval.ok, encEval.error)
        XCTAssertEqual(encEval.result, "true")

        let decrypted = try TreeSheetsEncryption.unprotect(encryptedData: Data(contentsOf: encryptedCTS), password: "test-password")
        let restoredHeader = try XCTUnwrap(TreeSheetsCTS.readCTS(decrypted.data).root.grid?.cells[0])
        XCTAssertEqual(restoredHeader.note, "Notes")
        XCTAssertEqual(restoredHeader.links.first?.start, 2) // 2 Unicode scalars ("项目") == 6 UTF-8 bytes
        XCTAssertEqual(restoredHeader.runs.first?.length, 1) // 1 Unicode scalar ("🦊") == 4 UTF-8 bytes

        // 5. External `ts_agent.py` process connecting over Unix socket with `--pid` (`desktop.ts` lines 132–143)
        let agentScriptURL = tsRepo.appendingPathComponent("upstream/.claude/skills/treesheets-agent/scripts/ts_agent.py")
        if FileManager.default.isReadableFile(atPath: agentScriptURL.path) {
            let py = Process()
            py.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            py.arguments = [
                agentScriptURL.path,
                "eval",
                "--pid",
                "\(session.process.processIdentifier)",
                "--json",
                "--code",
                "ts.goto_child(0)\nts.agent_result(ts.get_note())"
            ]
            let outPipe = Pipe()
            py.standardOutput = outPipe
            py.standardError = Pipe()
            try py.run()
            py.waitUntilExit()
            XCTAssertEqual(py.terminationStatus, 0)
            let stdoutData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let jsonReply = try XCTUnwrap(JSONSerialization.jsonObject(with: stdoutData) as? [String: Any])
            XCTAssertEqual(jsonReply["result"] as? String, "Notes")
        }

        // 6. `F8` (`HSWAP`) hierarchy swap + `UNDO` + save/reopen across a second app session (`desktop.ts` lines 146–169)
        let setupSwap = try session.evalLobster(code: """
        ts.new_document(2,1)
        ts.goto_path([1])
        ts.set_text("Beta")
        ts.goto_path([0])
        ts.set_text("Alpha")
        ts.create_grid(1,1)
        ts.goto_child(0)
        ts.set_text("Alice")
        ts.select()
        """)
        XCTAssertTrue(setupSwap.ok, setupSwap.error)

        _ = try session.command("HSWAP")
        let afterSwap = try session.evalLobster(code: "ts.goto_selection()\nts.agent_result(ts.get_text())")
        XCTAssertEqual(afterSwap.result, "Alice")
        let promotedInspect = try session.command("inspect", args: ["path": [1]])
        XCTAssertEqual(promotedInspect["cellText"] as? String, "Alice")

        _ = try session.command("UNDO")
        let undoneInspect = try session.command("inspect", args: ["path": [0, 0]])
        XCTAssertEqual(undoneInspect["cellText"] as? String, "Alice")

        _ = try session.command("REDO")
        _ = try session.command("saveFile", args: ["path": hswapSavedCTS.path])
        session.terminateAndWait()

        // Reopen in fresh process to confirm persistence
        let reopenSession = try launchSession(
            userDataDir: tempDir.appendingPathComponent("profile-reopen"),
            isolated: true,
            files: [hswapSavedCTS]
        )
        defer { reopenSession.terminateAndWait() }
        let reopenedInspect = try reopenSession.command("inspect", args: ["path": [1]])
        XCTAssertEqual(reopenedInspect["cellText"] as? String, "Alice")
    }

    // MARK: - 2. `desktop-export.ts` Auto-Export, Zoomed Exports, Autosave Retry/Isolation & Save-As Snapshot

    func testDesktopExportTSFullWorkflowAndSaveAsIsolation() throws {
        let tsRepo = try locateTreeSheetsReferenceRepo()
        let iconURL = tsRepo.appendingPathComponent("upstream/TS/images/icon32.png")
        let iconBytes = try Data(contentsOf: iconURL)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TSDesktopExport-\(UUID().uuidString)")
        let profileDir = tempDir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let northURL = tempDir.appendingPathComponent("north.cts")
        let southURL = tempDir.appendingPathComponent("south.cts")

        // Build `north.cts` (`view = [0]`, `autoExport = 5` HTML+images & PDF) and `south.cts` (`autoExport = 6` HTML-no-images & PDF)
        var north = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 100)
        var sectionGrid = try Grid(cols: 2, rows: 1, defaultWidth: 100)
        sectionGrid.cells[0].text = "North draft"
        sectionGrid.cells[0].image = 0
        sectionGrid.cells[1].text = "Details"
        sectionGrid.cells[1].links = [TextLink(start: 0, length: 7, internalLink: false, target: "https://example.org/details")]
        north.root.modifyCell(at: [0]) {
            $0.text = "North chapter"
            $0.grid = sectionGrid
        }
        north.root.modifyCell(at: [1]) {
            $0.text = "Outside the chapter"
        }
        north.images = [Picture(format: .png, scale: 2.0, bytes: iconBytes)]
        north.view = [0]
        north.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        north.autoExport = 5

        var south = Sheet.makeEmpty(cols: 1, rows: 7, defaultWidth: 100)
        for i in 0..<7 {
            south.root.modifyCell(at: [i]) { $0.text = "South \(i)" }
        }
        south.autoExport = 6

        try TreeSheetsCTS.writeCTS(north).write(to: northURL)
        try TreeSheetsCTS.writeCTS(south).write(to: southURL)

        let session = try launchSession(userDataDir: profileDir, isolated: true, minimizedCLI: true, files: [northURL])
        defer { session.terminateAndWait() }

        let initialInspect = try session.command("inspect")
        XCTAssertEqual(initialInspect["view"] as? [Int], [0])

        // Edit `north` (`[0, 0]` -> `"North revised"`), open `south`, edit `south` (`[0]` -> `"South revised"`), run `SAVEALL`
        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "North revised"])
        _ = try session.command("openFile", args: ["path": southURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "South revised"])
        let afterSaveAll = try session.command("SAVEALL")
        XCTAssertTrue(((afterSaveAll["windowTitle"] as? String) ?? "").hasSuffix("south.cts"))

        // Auto-export `.html` writes ENTIRE document (`view = []`) + deduplicated sidecar image (`R081`)
        let northHTML = try String(contentsOf: tempDir.appendingPathComponent("north.html"), encoding: .utf8)
        let southHTML = try String(contentsOf: tempDir.appendingPathComponent("south.html"), encoding: .utf8)
        XCTAssertTrue(northHTML.contains("North revised"))
        XCTAssertTrue(northHTML.contains("Outside the chapter"))
        XCTAssertFalse(northHTML.contains("South revised"))
        XCTAssertTrue(southHTML.contains("South revised"))
        XCTAssertFalse(southHTML.contains("North revised"))
        XCTAssertFalse(southHTML.contains("<img"))
        XCTAssertEqual(try Data(contentsOf: tempDir.appendingPathComponent("7604288768488848610.png")), iconBytes)

        // Auto-export `.pdf` uses each tab's zoomed `view`!
        let northPDFData = try Data(contentsOf: tempDir.appendingPathComponent("north.pdf"))
        let southPDFData = try Data(contentsOf: tempDir.appendingPathComponent("south.pdf"))
        let northSize = try pdfPageMediaBoxSize(northPDFData)
        let southSize = try pdfPageMediaBoxSize(southPDFData)
        XCTAssertNotEqual(northSize.width, southSize.width)
        XCTAssertNotEqual(northSize.height, southSize.height)
        XCTAssertLessThan(abs(northSize.width - 188.79), 5.0)
        XCTAssertLessThan(abs(northSize.height - 62.93), 5.0)
        XCTAssertLessThan(abs(southSize.width - 109.98), 5.0)
        XCTAssertLessThan(abs(southSize.height - 150.8), 5.0)
        XCTAssertTrue((String(data: northPDFData, encoding: .isoLatin1) ?? "").contains("https://example.org/details"))
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: northURL)).root.grid?.cells[0].grid?.cells[0].text, "North revised")

        // Switch back to `north.cts`: manual exports (`EXPHTMLTE`, `EXPHTMLT`, `EXPHTMLTI`, `EXPHTMLB`, `EXPHTMLO`, `EXPPDF`) use zoomed `view = [0]`!
        _ = try session.command("activateTab", args: ["path": northURL.path])
        let chapterHTMLURL = tempDir.appendingPathComponent("chapter.html")
        _ = try session.command("exportFile", args: ["format": "EXPHTMLTE", "path": chapterHTMLURL.path])
        let manualChapterHTML = try String(contentsOf: chapterHTMLURL, encoding: .utf8)
        XCTAssertTrue(manualChapterHTML.contains("North revised"))
        XCTAssertFalse(manualChapterHTML.contains("Outside the chapter"))

        for (fmt, suffix, expectedSnippet) in [
            ("EXPHTMLT", "chapter-table.html", "<table"),
            ("EXPHTMLTI", "chapter-inline.html", "data:image/png;base64,"),
            ("EXPHTMLB", "chapter-bullets.html", "<ul"),
            ("EXPHTMLO", "chapter-outline.html", "<h1>North chapter</h1>")
        ] {
            let outURL = tempDir.appendingPathComponent(suffix)
            _ = try session.command("exportFile", args: ["format": fmt, "path": outURL.path])
            let body = try String(contentsOf: outURL, encoding: .utf8)
            XCTAssertTrue(body.contains(expectedSnippet), "Expected \(expectedSnippet) in \(fmt)")
            XCTAssertFalse(body.contains("Outside the chapter"), "\(fmt) must respect zoomed view=[0]")
        }

        let chapterPDFURL = tempDir.appendingPathComponent("chapter.pdf")
        _ = try session.command("exportFile", args: ["format": "EXPPDF", "path": chapterPDFURL.path])
        let chapterPDFSize = try pdfPageMediaBoxSize(Data(contentsOf: chapterPDFURL))
        XCTAssertEqual(chapterPDFSize.width, northSize.width, accuracy: 0.01)
        XCTAssertEqual(chapterPDFSize.height, northSize.height, accuracy: 0.01)

        // Zoom out (`ts.zoom(-1)`): document remains clean (`is_modified() == false`), yet `SAVEALL` persists updated `view == []` & regenerates `north.pdf`!
        let zoomOutEval = try session.evalLobster(code: "ts.zoom(-1)\nts.agent_result(string(ts.is_modified()))")
        XCTAssertTrue(zoomOutEval.ok, zoomOutEval.error)
        XCTAssertEqual(zoomOutEval.result, "false")
        _ = try session.command("SAVEALL")
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: northURL)).view, [])
        let unzoomedNorthPDFSize = try pdfPageMediaBoxSize(Data(contentsOf: tempDir.appendingPathComponent("north.pdf")))
        XCTAssertNotEqual(unzoomedNorthPDFSize.width, northSize.width)

        // Zoom back into `[0]`
        let zoomInEval = try session.evalLobster(code: "ts.goto_path([0,0])\nts.select()\nts.zoom(1)")
        XCTAssertTrue(zoomInEval.ok, zoomInEval.error)
        let rezoomed = try session.command("inspect")
        XCTAssertEqual(rezoomed["view"] as? [Int], [0])

        // Page Setup (`A4`, `landscape`, `12mm` margin) + Print Scale (`500`) + Print Preview (`desktop-export.ts` lines 136–174)
        let previewPDFURL = tempDir.appendingPathComponent("preview-a4-landscape.pdf")
        let openedPreview = try session.command("generatePrintPreview", args: [
            "paper": "A4",
            "landscape": true,
            "marginMM": 12.0,
            "scaleWidthPixels": 500.0,
            "saveToPath": previewPDFURL.path,
            "closeAfter": false
        ])
        XCTAssertEqual(openedPreview["printPreviewOpen"] as? Bool, true)
        let previewBox = try pdfPageMediaBoxSize(Data(contentsOf: previewPDFURL))
        XCTAssertEqual(previewBox.width, 841.89, accuracy: 0.5)
        XCTAssertEqual(previewBox.height, 595.28, accuracy: 0.5)

        // Force `north.html` companion write to fail (`mkdir north.html`) while BOTH edited tabs are autosaved (`desktop-export.ts` lines 177–205)
        let northHTMLURL = tempDir.appendingPathComponent("north.html")
        try FileManager.default.removeItem(at: northHTMLURL)
        try FileManager.default.createDirectory(at: northHTMLURL, withIntermediateDirectories: true)

        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "North recovery"])
        _ = try session.command("activateTab", args: ["path": southURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "South recovery"])

        let afterAutosave = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertTrue(((afterAutosave["windowTitle"] as? String) ?? "").hasSuffix("south.cts+"))
        XCTAssertTrue(((afterAutosave["statusMessage"] as? String) ?? "").contains("north.html"))

        let southTmp = try TreeSheetsCTS.readCTS(Data(contentsOf: tempDir.appendingPathComponent("south.tmp")))
        XCTAssertEqual(southTmp.root.grid?.cells[0].text, "South recovery")
        XCTAssertEqual(southTmp.autoExport, 6)
        XCTAssertTrue((try String(contentsOf: tempDir.appendingPathComponent("south.html"), encoding: .utf8)).contains("South recovery"))
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: southURL)).root.grid?.cells[0].text, "South revised")

        let northTmp = try TreeSheetsCTS.readCTS(Data(contentsOf: tempDir.appendingPathComponent("north.tmp")))
        XCTAssertEqual(northTmp.root.grid?.cells[0].grid?.cells[0].text, "North recovery")

        // Switch to `north`: because companion failed, `north` kept `*` (still due for autosave retry!), and explicit save writes `north.cts` while reporting `north.html`
        let northBeforeFix = try session.command("activateTab", args: ["path": northURL.path])
        XCTAssertEqual(northBeforeFix["modifiedMark"] as? String, "*")
        let saveNorthWhileBlocked = try session.evalLobster(code: "ts.agent_result(string(ts.save_document(0)))")
        XCTAssertEqual(saveNorthWhileBlocked.result, "true")
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: northURL)).root.grid?.cells[0].grid?.cells[0].text, "North recovery")
        let blockedStatus = (try session.command("inspect")["statusMessage"] as? String) ?? ""
        XCTAssertTrue(blockedStatus.contains("north.html"), "Expected statusMessage to mention north.html failure, got: \(blockedStatus)")

        // Remove blocking directory and save again -> `north.html` succeeds cleanly!
        try FileManager.default.removeItem(at: northHTMLURL)
        let saveNorthClean = try session.evalLobster(code: "ts.agent_result(string(ts.save_document(0)))")
        XCTAssertEqual(saveNorthClean.result, "true")
        XCTAssertTrue((try String(contentsOf: northHTMLURL, encoding: .utf8)).contains("North recovery"))

        // Edit while `Save As` dialog is open (`desktop-export.ts` lines 206–242):
        // Primary `converted.cts` AND companion `converted.html` MUST reflect the pre-dialog tree (`"Before Save As"`),
        // while the live document stays `dirty == true` with `"After Save As"`!
        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "Before Save As"])
        let begunSaveAs = try session.command("beginSaveAs")
        XCTAssertEqual(begunSaveAs["pendingSaveAs"] as? Bool, true)

        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "After Save As"])
        let convertedURL = tempDir.appendingPathComponent("converted.cts")
        let completedSaveAs = try session.command("completeSaveAs", args: ["path": convertedURL.path])
        XCTAssertEqual(completedSaveAs["pendingSaveAs"] as? Bool, false)
        XCTAssertEqual(completedSaveAs["dirty"] as? Bool, true)

        let convertedDisk = try TreeSheetsCTS.readCTS(Data(contentsOf: convertedURL))
        XCTAssertEqual(convertedDisk.root.grid?.cells[0].grid?.cells[0].text, "Before Save As")
        XCTAssertEqual(convertedDisk.autoExport, 5)
        XCTAssertEqual(convertedDisk.view, [0])

        let convertedHTML = try String(contentsOf: tempDir.appendingPathComponent("converted.html"), encoding: .utf8)
        XCTAssertTrue(convertedHTML.contains("Before Save As"))
        XCTAssertFalse(convertedHTML.contains("After Save As"))

        let modEval = try session.evalLobster(code: "ts.agent_result(string(ts.is_modified()))")
        XCTAssertEqual(modEval.result, "true")

        let saveAfter = try session.evalLobster(code: "ts.agent_result(string(ts.save_document(0)))")
        XCTAssertEqual(saveAfter.result, "true")
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: convertedURL)).root.grid?.cells[0].grid?.cells[0].text, "After Save As")
        XCTAssertTrue((try String(contentsOf: tempDir.appendingPathComponent("converted.html"), encoding: .utf8)).contains("After Save As"))

        let backURL = tempDir.appendingPathComponent("back.cts")
        let escapedBack = backURL.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let saveBack = try session.evalLobster(code: "ts.agent_result(string(ts.save_document_as(\"\(escapedBack)\")))")
        XCTAssertEqual(saveBack.result, "true")
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: backURL)).root.grid?.cells[0].grid?.cells[0].text, "After Save As")
    }

    // MARK: - 3. Byte-for-Byte HTML Cross-Check Against `treesheet/src/core/html.ts` via `tsx`

    func testByteForByteHTMLExportCrossCheckAgainstTypeScriptHTML() throws {
        let tsRepo = try locateTreeSheetsReferenceRepo()
        let iconURL = tsRepo.appendingPathComponent("upstream/TS/images/icon32.png")
        let iconBytes = try Data(contentsOf: iconURL)

        // 3A. First verify the exact `export.test.ts` `sample()` golden SHA-256 hash (`ab6063e2e1be341603a87788d4618b71392f8d2c7e4259edbd00b84ad62a2e8c`)
        var goldenDoc = Sheet.makeEmpty(cols: 2, rows: 2)
        goldenDoc.root.grid?.border = 0x332211
        goldenDoc.root.modifyCell(at: [0]) { parent in
            parent.text = "Paper 🦊 budget"
            parent.style = 9
            parent.runs = [TextRun(start: 6, length: 1, style: 2, color: 0x332211)]
            parent.links = [TextLink(start: 8, length: 6, internalLink: true, target: "预算")]
            var children = try! Grid(cols: 2, rows: 1, styleCell: parent)
            children.cells[0].text = "Item"
            children.cells[0].image = 0
            children.cells[1].text = "Next"
            children.cells[1].links = [TextLink(start: 0, length: 4, internalLink: false, target: "https://example.org/details")]
            parent.grid = children
        }
        goldenDoc.images = [Picture(format: .png, scale: 2.0, bytes: iconBytes)]
        goldenDoc.root.modifyCell(at: [1]) {
            $0.text = "预算"
            $0.align = 2
            $0.valign = 3
        }
        goldenDoc.root.modifyCell(at: [2]) { $0.text = "https://example.org/?a=1&b=2" }
        goldenDoc.root.modifyCell(at: [3]) {
            $0.text = "=20+22"
            $0.type = 6
        }
        let goldenOut = TreeSheetsHTML.exportHTML(
            doc: goldenDoc,
            view: [],
            mode: .tableWithExternalImages,
            evaluated: TreeSheetsFormulas.evaluateAll(in: goldenDoc),
            settings: HTMLSettings(font: "Verdana", fixedFont: "Courier New", filename: "fixture.cts")
        )
        let goldenDigest = SHA256.hash(data: Data(goldenOut.page.utf8)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(goldenDigest, "ab6063e2e1be341603a87788d4618b71392f8d2c7e4259edbd00b84ad62a2e8c")

        // 3B. Construct a comprehensive rich `.cts` document exercising rich text runs, nested subgrids,
        // formulas (numeric, RTL Arabic `R074`, formula tag `R029`, formula with source runs/links `R078`),
        // shared & multi-level resized images (`R073`, `R081`), tags, zoomed styled root (`R030`),
        // deep 10-level nesting (`R076`), zero-spacing grid (`R077`), and internal/external/relative links (`R018`, `R075`)!
        var richDoc = Sheet.makeEmpty(cols: 2, rows: 3, defaultWidth: 110)
        richDoc.root.background = 0xf7f9fc
        richDoc.tags = [
            TagEntry(name: "Urgent", background: 0xffdfe0, foreground: 0x7a1218),
            TagEntry(name: "Shipped", background: 0xdff7e6, foreground: 0x0f5a28)
        ]

        let widePhotoPNG = try makeTestPNG(width: 200, height: 100)
        richDoc.images = [
            Picture(format: .png, scale: 2.0, bytes: iconBytes),
            Picture(format: .png, scale: 2.5, bytes: widePhotoPNG),
            Picture(
                format: .png,
                scale: 2.0,
                bytes: iconBytes,
                levels: PictureLevels(base: 1.0, scales: [1: 2.0, 2: 4.0])
            )
        ]

        // `[0]`: Styled zoomed view root (`bold | italic | fixed`) with zero-spacing child grid (`R030`, `R077`)
        var chapterGrid = try Grid(cols: 2, rows: 3, defaultWidth: 100)
        chapterGrid.spacing = 0
        chapterGrid.border = 0x446688

        // `[0, 0]`: Rich text runs (Unicode CJK + emoji + XML chars + underline/strike/fixed/color) + shared icon image
        chapterGrid.cells[0].text = "项目🦊 & <Tag>\nLine 2"
        chapterGrid.cells[0].style = 1
        chapterGrid.cells[0].valign = 2
        chapterGrid.cells[0].image = 0
        chapterGrid.cells[0].runs = [
            TextRun(start: 0, length: 2, style: 3, color: 0xaa2200),
            TextRun(start: 2, length: 1, style: 28, color: 0x0055aa),
            TextRun(start: 6, length: 5, style: 12, color: nil)
        ]

        // `[0, 1]`: Multiple links in one cell — internal link to plain cell, internal link to formula cell, external URL, relative `#` link
        chapterGrid.cells[1].text = "Go Target | Calc Title | Docs | Local"
        chapterGrid.cells[1].links = [
            TextLink(start: 3, length: 6, internalLink: true, target: "AnchorTarget"),
            TextLink(start: 12, length: 10, internalLink: true, target: "Computed42"),
            TextLink(start: 25, length: 4, internalLink: false, target: "https://example.org/doc?x=1&y=2"),
            TextLink(start: 32, length: 5, internalLink: false, target: "manual guide.html#intro")
        ]

        // `[0, 2]`: Tag pill on plain cell (`R029`) + nested deep 10-level subgrid (`R076`)
        chapterGrid.cells[2].text = "Urgent"
        var deepNode = Cell(text: "LeafDepth10")
        for depth in (1...9).reversed() {
            var g = try Grid(cols: 1, rows: 1)
            g.cells[0] = deepNode
            var wrapper = Cell(text: "Level \(depth)")
            wrapper.grid = g
            deepNode = wrapper
        }
        chapterGrid.cells[2].grid = deepNode.grid

        // `[0, 3]`: Formula producing a Tag name (`='Shipped'`, `R029`) AND carrying stale source runs/links (`R078`)
        chapterGrid.cells[3].text = "='Shipped'"
        chapterGrid.cells[3].type = 6
        chapterGrid.cells[3].runs = [TextRun(start: 0, length: 5, style: 9, color: 0xff0000)]
        chapterGrid.cells[3].links = [TextLink(start: 0, length: 5, internalLink: false, target: "https://stale.invalid")]

        // `[0, 4]`: Internal link target cell 1 (plain text `"AnchorTarget"`) + multi-level `PictureLevels` image
        chapterGrid.cells[4].text = "AnchorTarget"
        chapterGrid.cells[4].image = 2
        chapterGrid.cells[4].valign = 3

        // `[0, 5]`: Internal link target cell 2 (formula `"='Computed' & (20 + 22)"` -> `"Computed42"`, `R065`, `R075`)
        chapterGrid.cells[5].text = "='Computed' & (20 + 22)"
        chapterGrid.cells[5].type = 6

        richDoc.root.modifyCell(at: [0]) {
            $0.text = "Chapter Root"
            $0.style = 7 // bold + italic + fixed (`R030`)
            $0.background = 0xeef3ff
            $0.color = 0x102030
            $0.grid = chapterGrid
        }

        // `[1]`: Resized top-level photo (`200x100` at scale `2.5` -> `80x40`, `R073`) + shared `icon32.png` (`R081`)
        richDoc.root.modifyCell(at: [1]) {
            $0.text = "Top Photo"
            $0.image = 1
        }
        // `[2]`: RTL Arabic formula (`R074`)
        richDoc.root.modifyCell(at: [2]) {
            $0.text = "=TRIM('  مرحبا بالعالم  ')"
            $0.type = 6
        }
        // `[3]`: Auto-linked bare URL cell
        richDoc.root.modifyCell(at: [3]) {
            $0.text = "https://treesheets.example.com/path?q=1&r=2"
        }
        // `[4]`: Dangerous `javascript:` link filtered out (`R017`) + shared `icon32.png` again (`R081`)
        richDoc.root.modifyCell(at: [4]) {
            $0.text = "BlockedJS"
            $0.image = 0
            $0.links = [TextLink(start: 0, length: 9, internalLink: false, target: "javascript:alert(1)")]
        }
        // `[5]`: Underlined cell without runs (`R016`)
        richDoc.root.modifyCell(at: [5]) {
            $0.text = "Underlined summary"
            $0.style = 24 // underline + strikethrough
            $0.align = 2
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TSHTMLParity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let ctsPath = tempDir.appendingPathComponent("rich-parity.cts")
        try TreeSheetsCTS.writeCTS(richDoc).write(to: ctsPath)

        // Write a tiny TypeScript runner inside `tempDir` and invoke `treesheet/node_modules/.bin/tsx` (or `npx --prefix ... tsx`)
        let runnerURL = tempDir.appendingPathComponent("export-runner.ts")
        let outJSONURL = tempDir.appendingPathComponent("ts-html-out.json")
        let htmlTSPath = tsRepo.appendingPathComponent("src/core/html.ts").path
        let ctsTSPath = tsRepo.appendingPathComponent("src/core/cts.ts").path
        let formulasTSPath = tsRepo.appendingPathComponent("src/core/formulas.ts").path
        let picturesTSPath = tsRepo.appendingPathComponent("src/core/pictures.ts").path

        let runnerSource = """
        import { readFileSync, writeFileSync } from 'node:fs';
        import { readCTS } from \( String(reflecting: ctsTSPath) );
        import { formulas } from \( String(reflecting: formulasTSPath) );
        import { exportHTML } from \( String(reflecting: htmlTSPath) );
        import { pictureName } from \( String(reflecting: picturesTSPath) );

        const ctsBytes = new Uint8Array(readFileSync(process.argv[2]));
        const doc = readCTS(ctsBytes);
        const results = formulas(doc);
        const modes = ['EXPHTMLT', 'EXPHTMLTE', 'EXPHTMLTI', 'EXPHTMLB', 'EXPHTMLO'];
        const views: number[][] = [[], [0]];
        const out: Record<string, { page: string; fragment: string; images: string[] }> = {};

        for (const view of views) {
          const viewKey = view.length ? view.join('.') : 'root';
          for (const mode of modes) {
            const res = exportHTML(doc, view, mode, results, {
              font: 'Verdana',
              fixedFont: 'Courier New',
              filename: 'rich-parity.cts',
            });
            out[viewKey + ':' + mode] = {
              page: res.page,
              fragment: res.fragment,
              images: res.images.map((img) => pictureName(img) + ':' + img.bytes.length),
            };
          }
        }
        const selRes = exportHTML(doc, [], 'EXPHTMLT', results, {
          font: 'Verdana',
          fixedFont: 'Courier New',
          filename: 'rich-parity.cts',
          selection: { grid: [0], x: 0, y: 0, w: 2, h: 2 },
        });
        out['selection:EXPHTMLT'] = {
          page: selRes.page,
          fragment: selRes.fragment,
          images: selRes.images.map((img) => pictureName(img) + ':' + img.bytes.length),
        };
        writeFileSync(process.argv[3], JSON.stringify(out), 'utf8');
        """
        try Data(runnerSource.utf8).write(to: runnerURL)

        let tsxBinary = tsRepo.appendingPathComponent("node_modules/.bin/tsx")
        let proc = Process()
        if FileManager.default.isExecutableFile(atPath: tsxBinary.path) {
            proc.executableURL = tsxBinary
            proc.arguments = [runnerURL.path, ctsPath.path, outJSONURL.path]
        } else {
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            proc.arguments = ["npx", "--prefix", tsRepo.path, "tsx", runnerURL.path, ctsPath.path, outJSONURL.path]
        }
        proc.currentDirectoryURL = tsRepo
        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        try proc.run()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        let stderrText = String(decoding: stderrData, as: UTF8.self)
        XCTAssertEqual(proc.terminationStatus, 0, "tsx HTML reference runner failed: \(stderrText)")
        let stdoutBytes = try Data(contentsOf: outJSONURL)
        let tsOutputs = try XCTUnwrap(
            JSONSerialization.jsonObject(with: stdoutBytes) as? [String: [String: Any]],
            "Failed to decode tsx JSON output"
        )

        // Compare Swift `TreeSheetsHTML.exportHTML` on the round-tripped CTS document byte-for-byte against `treesheet/src/core/html.ts`!
        let roundTrippedDoc = try TreeSheetsCTS.readCTS(Data(contentsOf: ctsPath))
        let swiftEvaluated = TreeSheetsFormulas.evaluateAll(in: roundTrippedDoc)
        let modes = ["EXPHTMLT", "EXPHTMLTE", "EXPHTMLTI", "EXPHTMLB", "EXPHTMLO"]
        let views: [CellPath] = [[], [0]]

        for view in views {
            let viewKey = view.isEmpty ? "root" : view.map(String.init).joined(separator: ".")
            for mode in modes {
                let key = "\(viewKey):\(mode)"
                let tsEntry = try XCTUnwrap(tsOutputs[key], "Missing TS output for \(key)")
                let tsPage = try XCTUnwrap(tsEntry["page"] as? String)
                let tsFragment = try XCTUnwrap(tsEntry["fragment"] as? String)
                let tsImages = try XCTUnwrap(tsEntry["images"] as? [String])

                let swiftRes = TreeSheetsHTML.exportHTML(
                    doc: roundTrippedDoc,
                    view: view,
                    mode: mode,
                    evaluated: swiftEvaluated,
                    settings: HTMLSettings(font: "Verdana", fixedFont: "Courier New", filename: "rich-parity.cts")
                )
                let swiftImages = swiftRes.images.map { "\(TreeSheetsPictures.pictureName($0)):\($0.bytes.count)" }

                XCTAssertEqual(Data(swiftRes.fragment.utf8), Data(tsFragment.utf8), "Fragment byte mismatch for \(key):\nSwift:\n\(swiftRes.fragment)\nTS:\n\(tsFragment)")
                XCTAssertEqual(Data(swiftRes.page.utf8), Data(tsPage.utf8), "Full page byte mismatch for \(key)")
                XCTAssertEqual(swiftRes.page, tsPage, "String mismatch for \(key)")
                XCTAssertEqual(swiftImages, tsImages, "Attachment list mismatch for \(key)")
            }
        }

        // Also verify `selection` HTML export byte-for-byte
        let tsSelEntry = try XCTUnwrap(tsOutputs["selection:EXPHTMLT"])
        let swiftSelRes = TreeSheetsHTML.exportHTML(
            doc: roundTrippedDoc,
            view: [],
            mode: "EXPHTMLT",
            evaluated: swiftEvaluated,
            settings: HTMLSettings(
                font: "Verdana",
                fixedFont: "Courier New",
                filename: "rich-parity.cts",
                selection: GridSelection(grid: [0], x: 0, y: 0, w: 2, h: 2)
            )
        )
        XCTAssertEqual(Data(swiftSelRes.fragment.utf8), Data(((tsSelEntry["fragment"] as? String) ?? "").utf8))
        XCTAssertEqual(Data(swiftSelRes.page.utf8), Data(((tsSelEntry["page"] as? String) ?? "").utf8))
    }

    // MARK: - 4. `desktop-reload.ts` Clean/Dirty/Atomic/Encrypted External File Auto-Reload

    func testDesktopReloadTSFullWorkflowAndEncryptedAutoReload() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TSDesktopReload-\(UUID().uuidString)")
        let profileDir = tempDir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let tableURL = tempDir.appendingPathComponent("table.cts")
        let notesURL = tempDir.appendingPathComponent("notes.cts")

        func makeSingleCellBytes(_ text: String) throws -> Data {
            var s = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 90)
            s.root.modifyCell(at: [0]) { $0.text = text }
            return try TreeSheetsCTS.writeCTS(s)
        }

        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("First version"))
        try makeSingleCellBytes("First heading").write(to: notesURL)

        let session = try launchSession(
            userDataDir: profileDir,
            isolated: true,
            minimizedCLI: true,
            files: [tableURL, notesURL]
        )
        defer { session.terminateAndWait() }

        let startInspect = try session.command("inspect", args: ["path": [0]])
        XCTAssertEqual(startInspect["documentName"] as? String, "notes.cts")
        XCTAssertEqual(startInspect["cellText"] as? String, "First heading")
        XCTAssertEqual(startInspect["openCount"] as? Int, 2)

        // 1. Background atomic `rename` replacement on `table.cts` + foreground in-place write on `notes.cts` (`desktop-reload.ts` lines 57–64)
        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Background update"))
        try makeSingleCellBytes("New heading").write(to: notesURL)
        let afterCleanReload = try session.command("checkAutoReload")
        XCTAssertEqual(afterCleanReload["cellText"] as? String, "New heading")
        XCTAssertTrue(((afterCleanReload["windowTitle"] as? String) ?? "").hasSuffix("notes.cts"))

        let tableInspect = try session.command("activateTab", args: ["path": tableURL.path])
        XCTAssertEqual(tableInspect["cellText"] as? String, "Background update")
        XCTAssertEqual(tableInspect["openCount"] as? Int, 2)

        // 2. Dirty conflict: `"Keep Current Edits"` (`No`) preserves unsaved local edits (`desktop-reload.ts` lines 65–72)
        _ = try session.command("setCellText", args: ["path": [0], "text": "Saved locally"])
        _ = try session.command("SAVE")
        _ = try session.command("setCellText", args: ["path": [0], "text": "Local unsaved"])
        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Incoming one"))

        let conflict1 = try session.command("checkAutoReload")
        let dlg1 = try XCTUnwrap(conflict1["activeDialog"] as? [String: Any], "Expected dirtyReloadConflict dialog")
        XCTAssertEqual(dlg1["kind"] as? String, "dirtyReloadConflict")

        let keptLocal = try session.command("resolveReloadConflict", args: ["reloadFromDisk": false])
        XCTAssertEqual(keptLocal["cellText"] as? String, "Local unsaved")
        XCTAssertEqual(keptLocal["dirty"] as? Bool, true)
        XCTAssertTrue(["*", "+"].contains((keptLocal["modifiedMark"] as? String) ?? ""))

        // 3. Dirty conflict: another disk update arrives WHILE conflict dialog is open + obsolete `table.tmp` cleanup (`desktop-reload.ts` lines 73–80)
        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Incoming two"))
        let conflict2 = try session.command("checkAutoReload")
        let dlg2 = try XCTUnwrap(conflict2["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg2["kind"] as? String, "dirtyReloadConflict")

        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Latest while deciding"))
        let tableTmpURL = tempDir.appendingPathComponent("table.tmp")
        try Data("obsolete recovery".utf8).write(to: tableTmpURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tableTmpURL.path))

        let reloadedDisk = try session.command("resolveReloadConflict", args: ["reloadFromDisk": true])
        XCTAssertEqual(reloadedDisk["cellText"] as? String, "Latest while deciding")
        XCTAssertEqual(reloadedDisk["dirty"] as? Bool, false)
        XCTAssertTrue(((reloadedDisk["windowTitle"] as? String) ?? "").hasSuffix("table.cts"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tableTmpURL.path), "Reloading disk version must discard obsolete table.tmp")

        // 4. Local `SAVE` preserves selection and undo/redo stack (`desktop-reload.ts` lines 81–93)
        _ = try session.command("setCellText", args: ["path": [0], "text": "My second save"])
        _ = try session.command("SAVE")
        try makeSingleCellBytes("After local save").write(to: notesURL)
        _ = try session.command("checkAutoReload")
        let notesAfter = try session.command("activateTab", args: ["path": notesURL.path])
        XCTAssertEqual(notesAfter["cellText"] as? String, "After local save")

        _ = try session.command("activateTab", args: ["path": tableURL.path])
        let afterUndo = try session.command("UNDO")
        XCTAssertEqual(afterUndo["cellText"] as? String, "Latest while deciding")
        let afterRedo = try session.command("REDO")
        XCTAssertEqual(afterRedo["cellText"] as? String, "My second save")

        // 5. `FSWATCH` toggle off ignores disk changes; toggle back on only reloads subsequent changes (`desktop-reload.ts` lines 94–106)
        let watchOff = try session.command("FSWATCH")
        XCTAssertEqual((watchOff["preferences"] as? [String: Bool])?["FSWATCH"], false)
        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Saved while disabled"))
        let whileOff = try session.command("checkAutoReload")
        XCTAssertEqual(whileOff["cellText"] as? String, "My second save")

        let watchOn = try session.command("FSWATCH")
        XCTAssertEqual((watchOn["preferences"] as? [String: Bool])?["FSWATCH"], true)
        let immediatelyAfterReenable = try session.command("checkAutoReload")
        XCTAssertEqual(immediatelyAfterReenable["cellText"] as? String, "My second save")

        try atomicReplaceFile(at: tableURL, with: makeSingleCellBytes("Resumed"))
        let afterResume = try session.command("checkAutoReload")
        XCTAssertEqual(afterResume["cellText"] as? String, "Resumed")

        // 6. Corrupt external `.cts` file reports `"table.cts ·"` in status bar and leaves in-memory sheet intact (`desktop-reload.ts` lines 107–111)
        try atomicReplaceFile(at: tableURL, with: Data([1, 2, 3]))
        let afterCorrupt = try session.command("checkAutoReload")
        XCTAssertEqual(afterCorrupt["cellText"] as? String, "Resumed")
        XCTAssertTrue(((afterCorrupt["statusMessage"] as? String) ?? "").contains("table.cts ·"))

        // 7. Encrypted `.cts` v30 reload:
        //    (a) First encrypted replacement prompts password; Escape (`dismissDialog`) keeps `"Resumed"` (`desktop-reload.ts` lines 112–116)
        let fastProtection = try TreeSheetsEncryption.deriveProtection(
            password: "local-test",
            salt: Data(repeating: 0, count: 16),
            memory: 64,
            passes: 1
        )
        try atomicReplaceFile(
            at: tableURL,
            with: TreeSheetsEncryption.protect(ctsData: makeSingleCellBytes("Secret update"), protection: fastProtection)
        )
        let encPrompt1 = try session.command("checkAutoReload")
        let encDlg1 = try XCTUnwrap(encPrompt1["activeDialog"] as? [String: Any])
        XCTAssertEqual(encDlg1["kind"] as? String, "encryptedReloadPassword")
        XCTAssertEqual(encDlg1["isReload"] as? Bool, true)

        let afterDismiss = try session.command("dismissDialog")
        XCTAssertTrue(afterDismiss["activeDialog"] is NSNull)
        XCTAssertEqual(afterDismiss["cellText"] as? String, "Resumed")
        // Polling again on the same dismissed digest must not re-open the prompt
        let afterDismissPoll = try session.command("checkAutoReload")
        XCTAssertTrue(afterDismissPoll["activeDialog"] is NSNull)

        //    (b) Next encrypted update + entering `"local-test"` decrypts & reloads (`desktop-reload.ts` lines 117–121)
        try atomicReplaceFile(
            at: tableURL,
            with: TreeSheetsEncryption.protect(ctsData: makeSingleCellBytes("Another secret update"), protection: fastProtection)
        )
        let encPrompt2 = try session.command("checkAutoReload")
        XCTAssertEqual((encPrompt2["activeDialog"] as? [String: Any])?["kind"] as? String, "encryptedReloadPassword")
        let unlocked = try session.command("submitEncryptedPassword", args: ["password": "local-test"])
        XCTAssertEqual(unlocked["cellText"] as? String, "Another secret update")
        XCTAssertEqual(unlocked["protected"] as? Bool, true)

        //    (c) Seamless auto-reload of password-protected open tab when re-encrypted on disk with SAME key OR same password + fresh salt!
        try atomicReplaceFile(
            at: tableURL,
            with: TreeSheetsEncryption.protect(ctsData: makeSingleCellBytes("Seamless same-key update"), protection: fastProtection)
        )
        let seamless1 = try session.command("checkAutoReload")
        XCTAssertTrue(seamless1["activeDialog"] is NSNull, "Expected seamless reload without password prompt")
        XCTAssertEqual(seamless1["cellText"] as? String, "Seamless same-key update")

        let freshSaltProtection = try TreeSheetsEncryption.deriveProtection(
            password: "local-test",
            salt: Data((1...16).map(UInt8.init)),
            memory: 64,
            passes: 1
        )
        try atomicReplaceFile(
            at: tableURL,
            with: TreeSheetsEncryption.protect(ctsData: makeSingleCellBytes("Seamless fresh-salt update"), protection: freshSaltProtection)
        )
        let seamless2 = try session.command("checkAutoReload")
        XCTAssertTrue(seamless2["activeDialog"] is NSNull, "Expected seamless reload using active document password across fresh Argon2id salt")
        XCTAssertEqual(seamless2["cellText"] as? String, "Seamless fresh-salt update")

        //    (d) When external writer changes the encryption password, auto-reload prompts for the new password!
        let rotatedProtection = try TreeSheetsEncryption.deriveProtection(
            password: "rotated-password",
            salt: Data(repeating: 7, count: 16),
            memory: 64,
            passes: 1
        )
        try atomicReplaceFile(
            at: tableURL,
            with: TreeSheetsEncryption.protect(ctsData: makeSingleCellBytes("Rotated key update"), protection: rotatedProtection)
        )
        let rotatedPrompt = try session.command("checkAutoReload")
        XCTAssertEqual((rotatedPrompt["activeDialog"] as? [String: Any])?["kind"] as? String, "encryptedReloadPassword")
        let rotatedUnlocked = try session.command("submitEncryptedPassword", args: ["password": "rotated-password"])
        XCTAssertEqual(rotatedUnlocked["cellText"] as? String, "Rotated key update")
    }

    // MARK: - 5. `R001`–`R100` Comprehensive Browser / Workbench / Core Reliability Audit

    func testR001ThroughR100ComprehensiveReliabilityAudit() throws {
        let tsRepo = try locateTreeSheetsReferenceRepo()
        let iconURL = tsRepo.appendingPathComponent("upstream/TS/images/icon32.png")
        let iconBytes = try Data(contentsOf: iconURL)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("TSR100Audit-\(UUID().uuidString)")
        let profileDir = tempDir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: profileDir, isolated: true, minimizedCLI: true)
        defer { session.terminateAndWait() }

        // --- R024: Invoking `OPENCELLCOLOR` while Format Inspector is collapsed opens Format Inspector AND opens `"Cell"` swatch picker ---
        let startState = try session.command("inspect")
        if (startState["inspectorOpen"] as? Bool) == true {
            _ = try session.command("FORMAT")
        }
        let closedInspector = try session.command("inspect")
        XCTAssertEqual(closedInspector["inspectorOpen"] as? Bool, false)
        let openedCellColor = try session.command("OPENCELLCOLOR")
        XCTAssertEqual(openedCellColor["inspectorOpen"] as? Bool, true)
        XCTAssertEqual(openedCellColor["inspectorPicker"] as? String, "Cell")
        let closedAgain = try session.command("FORMAT")
        XCTAssertEqual(closedAgain["inspectorOpen"] as? Bool, false)
        XCTAssertTrue(closedAgain["inspectorPicker"] is NSNull)

        // --- R025, R061, R062, R063, R064: Local midnight date range filter, filter error preservation, formula tag filter, sort + undo filter markers ---
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 3])
        // Build 3 rows with controlled `edited` timestamps in `Asia/Shanghai` (+08:00):
        // Row 0: 2026-03-14 23:30 +08:00 (2026-03-14T15:30:00Z -> outside 2026-03-15..2026-03-15)
        // Row 1: 2026-03-15 00:30 +08:00 (2026-03-14T16:30:00Z -> INSIDE 2026-03-15 local midnight!)
        // Row 2: 2026-03-15 23:30 +08:00 (2026-03-15T15:30:00Z -> INSIDE 2026-03-15 local midnight!)
        let dateDocURL = tempDir.appendingPathComponent("dates-tags.cts")
        var dateSheet = Sheet.makeEmpty(cols: 2, rows: 3, defaultWidth: 90)
        let iso = ISO8601DateFormatter()
        let t0 = Int64((iso.date(from: "2026-03-14T15:30:00Z")!.timeIntervalSince1970 * 1000.0).rounded())
        let t1 = Int64((iso.date(from: "2026-03-14T16:30:00Z")!.timeIntervalSince1970 * 1000.0).rounded())
        let t2 = Int64((iso.date(from: "2026-03-15T15:30:00Z")!.timeIntervalSince1970 * 1000.0).rounded())
        dateSheet.tags = [TagEntry(name: "Active", background: 0xdff7e6, foreground: 0x0f5a28)]
        dateSheet.root.modifyCell(at: [0]) { $0.text = "Charlie"; $0.edited = t0; $0.background = 0xffe0e0 }
        dateSheet.root.modifyCell(at: [1]) { $0.text = "1"; $0.edited = t0 }
        dateSheet.root.modifyCell(at: [2]) { $0.text = "Bravo"; $0.edited = t1 }
        dateSheet.root.modifyCell(at: [3]) { $0.text = "='Active'"; $0.type = 6; $0.edited = t1 }
        dateSheet.root.modifyCell(at: [4]) { $0.text = "Alpha"; $0.edited = t2 }
        dateSheet.root.modifyCell(at: [5]) { $0.text = "3"; $0.edited = t2 }
        try TreeSheetsCTS.writeCTS(dateSheet).write(to: dateDocURL)

        _ = try session.command("openFile", args: ["path": dateDocURL.path])
        let afterDateFilter = try session.command("filterDateRange", args: [
            "from": "2026-03-15",
            "to": "2026-03-15",
            "timeZone": "Asia/Shanghai"
        ])
        XCTAssertEqual(afterDateFilter["filteredPaths"] as? [String], ["2", "3", "4", "5"], "R025: Asia/Shanghai midnight date filter must include 00:30 local time")

        // R062: Reversed date range keeps previous filter AND explains why
        let afterInvertedRange = try session.command("filterDateRange", args: [
            "from": "2026-03-20",
            "to": "2026-03-10",
            "timeZone": "Asia/Shanghai"
        ])
        XCTAssertEqual(afterInvertedRange["filteredPaths"] as? [String], ["2", "3", "4", "5"], "R062: Inverted date range must keep prior filter")
        XCTAssertFalse(((afterInvertedRange["statusMessage"] as? String) ?? "").isEmpty)

        // R061: `FILTERBYCELLBG` on multi-cell selection keeps prior filter AND sets explanatory status message
        _ = try session.command("SELECTALL")
        let afterMultiCellFilterAttempt = try session.command("FILTERBYCELLBG")
        XCTAssertEqual(afterMultiCellFilterAttempt["filteredPaths"] as? [String], ["2", "3", "4", "5"], "R061: Multi-cell FILTERBYCELLBG must keep prior filter")
        let filterStatusMsg = (afterMultiCellFilterAttempt["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            filterStatusMsg.lowercased().contains("single")
                || filterStatusMsg.contains("单个")
                || filterStatusMsg.contains("單一"),
            "R061: Multi-cell FILTERBYCELLBG must report OneCell(), got: \(filterStatusMsg)"
        )

        // R063: Tag filter matches formula cell whose evaluated display text equals `"Active"` (`path = [3]`)
        let afterTagFilter = try session.command("filterByTag", args: ["tag": "Active"])
        XCTAssertEqual(afterTagFilter["filteredPaths"] as? [String], ["3"])

        // R064: Sorting filtered grid moves visible filter markers with sorted rows, and `UNDO` restores both row order & filter markers!
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("SELECTALL")
        // Sort ascending by col 0 (`Charlie`, `Bravo`, `Alpha` -> `Alpha`, `Bravo`, `Charlie`); `"Active"` stays on `Bravo`'s row (`[3]`!)
        // Wait: let's filter cell `[0]` (`Charlie` background) first so its row moves from row 0 (`[0]`) to row 2 (`[4]`)!
        _ = try session.command("selectCell", args: ["path": [0]])
        let charlieBgFilter = try session.command("FILTERBYCELLBG")
        XCTAssertEqual(charlieBgFilter["filteredPaths"] as? [String], ["0"])
        _ = try session.command("SELECTALL")
        let sortedFiltered = try session.command("SORT")
        XCTAssertEqual(sortedFiltered["filteredPaths"] as? [String], ["4"], "R064: Filtered marker must move with sorted row")
        let undoneSort = try session.command("UNDO")
        XCTAssertEqual(undoneSort["filteredPaths"] as? [String], ["0"], "R064: Undo after sort must restore original filter marker")

        // --- R026, R027, R028, R068, R070: Clipboard fallback, rejected write safety, image paste, used-only cross-doc tag paste ---
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal", "clearExternal": true])
        // Prepare styled source cell at `[0]` (`background`, `BOLD`)
        let styleSetup = try session.evalLobster(code: """
        ts.goto_path([0])
        ts.set_text("StyledSource")
        ts.set_background_color(float4{1.0, 0.9, 0.6, 1.0}, false)
        ts.set_style_bits(1)
        ts.select()
        """)
        XCTAssertTrue(styleSetup.ok, styleSetup.error)
        _ = try session.command("COPY")

        // R027: When rich clipboard fails (`plainTextOnly`), `COPY` falls back to writing plain text without throwing!
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "plainTextOnly"])
        let plainSetup = try session.evalLobster(code: "ts.goto_path([1])\nts.set_text(\"PlainFallback\")\nts.select()")
        XCTAssertTrue(plainSetup.ok, plainSetup.error)
        let afterPlainFallbackCopy = try session.command("COPY")
        XCTAssertEqual(afterPlainFallbackCopy["pasteboardText"] as? String, "PlainFallback\n")
        XCTAssertTrue(afterPlainFallbackCopy["pasteboardHTML"] is NSNull)

        // Re-copy styled `[0]` under `normal`, then switch to `rejectAllWrites` (`R028`):
        // A rejected `CUT` on `[1]` MUST NOT erase `[1]` AND MUST retain `[0]`'s structured style for `PASTESTYLE` onto `[2]`!
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal"])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("COPY")

        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "rejectAllWrites"])
        _ = try session.command("selectCell", args: ["path": [1]])
        _ = try session.command("CUT")
        let unharmedAfterRejectedCut = try session.command("inspect", args: ["path": [1]])
        XCTAssertEqual(unharmedAfterRejectedCut["cellText"] as? String, "PlainFallback", "R028: Rejected CUT must not erase selected cell")

        _ = try session.command("selectCell", args: ["path": [2]])
        _ = try session.command("PASTESTYLE")
        let pastedStyleCheck = try session.evalLobster(code: "ts.goto_path([2])\nts.agent_result(string(ts.get_style_bits()))")
        XCTAssertEqual(pastedStyleCheck.result, "1", "R028: PASTESTYLE must retain last successful structured copy source after failed write")

        // R068: Paste external PNG bitmap from system clipboard when plain text is empty
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGPath": iconURL.path
        ])
        _ = try session.command("selectCell", args: ["path": [3]])
        let afterPNGPaste = try session.command("PASTE")
        XCTAssertEqual(afterPNGPaste["cellImage"] as? Int, 0, "R068: External PNG on clipboard must paste into active cell")
        XCTAssertEqual(afterPNGPaste["imageCount"] as? Int, 1)

        // R026 & R070: Cross-document paste reuses identical image bytes AND imports ONLY tags actually referenced by copied cells!
        let tagSourceURL = tempDir.appendingPathComponent("tag-source.cts")
        var tagSource = Sheet.makeEmpty(cols: 2, rows: 1)
        tagSource.tags = [
            TagEntry(name: "UsedTag", background: 0xdff7e6, foreground: 0x0f5a28),
            TagEntry(name: "UnusedSecretTag", background: 0xffdfe0, foreground: 0x7a1218)
        ]
        tagSource.images = [Picture(format: .png, scale: 1.0, bytes: iconBytes)]
        tagSource.root.modifyCell(at: [0]) { $0.text = "UsedTag"; $0.image = 0 }
        tagSource.root.modifyCell(at: [1]) { $0.text = "UnusedSecretTag" }
        try TreeSheetsCTS.writeCTS(tagSource).write(to: tagSourceURL)

        _ = try session.command("openFile", args: ["path": tagSourceURL.path])
        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal", "clearExternal": true])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("COPY")

        _ = try session.command("newDocument", args: ["cols": 2, "rows": 1])
        // Pre-insert `iconBytes` into `[1]` so pasting `[0]` verifies image deduplication (`R026`: `imageCount` stays `1`!)
        _ = try session.command("testAsyncPictureSelectionRace", args: [
            "imagePath": iconURL.path,
            "initialPath": [1],
            "switchToPath": [0]
        ])
        _ = try session.command("selectCell", args: ["path": [0]])
        let afterCrossDocPaste = try session.command("PASTE")
        XCTAssertEqual(afterCrossDocPaste["tags"] as? [String], ["UsedTag"], "R070: Only tags actually used in copied subtree may be imported")
        XCTAssertEqual(afterCrossDocPaste["imageCount"] as? Int, 1, "R026: Pasting identical PNG bytes must deduplicate into existing image table")

        // --- R069: Async picture insertion (`insertPictureAsync`) inserts into originating cell `[0]` even if selection moved to `[1]` ---
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 1])
        let asyncPicRace = try session.command("testAsyncPictureSelectionRace", args: [
            "imagePath": iconURL.path,
            "initialPath": [0],
            "switchToPath": [1]
        ])
        XCTAssertEqual(asyncPicRace["cellImage"] as? Int, 0, "R069: Picture must land in originating cell [0]")
        let movedTargetCell = try session.command("inspect", args: ["path": [1]])
        XCTAssertEqual(movedTargetCell["cellImage"] as? Int, -1, "R069: Selection changed during file dialog must not hijack image insertion")

        // --- R051, R052, R053: OPML `<head>` isolation, UTF-16 LE BOM TSV import, valid XML export without broken DOCTYPE ---
        let opmlText = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <head><title>Feed Metadata Only</title><ownerName>Hidden Owner</ownerName></head>
          <body>
            <outline text="Topic A"><outline text="Child A1"/></outline>
            <outline title="Topic B"/>
          </body>
        </opml>
        """
        let opmlSheet = try TreeSheetsExchange.fromXML(opmlText)
        XCTAssertEqual(opmlSheet.root.grid?.cells.map(\.text), ["Topic A", "Topic B"], "R051: OPML <head> metadata must not leak into outline cells")

        let utf16TSVURL = tempDir.appendingPathComponent("utf16.tsv")
        var utf16Data = Data([0xff, 0xfe]) // UTF-16 LE BOM
        utf16Data.append("姓名\t分数\r\n张三\t98\r\n".data(using: .utf16LittleEndian)!)
        try utf16Data.write(to: utf16TSVURL)
        let importedUTF16 = try session.command("importFile", args: ["path": utf16TSVURL.path, "commandID": "IMPTXTT"])
        let importedCell0 = try session.command("inspect", args: ["path": [0]])
        let importedCell3 = try session.command("inspect", args: ["path": [3]])
        _ = importedUTF16
        XCTAssertEqual(importedCell0["cellText"] as? String, "姓名")
        XCTAssertEqual(importedCell3["cellText"] as? String, "98")

        let exportedXMLURL = tempDir.appendingPathComponent("valid.xml")
        _ = try session.command("exportFile", args: ["format": "EXPXML", "path": exportedXMLURL.path])
        let xmlString = try String(contentsOf: exportedXMLURL, encoding: .utf8)
        XCTAssertTrue(xmlString.hasPrefix(TreeSheetsExchange.xmlDocumentHeader + "<cell"))
        let reparsedXML = try TreeSheetsExchange.fromXML(xmlString)
        XCTAssertEqual(reparsedXML.root.grid?.cells[0].text, "姓名")

        // --- R054, R055, R056: `zh-Hant` -> `zh_TW`, rapid double language switch race safety, missing locale fallback ---
        let langAuditReply = try session.command("testLanguageRaceAndFallback")
        let langAudit = try XCTUnwrap(langAuditReply["languageAudit"] as? [String: Any])
        XCTAssertEqual(langAudit["zhHantHKCode"] as? String, "zh_TW", "R054: zh-Hant-HK must map to Traditional Chinese zh_TW")
        XCTAssertEqual(langAudit["afterRaceLang"] as? String, "en", "R055: Slow earlier zh_CN load must not overwrite newer en choice")
        XCTAssertEqual(langAudit["afterRaceFileLabel"] as? String, "&File")
        XCTAssertEqual(langAudit["missingThrew"] as? Bool, true)
        XCTAssertEqual(langAudit["afterMissingLang"] as? String, "en", "R056: Missing locale catalog must keep active en catalog")
        XCTAssertEqual(langAudit["afterMissingFileLabel"] as? String, "&File")

        // --- R060: Read-only / blocked `preferences.json` keeps session `INCFONTSIZE` active and surfaces status message ---
        let prefsBlockerProfile = tempDir.appendingPathComponent("readonly-prefs-profile")
        let roSession = try launchSession(userDataDir: prefsBlockerProfile, isolated: true, minimizedCLI: true)
        defer { roSession.terminateAndWait() }
        let prefsJSONURL = prefsBlockerProfile.appendingPathComponent("preferences.json")
        try? FileManager.default.removeItem(at: prefsJSONURL)
        try FileManager.default.createDirectory(at: prefsJSONURL, withIntermediateDirectories: true)
        let beforeInc = (try roSession.command("inspect")["baseSize"] as? NSNumber)?.doubleValue ?? 12.0
        let afterInc = try roSession.command("INCFONTSIZE")
        XCTAssertEqual((afterInc["baseSize"] as? NSNumber)?.doubleValue, beforeInc + 1.0, "R060: Font size change must take effect in active session")
        XCTAssertFalse(((afterInc["statusMessage"] as? String) ?? "").isEmpty, "R060: Preference persistence failure must surface status message")
        roSession.terminateAndWait()

        // --- R065, R066, R067, R092: Internal link to calculated title, unchanged note confirm stays clean, single-link edit at caret & `OPENLINK` ---
        let linksDocURL = tempDir.appendingPathComponent("links-notes.cts")
        var linksSheet = Sheet.makeEmpty(cols: 1, rows: 3, defaultWidth: 100)
        linksSheet.root.modifyCell(at: [0]) {
            $0.text = "First Second"
            $0.note = "Existing note"
            $0.links = [
                TextLink(start: 0, length: 5, internalLink: true, target: "PlainDest"),
                TextLink(start: 6, length: 6, internalLink: true, target: "CalcDest42")
            ]
        }
        linksSheet.root.modifyCell(at: [1]) { $0.text = "PlainDest" }
        linksSheet.root.modifyCell(at: [2]) {
            $0.text = "='CalcDest' & 42"
            $0.type = 6
        }
        try TreeSheetsCTS.writeCTS(linksSheet).write(to: linksDocURL)

        _ = try session.command("openFile", args: ["path": linksDocURL.path])
        // R066: Confirming the same note text on a clean saved tab keeps `dirty == false`!
        _ = try session.command("selectCell", args: ["path": [0]])
        let unchangedNote = try session.command("editNote", args: ["note": "Existing note"])
        XCTAssertEqual(unchangedNote["dirty"] as? Bool, false, "R066: Unchanged note confirmation must keep saved tab clean")

        // R092 & R065: Place caret inside second link (`"Second"`, offset 8) and run `OPENLINK` -> jumps to `[2]` (`"CalcDest42"`)!
        _ = try session.command("beginEdit", args: ["path": [0], "caret": 8])
        let jumpedToCalc = try session.command("OPENLINK")
        XCTAssertEqual(jumpedToCalc["selectedPath"] as? [Int], [2], "R065 + R092: OPENLINK at caret inside 2nd link must jump to calculated target cell")

        // R067: Place caret inside 1st link (`"First"`, offset 2): `HYPERLINK` dialog pre-fills `"PlainDest"`, and `editHyperlink` updates ONLY the 1st link!
        _ = try session.command("beginEdit", args: ["path": [0], "caret": 2])
        let hyperlinkDlgState = try session.command("HYPERLINK")
        let hDlg = try XCTUnwrap(hyperlinkDlgState["activeDialog"] as? [String: Any])
        XCTAssertEqual(hDlg["initialTarget"] as? String, "PlainDest", "R067: HYPERLINK must prefill link at caret")
        XCTAssertFalse(((hDlg["title"] as? String) ?? "").isEmpty, "R089: Dialog must expose accessible title")
        _ = try session.command("dismissDialog")

        _ = try session.command("beginEdit", args: ["path": [0], "caret": 2])
        let editedFirstLink = try session.command("editHyperlink", args: ["target": "CalcDest42", "internal": true])
        let updatedLinks = try XCTUnwrap(editedFirstLink["cellLinks"] as? [[String: Any]])
        XCTAssertEqual(updatedLinks.count, 2, "R067: Editing 1st link at caret must preserve 2nd link")
        XCTAssertEqual(updatedLinks[0]["target"] as? String, "CalcDest42")
        XCTAssertEqual(updatedLinks[1]["target"] as? String, "CalcDest42")

        // --- R079 & R080: Breadcrumb uses evaluated formula title (`R079`); folded photo header shows detail view when zoomed (`R080`) ---
        var foldedPhotoSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        let bigPhoto = try makeTestPNG(width: 400, height: 300)
        foldedPhotoSheet.images = [Picture(format: .png, scale: 1.0, bytes: bigPhoto)]
        var foldedSub = try Grid(cols: 1, rows: 1)
        foldedSub.folded = true
        foldedSub.cells[0].text = "Hidden detail"
        foldedSub.cells[0].grid = try Grid(cols: 1, rows: 1)
        foldedPhotoSheet.root.modifyCell(at: [0]) {
            $0.text = "='Album ' & (3 + 4)"
            $0.type = 6
            $0.image = 0
            $0.grid = foldedSub
        }
        let evalFolded = TreeSheetsFormulas.evaluateAll(in: foldedPhotoSheet)
        foldedPhotoSheet.view = [0, 0]
        let crumbs = TreeSheetsLayout.breadcrumbs(for: foldedPhotoSheet, formulaResults: evalFolded)
        XCTAssertEqual(crumbs.last, "Album 7", "R079: Breadcrumb must display evaluated formula text")
        foldedPhotoSheet.view = [0]
        let foldedLayout = TreeSheetsLayout.layout(sheet: foldedPhotoSheet, options: ViewOptions(), formulaResults: evalFolded)
        XCTAssertGreaterThan(foldedLayout.h, 250.0, "R080: Zooming into folded photo header must display full-size photo detail")

        // --- R081, R082, R083, R084: Image save deduplication, skip same-width JPEG re-encode, exact 22->15 resample, child script scale isolation ---
        let imgAuditURL = tempDir.appendingPathComponent("images-audit.cts")
        let jpeg72 = try makeTestJPEG(width: 72, height: 48)
        let png22 = try makeTestPNG(width: 22, height: 22)
        var imgSheet = Sheet.makeEmpty(cols: 2, rows: 2)
        imgSheet.images = [
            Picture(format: .png, scale: 1.0, bytes: iconBytes),
            Picture(format: .png, scale: 2.0, bytes: iconBytes),
            Picture(format: .jpeg, scale: 1.0, bytes: jpeg72),
            Picture(format: .png, scale: 1.0, bytes: png22)
        ]
        var nestedImgGrid = try Grid(cols: 1, rows: 1)
        nestedImgGrid.cells[0].text = "ChildImg"
        nestedImgGrid.cells[0].image = 0
        imgSheet.root.modifyCell(at: [0]) { $0.text = "FullCopy"; $0.image = 0; $0.grid = nestedImgGrid }
        imgSheet.root.modifyCell(at: [1]) { $0.text = "HalfCopy"; $0.image = 1 }
        imgSheet.root.modifyCell(at: [2]) { $0.text = "Jpeg72"; $0.image = 2 }
        imgSheet.root.modifyCell(at: [3]) { $0.text = "Png22"; $0.image = 3 }
        try TreeSheetsCTS.writeCTS(imgSheet).write(to: imgAuditURL)

        _ = try session.command("openFile", args: ["path": imgAuditURL.path])
        // Select top row (`[0]` + `[1]` — two resized references to identical `icon32.png` bytes) -> `saveSelectedImages` writes ONLY 1 `saved-img.png` (`R081`)!
        let selTopRow = try session.evalLobster(code: "ts.goto_root()\nts.select_range(int2{0, 0}, int2{2, 1})")
        XCTAssertTrue(selTopRow.ok, selTopRow.error)
        let savedImgs = try session.command("saveSelectedImages", args: ["path": tempDir.appendingPathComponent("saved-img.png").path])
        XCTAssertEqual(savedImgs["savedImageFiles"] as? [String], ["saved-img.png"], "R081: Saving resized copies of same image must write only one deduplicated file")

        // R082: Resampling `Jpeg72` at its existing `72` px width skips JPEG re-encoding and keeps `dirty == false`!
        _ = try session.command("selectCell", args: ["path": [2]])
        let afterSameWidthResample = try session.command("resampleImages", args: ["width": 72])
        XCTAssertEqual(afterSameWidthResample["dirty"] as? Bool, false, "R082: Resampling JPEG to current pixel width must be a no-op")

        // R083: Resampling `Png22` (`22x22`) to `15` px produces exact `15` px width (not `14` px)!
        _ = try session.command("selectCell", args: ["path": [3]])
        let after22To15 = try session.command("resampleImages", args: ["width": 15])
        let photo22To15 = try XCTUnwrap(after22To15["photo"] as? [String: Any])
        XCTAssertEqual(photo22To15["pixelWidth"] as? Int, 15, "R083: 22px resampled to target width 15px must be 15px")

        // R084: Zooming into `[0]` and scaling child `[0, 0]` image via Lobster `ts.set_image_display_scale(50)` keeps outer `[0]` scale at `1.0`!
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("ZOOMIN")
        let childScaleEval = try session.evalLobster(code: """
        ts.goto_path([0, 0])
        ts.select()
        ts.set_image_display_scale(50)
        """)
        XCTAssertTrue(childScaleEval.ok, childScaleEval.error)
        _ = try session.command("ZOOMOUT")
        let outerPhoto = try XCTUnwrap(try session.command("inspect", args: ["path": [0]])["photo"] as? [String: Any])
        XCTAssertEqual((outerPhoto["viewScale"] as? NSNumber)?.doubleValue, 1.0, "R084: Scaling child image inside zoomed view must keep outer image scale intact")

        // --- R085 & R093 & R094: Keyboard `ArrowLeft`/`ArrowRight`/`Home`/`End` on tab bar, symlink open deduplication, script tab switch cursor reset ---
        let symlinkURL = tempDir.appendingPathComponent("alias-links-notes.cts")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: linksDocURL)
        let beforeOpenCount = (try session.command("inspect")["openCount"] as? Int) ?? 0
        let afterConcurrentOpens = try session.command("testConcurrentOpens", args: [
            "path": linksDocURL.path,
            "aliasPath": symlinkURL.path
        ])
        XCTAssertEqual(afterConcurrentOpens["openCount"] as? Int, beforeOpenCount, "R093: Opening existing tab via symlink/concurrent request must deduplicate")

        let homeTab = try session.command("tabBarKey", args: ["key": "Home"])
        let firstTabID = homeTab["documentID"] as? String
        let nextTab = try session.command("tabBarKey", args: ["key": "ArrowRight"])
        XCTAssertNotEqual(nextTab["documentID"] as? String, firstTabID, "R085: ArrowRight on tab bar must activate next tab")
        let endTab = try session.command("tabBarKey", args: ["key": "End"])
        let prevFromEnd = try session.command("tabBarKey", args: ["key": "ArrowLeft"])
        XCTAssertNotEqual(endTab["documentID"] as? String, prevFromEnd["documentID"] as? String, "R085: End + ArrowLeft on tab bar must navigate tabs")

        // R094: Switching active tab (`ts.load_document` / `newDocument`) resets script cursor safely to target tab's root even when prior cursor was deeper than target tab!
        let deepTabSetup = try session.evalLobster(code: """
        ts.new_document(1, 1)
        ts.goto_path([0])
        ts.create_grid(1, 1)
        ts.goto_path([0, 0])
        ts.set_text("DeepCursor")
        """)
        XCTAssertTrue(deepTabSetup.ok, deepTabSetup.error)
        _ = try session.command("newDocument", args: ["cols": 1, "rows": 1])
        let shallowTabQuery = try session.evalLobster(code: """
        let children = ts.num_children()
        ts.agent_result(string(children))
        """)
        XCTAssertTrue(shallowTabQuery.ok, shallowTabQuery.error)
        XCTAssertEqual(shallowTabQuery.result, "1", "R094: Switching tabs must reset script cursor to new tab's root")

        // --- R091, R095, R096, R097, R098, R099: Program error selects failing op cell, formula eval cache, scattered BOLD state, note-only edited timestamp, formula sort, deep search zoom ---
        // R091: Running `EXECUTE` with a failing operation cell (`type = 1, text = "+"`, missing operands) reveals & selects the first failing operation cell (`[1]`)!
        let progDocURL = tempDir.appendingPathComponent("prog-err.cts")
        var progSheet = Sheet.makeEmpty(cols: 1, rows: 2)
        progSheet.root.modifyCell(at: [0]) { $0.text = "Header" }
        progSheet.root.modifyCell(at: [1]) { $0.text = "+"; $0.type = 1 }
        try TreeSheetsCTS.writeCTS(progSheet).write(to: progDocURL)
        _ = try session.command("openFile", args: ["path": progDocURL.path])
        _ = try session.command("selectCell", args: ["path": [0]])
        let afterProgErr = try session.command("EXECUTE")
        XCTAssertEqual(afterProgErr["selectedPath"] as? [Int], [1], "R091: Program error must reveal and select first failing operation cell")

        // R096: Scattered multi-selection (`[0]` bold, `[1]` unbold) reports `checkedBOLD == false` (not falsely checked from primary cell `[0]`)!
        _ = try session.command("selectCell", args: ["path": [0]])
        let singleBold = try session.command("BOLD")
        XCTAssertEqual(singleBold["checkedBOLD"] as? Bool, true)
        let multiMixed = try session.command("addExtraSelection", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 1])
        XCTAssertEqual(multiMixed["checkedBOLD"] as? Bool, false, "R096: Mixed bold + normal scattered selection must not report BOLD checked")

        // R097: Note-only empty-text cell preserves its original `edited` date across `.cts` save & reopen!
        var noteOnlySheet = Sheet.makeEmpty(cols: 1, rows: 1)
        let historicalTimestamp: Int64 = 1_700_000_123_000
        noteOnlySheet.root.modifyCell(at: [0]) {
            $0.text = ""
            $0.note = "Preserved note without cell text"
            $0.edited = historicalTimestamp
        }
        let roundTrippedNoteOnly = try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(noteOnlySheet))
        XCTAssertEqual(roundTrippedNoteOnly.root.grid?.cells[0].note, "Preserved note without cell text")
        XCTAssertEqual(roundTrippedNoteOnly.root.grid?.cells[0].edited, historicalTimestamp, "R097: Note-only cell must preserve original edited timestamp")

        // R098: Sorting rows by formula column uses evaluated display values (`"=10+20"` -> `"30"`, `"=1+1"` -> `"2"`, `"=5+5"` -> `"10"` => `"10"`, `"2"`, `"30"`)
        _ = try session.command("newDocument", args: ["cols": 1, "rows": 3])
        _ = try session.command("setCellText", args: ["path": [0], "text": "=10+20"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "=1+1"])
        _ = try session.command("setCellText", args: ["path": [2], "text": "=5+5"])
        _ = try session.command("SELECTALL")
        _ = try session.command("SORT")
        XCTAssertEqual((try session.command("inspect", args: ["path": [0]]))["displayText"] as? String, "10", "R098: Formula sort must order by evaluated display text")
        XCTAssertEqual((try session.command("inspect", args: ["path": [1]]))["displayText"] as? String, "2")
        XCTAssertEqual((try session.command("inspect", args: ["path": [2]]))["displayText"] as? String, "30")

        // R099: Deep search match (14 nested levels deep where outer render marks cell `tiny`) automatically zooms `view` into a readable level!
        var deepSearchSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        var deepLeaf = Cell(text: "NeedleAtDepth14")
        var deepLeafPath: CellPath = [0]
        for _ in 0..<13 {
            var g = try Grid(cols: 1, rows: 1)
            g.cells[0] = deepLeaf
            var parent = Cell(text: "Wrap")
            parent.grid = g
            deepLeaf = parent
            deepLeafPath.append(0)
        }
        deepSearchSheet.root.grid?.cells[0] = deepLeaf
        let deepSearchURL = tempDir.appendingPathComponent("deep-search.cts")
        try TreeSheetsCTS.writeCTS(deepSearchSheet).write(to: deepSearchURL)

        _ = try session.command("openFile", args: ["path": deepSearchURL.path])
        let foundDeep = try session.command("find", args: ["term": "NeedleAtDepth14", "forward": true])
        XCTAssertEqual(foundDeep["selectedPath"] as? [Int], deepLeafPath)
        let zoomedViewAfterFind = (foundDeep["view"] as? [Int]) ?? []
        XCTAssertFalse(zoomedViewAfterFind.isEmpty, "R099: Finding a deep tiny cell must zoom view into a readable ancestor")
    }

    func testWave16BackupLifecycleMakeBaksSaveAllAndImagescGuards() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave16-bak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sheetAURL = tempDir.appendingPathComponent("alpha.cts")
        let bakAURL = tempDir.appendingPathComponent("alpha.bak")
        let sheetBURL = tempDir.appendingPathComponent("beta.cts")

        var sheetA = Sheet.makeEmpty(cols: 1, rows: 1)
        sheetA.root.grid![0, 0].text = "Alpha v1"
        sheetA.autoExport = 2 // HTML without images
        let v1Bytes = try TreeSheetsCTS.writeCTS(sheetA)
        try v1Bytes.write(to: sheetAURL)

        var sheetB = Sheet.makeEmpty(cols: 1, rows: 1)
        sheetB.root.grid![0, 0].text = "Beta v1"
        try TreeSheetsCTS.writeCTS(sheetB).write(to: sheetBURL)

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let session = try launchSession(userDataDir: profileDir, isolated: true, minimizedCLI: true, files: [sheetAURL])
        defer { session.terminateAndWait() }

        // 1. `.bak` backup lifecycle (`upstream/src/document.h:425-439`, `system.h:286`)
        XCTAssertFalse(FileManager.default.fileExists(atPath: bakAURL.path))
        _ = try session.command("setPreference", args: ["id": "MAKEBAKS", "value": true])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha v2"])
        _ = try session.command("SAVE")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bakAURL.path), "MAKEBAKS=true must create .bak before overwriting existing .cts")
        let bakAfterV2 = try Data(contentsOf: bakAURL)
        XCTAssertEqual(bakAfterV2, v1Bytes, ".bak must contain exact previous file bytes before overwrite")

        // Toggling MAKEBAKS off prevents overwriting `.bak` on subsequent save
        _ = try session.command("setPreference", args: ["id": "MAKEBAKS", "value": false])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha v3"])
        _ = try session.command("SAVE")
        let bakAfterV3 = try Data(contentsOf: bakAURL)
        XCTAssertEqual(bakAfterV3, v1Bytes, "MAKEBAKS=false must not overwrite existing .bak")
        XCTAssertEqual(try TreeSheetsCTS.readCTS(Data(contentsOf: sheetAURL)).root.grid?.cells[0].text, "Alpha v3")

        // 2. `SAVEALL` aggregates earlier tab's companion export error even when a later tab saves cleanly (`upstream/src/system.h:641-646`)
        let alphaHTMLDir = tempDir.appendingPathComponent("alpha.html")
        try? FileManager.default.removeItem(at: alphaHTMLDir)
        try FileManager.default.createDirectory(at: alphaHTMLDir, withIntermediateDirectories: true)
        _ = try session.command("openFile", args: ["path": sheetBURL.path])
        _ = try session.command("activateTab", args: ["path": sheetAURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha v4"])
        let afterSaveAll = try session.command("SAVEALL")
        let saveAllStatus = (afterSaveAll["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            saveAllStatus.contains("alpha.html") || saveAllStatus.contains("Export failed"),
            "SAVEALL must preserve alpha.html companion export error instead of letting beta.cts overwrite statusMessage; got: \(saveAllStatus)"
        )
        try? FileManager.default.removeItem(at: alphaHTMLDir)

        // 3. `IMAGESCF` / `IMAGESCW` / `IMAGESCP` when no images exist in selection (`upstream/src/document.h:3638`)
        for cmd in ["IMAGESCF", "IMAGESCW", "IMAGESCP"] {
            let res = try session.command(cmd)
            XCTAssertEqual(res["activeDialog"] as? String ?? "", "", "\(cmd) must not open dialog when selection contains no images (upstream/src/document.h:3638)")
        }
    }
}
