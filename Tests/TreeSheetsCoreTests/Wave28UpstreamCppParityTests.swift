import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 28 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_SCLEFT` / `A_SCRIGHT` / `A_SCUP` / `A_SCDOWN` multi-selection/anchor clearing and thin-line edge semantics
///    (`upstream/src/document.h:3222-3251`).
/// 2. Inline-edit `MUP`/`MDOWN`, `DELETE_WORD`/`BACKSPACE_WORD` (selected range, CJK/Emoji/punctuation/spaces,
///    rich runs/links, `edited` timestamp, undo), and `SetRelSize` cardinal neighbor inheritance order
///    `(0, +1)` -> `(+1, 0)` -> `(0, -1)` -> `(-1, 0)` (`upstream/src/selection.h:164-281`, `text.h:1285-1327, 1377-1384`).
/// 3. `ModifiedWithoutUndo()` dirty state & undo-divergence invariants (`upstream/src/document.h:2274-2279, 4637-4640`).
/// 4. `Save` cancel status (`"Save cancelled."` + `zh_CN`/`zh_TW`) and `AutoSave` recovery `.tmp` lifecycle
///    (`upstream/src/document.h:2281-2297`).
final class Wave28UpstreamCppParityTests: XCTestCase {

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
                throw NSError(domain: "AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply for payload \(payload["name"] ?? payload["cmd"] ?? "?")"])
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

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let directCandidate = binDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: directCandidate.path) {
            return directCandidate
        }
        let fallbacks = [
            repoRootURL.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(userDataDir: URL, files: [URL] = []) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--isolated",
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointMarker.path)"
        ]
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
            usleep(50_000)
        }

        guard let sock = resolvedSockPath, let tok = resolvedToken else {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            throw NSError(domain: "Wave28Test", code: -1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless TreeSheetsApp agent"])
        }

        let session = RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
        let ping = try session.request(cmd: "ping")
        XCTAssertEqual(ping["ok"] as? Bool, true)
        return session
    }

    @discardableResult
    private func runEdit(_ id: String, on doc: SheetDocument, thin: Bool = true, width: Int = 80) throws -> Bool {
        var opts = EditCommandOptions(thin: thin, width: width)
        return try TreeSheetsEditCommands.execute(id, on: doc, options: &opts)
    }

    // MARK: - Deliverable 1: SCLEFT / SCRIGHT / SCUP / SCDOWN Multi-Selection Clearing & Thin-Line Semantics

    func testWave28SCArrowsClearMultiSelectionAndThinLineEdgeSemantics() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 4, rows: 3))

        // 1a. Multi-selection & anchor clearing on SCLEFT / SCRIGHT / SCUP / SCDOWN
        for (cmd, startSel, expectedSel) in [
            ("SCLEFT", GridSelection(grid: [], x: 2, y: 1, w: 1, h: 1), GridSelection(grid: [], x: 0, y: 1, w: 3, h: 1)),
            ("SCRIGHT", GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1), GridSelection(grid: [], x: 1, y: 1, w: 3, h: 1)),
            ("SCUP", GridSelection(grid: [], x: 2, y: 2, w: 1, h: 1), GridSelection(grid: [], x: 2, y: 0, w: 1, h: 3)),
            ("SCDOWN", GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1), GridSelection(grid: [], x: 2, y: 0, w: 1, h: 3))
        ] {
            doc.choose(startSel)
            doc.extraSelections = [GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)]
            doc.anchor = GridSelection(grid: [], x: 3, y: 2, w: 1, h: 1)
            doc.selectionDirection = (1, -1)

            try runEdit(cmd, on: doc)
            XCTAssertEqual(doc.sel, expectedSel, "\(cmd) should extend selection to grid edge")
            XCTAssertTrue(doc.extraSelections.isEmpty, "\(cmd) must clear stale extraSelections")
            XCTAssertNil(doc.anchor, "\(cmd) must clear stale anchor")
            XCTAssertEqual(doc.selectionDirection.0, 0)
            XCTAssertEqual(doc.selectionDirection.1, 0)
        }

        // 1b. Thin-line boundary cases (`upstream/src/document.h:3234-3245`)
        // SCLEFT on thin vertical line at x == 0 stays at x == 0, w == 0 (never clears selection)
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 0, h: 1))
        try runEdit("SCLEFT", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 0, y: 1, w: 0, h: 1))

        // SCLEFT on thin vertical line at x == 2 extends w = 2, x = 0
        doc.choose(GridSelection(grid: [], x: 2, y: 1, w: 0, h: 1))
        try runEdit("SCLEFT", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 0, y: 1, w: 2, h: 1))

        // SCUP on thin horizontal line at y == 0 stays at y == 0, h == 0
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 0))
        try runEdit("SCUP", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 0))

        // SCUP on thin horizontal line at y == 2 extends h = 2, y = 0
        doc.choose(GridSelection(grid: [], x: 1, y: 2, w: 1, h: 0))
        try runEdit("SCUP", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 1, y: 0, w: 1, h: 2))

        // SCRIGHT on thin vertical line at x == g.cols (4) stays w == 0
        doc.choose(GridSelection(grid: [], x: 4, y: 1, w: 0, h: 1))
        try runEdit("SCRIGHT", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 4, y: 1, w: 0, h: 1))

        // SCRIGHT on thin vertical line at x == 1 extends w = g.cols - x = 3
        doc.choose(GridSelection(grid: [], x: 1, y: 1, w: 0, h: 1))
        try runEdit("SCRIGHT", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 1, y: 1, w: 3, h: 1))

        // SCDOWN on thin horizontal line at y == g.rows (3) stays h == 0
        doc.choose(GridSelection(grid: [], x: 1, y: 3, w: 1, h: 0))
        try runEdit("SCDOWN", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 1, y: 3, w: 1, h: 0))

        // SCDOWN on thin horizontal line at y == 1 extends h = g.rows - y = 2
        doc.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 0))
        try runEdit("SCDOWN", on: doc)
        XCTAssertEqual(doc.sel, GridSelection(grid: [], x: 1, y: 1, w: 1, h: 2))

        // 1c. Inline-edit SCLEFT/SCRIGHT extend word selection cleanly, SCUP/SCDOWN are clean no-ops
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.modifyOne { $0.text = "Alpha Beta Gamma" }
        doc.begin(.offset(6)) // start of "Beta"
        try runEdit("SCRIGHT", on: doc, width: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 10)

        try runEdit("SCUP", on: doc, width: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6, "SCUP in inline edit must be a no-op")
        XCTAssertEqual(doc.editing?.caret.end, 10)

        try runEdit("SCDOWN", on: doc, width: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6, "SCDOWN in inline edit must be a no-op")
        XCTAssertEqual(doc.editing?.caret.end, 10)

        try runEdit("SCLEFT", on: doc, width: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 6)
        XCTAssertEqual(doc.editing?.caret.end, 6)

        try runEdit("SCLEFT", on: doc, width: 6)
        XCTAssertNotNil(doc.editing)
        XCTAssertEqual(doc.editing?.caret.start, 0)
        XCTAssertEqual(doc.editing?.caret.end, 6)
    }

    // MARK: - Deliverable 2: Inline MUP/MDOWN, DELETE_WORD/BACKSPACE_WORD, SetRelSize Neighbor Order

    func testWave28InlineMUpMDownWordDeleteAndSetRelSizeNeighborOrder() throws {
        // 2a. Inline-edit MUP / MDOWN vertical visual-line navigation & edge exit (`selection.h:164-280`)
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 3, defaultWidth: 5))
            d.doc.root.grid!.cells[1].text = "Alpha Beta Gamma"
            d.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
            d.begin(.offset(8)) // line 1 ("Beta"), col 2

            // MDOWN -> line 2 ("Gamma"), col 2 (offset 13)
            try runEdit("MDOWN", on: d, thin: true, width: 5)
            XCTAssertNotNil(d.editing)
            XCTAssertEqual(d.editing?.caret.start, 13)
            XCTAssertEqual(d.editing?.caret.end, 13)

            // MDOWN on last visual line exits inline edit and moves selection down onto thin line below
            try runEdit("MDOWN", on: d, thin: true, width: 5)
            XCTAssertNil(d.editing)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 2, w: 1, h: 0))

            // Re-enter at line 1 ("Beta"), col 1 (offset 7)
            d.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
            d.begin(.offset(7))
            // MUP -> line 0 ("Alpha"), col 1 (offset 1)
            try runEdit("MUP", on: d, thin: true, width: 5)
            XCTAssertNotNil(d.editing)
            XCTAssertEqual(d.editing?.caret.start, 1)

            // MUP on first visual line exits inline edit and moves selection up onto thin line above
            try runEdit("MUP", on: d, thin: true, width: 5)
            XCTAssertNil(d.editing)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        }

        // 2b. DELETE_WORD / BACKSPACE_WORD with selected range, CJK/Emoji/punctuation/spaces, rich runs/links, edited timestamp & undo
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            let initialText = "Alpha 你好... 🌿 Omega"
            d.modifyOne { c in
                c.text = initialText
                c.edited = 1_000 // old timestamp to prove eraseText updates it
                // Bold on "Alpha" [0..5), Italic on "Omega" [14..19) (scalar indices: Alpha=0..5, ' '=5, 你好=6..8, ...=8..11, ' '=11, 🌿=12, ' '=13, Omega=14..19)
                TreeSheetsRichText.setStyle(&c, bit: TextStyleFlags.bold.rawValue, on: true, range: (0, 5))
                TreeSheetsRichText.setStyle(&c, bit: TextStyleFlags.italic.rawValue, on: true, range: (14, 19))
                TreeSheetsRichText.setLink(&c, start: 14, end: 19, target: "https://example.com", internalLink: false)
            }
            d.markWritten(d.saveVersion)

            // Boundary no-ops do NOT dirty document or push undo
            d.begin(.start)
            try runEdit("BACKSPACE_WORD", on: d)
            XCTAssertFalse(d.dirty)
            XCTAssertFalse(d.canUndo)
            XCTAssertEqual(d.one?.text, initialText)

            d.finish()
            d.begin(.end)
            try runEdit("DELETE_WORD", on: d)
            XCTAssertFalse(d.dirty)
            XCTAssertFalse(d.canUndo)

            // Non-empty range selection with DELETE_WORD deletes selected range & shifts runs/links cleanly
            d.editing?.caret = Caret(start: 6, end: 8, backward: false) // "你好" (UTF-16 6..8)
            try runEdit("DELETE_WORD", on: d)
            XCTAssertEqual(d.one?.text, "Alpha ... 🌿 Omega")
            XCTAssertEqual(d.editing?.caret.start, 6)
            XCTAssertEqual(d.editing?.caret.end, 6)
            XCTAssertGreaterThan(d.one?.edited ?? 0, 1_000, "eraseText must update edited timestamp")
            XCTAssertTrue(TreeSheetsRichText.validRuns(d.one!))
            XCTAssertTrue(TreeSheetsRichText.validLinks(d.one!))
            // "Omega" shifted left by 2 scalars: 14-2=12..17
            XCTAssertEqual(d.one?.links.first?.start, 12)
            XCTAssertEqual(d.one?.links.first?.length, 5)
            XCTAssertEqual(d.one?.runs.last?.start, 12)
            XCTAssertEqual(d.one?.runs.last?.length, 5)

            // Undo restores original text, runs, links & caret
            d.undo()
            XCTAssertEqual(d.one?.text, initialText)
            XCTAssertEqual(d.one?.links.first?.start, 14)
            XCTAssertEqual(d.one?.runs.last?.start, 14)

            // Collapsed CJK, punctuation, space, and Emoji word deletion
            d.begin(.offset(6)) // before "你好"
            try runEdit("DELETE_WORD", on: d) // deletes "你好" (2 CJK letters)
            XCTAssertEqual(d.one?.text, "Alpha ... 🌿 Omega")
            try runEdit("DELETE_WORD", on: d) // deletes single punctuation '.'
            XCTAssertEqual(d.one?.text, "Alpha .. 🌿 Omega")

            // Move to end of Emoji 🌿 (UTF-16 offset: "Alpha .. " = 9, "🌿" = 2 UTF-16 units -> offset 11)
            d.editing?.caret = Caret(start: 11, end: 11, backward: false)
            try runEdit("BACKSPACE_WORD", on: d) // deletes 🌿 (surrogate pair!) cleanly
            XCTAssertEqual(d.one?.text, "Alpha ..  Omega")
            XCTAssertEqual(d.editing?.caret.start, 9)
            XCTAssertTrue(TreeSheetsRichText.validRuns(d.one!))
            XCTAssertTrue(TreeSheetsRichText.validLinks(d.one!))

            // Non-empty range selection with BACKSPACE_WORD
            d.editing?.caret = Caret(start: 0, end: 6, backward: false) // "Alpha "
            try runEdit("BACKSPACE_WORD", on: d)
            XCTAssertEqual(d.one?.text, "..  Omega")
            XCTAssertEqual(d.editing?.caret.start, 0)
            XCTAssertEqual(d.one?.links.first?.start, 4) // "Omega" now at scalar 4
            XCTAssertEqual(d.one?.links.first?.length, 5)
        }

        // 2c. `SetRelSize` exact cardinal neighbor priority order (`upstream/src/text.h:1315-1327`):
        // (0, +1) below -> (+1, 0) right -> (0, -1) above -> (-1, 0) left
        do {
            func makeCrossGrid(below: (String, Int32), right: (String, Int32), above: (String, Int32), left: (String, Int32)) -> SheetDocument {
                let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3))
                d.doc.root.grid![1, 2].text = below.0; d.doc.root.grid![1, 2].size = below.1 // (0, +1)
                d.doc.root.grid![2, 1].text = right.0; d.doc.root.grid![2, 1].size = right.1 // (+1, 0)
                d.doc.root.grid![1, 0].text = above.0; d.doc.root.grid![1, 0].size = above.1 // (0, -1)
                d.doc.root.grid![0, 1].text = left.0;  d.doc.root.grid![0, 1].size = left.1  // (-1, 0)
                d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
                return d
            }

            // Priority 1: below wins over right, above, left
            let d1 = makeCrossGrid(below: ("B", -4), right: ("R", -3), above: ("A", -2), left: ("L", -1))
            d1.typeText("X")
            XCTAssertEqual(d1.one?.size, -4, "Below (0, +1) must take first priority")

            // Priority 2: right wins when below is empty
            let d2 = makeCrossGrid(below: ("", -4), right: ("R", -3), above: ("A", -2), left: ("L", -1))
            d2.typeText("X")
            XCTAssertEqual(d2.one?.size, -3, "Right (+1, 0) must take second priority")

            // Priority 3: above wins when below & right are empty
            let d3 = makeCrossGrid(below: ("", -4), right: ("", -3), above: ("A", -2), left: ("L", -1))
            d3.typeText("X")
            XCTAssertEqual(d3.one?.size, -2, "Above (0, -1) must take third priority")

            // Priority 4: left wins when below, right & above are empty
            let d4 = makeCrossGrid(below: ("", -4), right: ("", -3), above: ("", -2), left: ("L", -1))
            d4.typeText("X")
            XCTAssertEqual(d4.one?.size, -1, "Left (-1, 0) must take fourth priority")

            // Edge clamping at bottom-right corner (2, 2): below & right clamp to self (empty), above wins over left
            let dCorner = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3))
            dCorner.doc.root.grid![2, 1].text = "Above"; dCorner.doc.root.grid![2, 1].size = -5
            dCorner.doc.root.grid![1, 2].text = "Left";  dCorner.doc.root.grid![1, 2].size = -2
            dCorner.choose(GridSelection(grid: [], x: 2, y: 2, w: 1, h: 1))
            dCorner.typeText("Corner")
            XCTAssertEqual(dCorner.one?.size, -5)

            // R048 preserved: blank cell with deliberately assigned non-zero size does NOT overwrite from neighbors
            let dPreset = makeCrossGrid(below: ("B", -4), right: ("R", -3), above: ("A", -2), left: ("L", -1))
            dPreset.modifyOne { $0.size = 3 }
            dPreset.typeText("Keep")
            XCTAssertEqual(dPreset.one?.size, 3)
        }
    }

    // MARK: - Deliverable 3: ModifiedWithoutUndo() & Undo-Divergence Invariants

    func testWave28ModifiedWithoutUndoAndUndoDivergenceInvariants() throws {
        // (a) Save -> edit -> undo back to saved state => dirty == false
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
            d.markWritten(d.saveVersion, recovery: false)
            XCTAssertFalse(d.dirty)

            d.change { d.modifyOne { $0.text = "Edit 1" } }
            XCTAssertTrue(d.dirty)

            d.undo()
            XCTAssertFalse(d.dirty, "Undoing back to exact saved state must clear dirty")
        }

        // (b) Save -> edit -> undo past save -> new edit (diverged branch at same undo depth!) => dirty == true forever until next save
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
            d.change { d.modifyOne { $0.text = "Step 1" } }
            d.markWritten(d.saveVersion, recovery: false) // saved at undo depth 1
            XCTAssertFalse(d.dirty)

            d.change { d.modifyOne { $0.text = "Step 2" } } // depth 2
            XCTAssertTrue(d.dirty)

            d.undo() // back to Step 1 (saved state)
            XCTAssertFalse(d.dirty)

            d.undo() // undo PAST save (depth 0)
            XCTAssertTrue(d.dirty)

            // Diverged branch at SAME undo depth (depth 1)!
            d.change { d.modifyOne { $0.text = "Diverged Step 1" } }
            XCTAssertTrue(d.dirty, "Diverged branch at same undo depth must remain dirty")

            // Undoing or redoing on the diverged branch must NEVER clear dirty
            d.undo()
            XCTAssertTrue(d.dirty)
            d.redo()
            XCTAssertTrue(d.dirty)

            // Only a fresh full save clears dirty
            d.markWritten(d.saveVersion, recovery: false)
            XCTAssertFalse(d.dirty)
        }

        // (c) Save -> change password / auto-export setting -> undo prior edit => STILL dirty == true until saved!
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
            d.change { d.modifyOne { $0.text = "Before Save" } }
            d.markWritten(d.saveVersion, recovery: false)
            XCTAssertFalse(d.dirty)
            XCTAssertNotNil(d.saved)

            // No-op autoExport / protection changes must NOT dirty or invalidate saved
            d.setAutoExport(0)
            XCTAssertFalse(d.dirty)
            d.setProtection(nil)
            XCTAssertFalse(d.dirty)

            // Non-undoable autoExport change calls markModifiedWithoutUndo() -> invalidates saved
            d.setAutoExport(1)
            XCTAssertTrue(d.dirty)
            XCTAssertNil(d.saved, "markModifiedWithoutUndo() must invalidate saved baseline")

            // Undo prior cell edit -> STILL dirty, and autoExport stays 1!
            d.undo()
            XCTAssertEqual(d.one?.text, "")
            XCTAssertEqual(d.doc.autoExport, 1)
            XCTAssertTrue(d.dirty, "Undoing prior cell edit after autoExport change must keep dirty == true")

            // Redo prior cell edit -> STILL dirty!
            d.redo()
            XCTAssertEqual(d.one?.text, "Before Save")
            XCTAssertTrue(d.dirty)

            // Even toggling autoExport back to 0 without saving keeps dirty == true!
            d.setAutoExport(0)
            XCTAssertTrue(d.dirty)
            XCTAssertNil(d.saved)

            // Save clears dirty
            d.markWritten(d.saveVersion, recovery: false)
            XCTAssertFalse(d.dirty)

            // Non-undoable password protection change calls markModifiedWithoutUndo()
            let prot = try TreeSheetsEncryption.deriveProtection(password: "wave28-secret")
            d.setProtection(prot)
            XCTAssertTrue(d.dirty)
            XCTAssertNil(d.saved)
            d.undo()
            XCTAssertTrue(d.dirty, "Undoing prior cell edit after password change must keep dirty == true")
            d.redo()
            XCTAssertTrue(d.dirty)
            d.markWritten(d.saveVersion, recovery: false)
            XCTAssertFalse(d.dirty)

            // Direct markModifiedWithoutUndo() helper contract
            d.markModifiedWithoutUndo()
            XCTAssertTrue(d.dirty)
            XCTAssertNil(d.saved)
        }
    }

    // MARK: - Deliverable 4: Save Cancel Status & AutoSave Recovery `.tmp` Lifecycle E2E

    func testWave28SaveCancelStatusAndAutoSaveRecoveryLifecycleE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave28-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: profileDir)
        defer { session.terminateAndWait() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("NEW")

        let recoveryDir = profileDir.appendingPathComponent("recovery", isDirectory: true)
        let namedURL = tempDir.appendingPathComponent("ledger.cts")
        let namedTmpURL = tempDir.appendingPathComponent("ledger.tmp")

        // 4a. AutoSave skips untitled documents (`fileURL == nil`), even when dirty & AUTOSAVE == true (`document.h:2292`)
        _ = try session.command("setPreference", args: ["id": "AUTOSAVE", "value": true])
        _ = try session.command("editText", args: ["path": "0", "text": "Untitled Draft"])
        let afterUntitledAutoSave = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertEqual(afterUntitledAutoSave["dirty"] as? Bool, true)
        XCTAssertEqual(afterUntitledAutoSave["modifiedMark"] as? String, "*",
                       "AutoSave must skip untitled documents (fileURL == nil)")
        let recAfterUntitled = (try? FileManager.default.contentsOfDirectory(atPath: recoveryDir.path)) ?? []
        XCTAssertTrue(recAfterUntitled.isEmpty, "Untitled doc must not emit recovery copy")

        // 4b. SAVEAS cancel sets localized `"Save cancelled."` without altering fileURL or clearing dirty (`document.h:2286`)
        _ = try session.command("saveFile", args: ["path": namedURL.path])
        _ = try session.command("editText", args: ["path": "0", "text": "Edited Before Cancel"])
        let beforeCancel = try session.command("getState")
        XCTAssertEqual(beforeCancel["dirty"] as? Bool, true)
        XCTAssertEqual(beforeCancel["filePath"] as? String, namedURL.path)

        let afterSaveAsCancel = try session.command("SAVEAS")
        XCTAssertEqual(afterSaveAsCancel["statusMessage"] as? String, "Save cancelled.")
        XCTAssertEqual(afterSaveAsCancel["filePath"] as? String, namedURL.path, "Cancelled SAVEAS must not alter fileURL")
        XCTAssertEqual(afterSaveAsCancel["dirty"] as? Bool, true, "Cancelled SAVEAS must not clear dirty")

        // Pending Save As cancel flow (`beginSaveAs` -> `cancelSaveAs`) also reports localized `"Save cancelled."`
        _ = try session.command("beginSaveAs")
        let afterPendingCancel = try session.command("cancelSaveAs")
        XCTAssertEqual(afterPendingCancel["statusMessage"] as? String, "Save cancelled.")
        XCTAssertEqual(afterPendingCancel["pendingSaveAs"] as? Bool, false)
        XCTAssertEqual(afterPendingCancel["filePath"] as? String, namedURL.path)
        XCTAssertEqual(afterPendingCancel["dirty"] as? Bool, true)

        // Localized Chinese `"Save cancelled."` & password status messages (`zh_CN` & `zh_TW`)
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let zhHansCancel = try session.command("SAVEAS")
        XCTAssertEqual(zhHansCancel["statusMessage"] as? String, "已取消保存。")
        let zhHansPwUnchanged = try session.command("setPassword", args: ["password": ""])
        XCTAssertEqual(zhHansPwUnchanged["statusMessage"] as? String, "密码未更改。")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let zhHantCancel = try session.command("SAVEAS")
        XCTAssertEqual(zhHantCancel["statusMessage"] as? String, "已取消儲存。")
        let zhHantPwUnchanged = try session.command("setPassword", args: ["password": ""])
        XCTAssertEqual(zhHantPwUnchanged["statusMessage"] as? String, "密碼未變更。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 4c. AutoSave respects `AUTOSAVE` toggle (`settings.autoSaveRecovery == false` suppresses `.tmp`)
        _ = try session.command("setPreference", args: ["id": "AUTOSAVE", "value": false])
        let whileAutoSaveOff = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertEqual(whileAutoSaveOff["modifiedMark"] as? String, "*")
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path),
                       "AUTOSAVE=false must suppress .tmp creation")

        // Also test `checkAutoSaveRecovery` with `respectSetting: true`
        let whileRespectingOff = try session.command("checkAutoSaveRecovery", args: [
            "forceInactive": true,
            "respectSetting": true
        ])
        XCTAssertEqual(whileRespectingOff["modifiedMark"] as? String, "*")
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path))

        // Re-enable `AUTOSAVE` -> dirty named doc writes `.tmp` atomically & flips modifiedMark to `+`
        _ = try session.command("setPreference", args: ["id": "AUTOSAVE", "value": true])
        let afterAutoSaveOn = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertEqual(afterAutoSaveOn["modifiedMark"] as? String, "+")
        XCTAssertTrue(FileManager.default.fileExists(atPath: namedTmpURL.path))
        let tmpSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: namedTmpURL))
        XCTAssertEqual(tmpSheet.cell(at: [0])?.text, "Edited Before Cancel")

        // Manual save cleans up `.tmp` and clears dirty; subsequent AutoSave skips clean document!
        let afterManualSave = try session.command("SAVE")
        XCTAssertEqual(afterManualSave["dirty"] as? Bool, false)
        XCTAssertEqual(afterManualSave["modifiedMark"] as? String, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path),
                       "Manual SAVE must clean up sibling .tmp recovery file")

        let afterCleanAutoSave = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertEqual(afterCleanAutoSave["dirty"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path),
                       "AutoSave must skip clean documents")

        // 4d. Encrypted `.cts` autosave never leaks plaintext `.tmp` (`Wave 19` invariant) + undo after setPassword stays dirty!
        _ = try session.command("editText", args: ["path": "0", "text": "Top Secret"])
        _ = try session.command("SAVE")
        _ = try session.command("editText", args: ["path": "0", "text": "Plaintext Draft"])
        _ = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: namedTmpURL.path))
        XCTAssertFalse(TreeSheetsEncryption.isEncryptedFile(at: namedTmpURL))

        // Enabling password purges stale plaintext `.tmp` and marks document dirty via ModifiedWithoutUndo
        let pwSet = try session.command("setPassword", args: ["password": "vault-key-28"])
        XCTAssertEqual(pwSet["dirty"] as? Bool, true)
        XCTAssertEqual(pwSet["statusMessage"] as? String, "The document will be encrypted when saved.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path),
                       "Enabling password must purge stale plaintext .tmp")

        // Undoing prior cell edit after setPassword MUST keep dirty == true!
        let afterUndoPostPw = try session.command("UNDO")
        XCTAssertEqual(afterUndoPostPw["dirty"] as? Bool, true,
                       "Undo after setPassword must NEVER flip dirty back to false")

        // AutoSave on encrypted doc writes ONLY encrypted `.tmp`
        _ = try session.command("checkMaintenance", args: ["forceInactive": true])
        XCTAssertTrue(FileManager.default.fileExists(atPath: namedTmpURL.path))
        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: namedTmpURL),
                      "Encrypted document autosave must never write plaintext .tmp")

        // Manual save writes encrypted `.cts` and removes `.tmp`
        let afterEncSave = try session.command("SAVE")
        XCTAssertEqual(afterEncSave["dirty"] as? Bool, false)
        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: namedURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: namedTmpURL.path))
    }
}
