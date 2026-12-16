import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 26 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `ToggleCheck(bool click)` inline-edit caret shifting, rich-text run/link preservation,
///    atomic undo/redo, multi-cell & scattered `extraSelections`, and `NoSel()` (`upstream/src/document.h:4819-4851`).
/// 2. `System::IsTSV` tab-indented outline disambiguation & `FilterControls` in `pasteText`
///    (`upstream/src/system.h:861-873`, `document.h:4233-4236, 4284-4305`).
/// 3. `System::FillRows` indented import max-depth clamping (`g_max_depth = 500`), `CountCol` (`' '`/`'\t'`),
///    and `FilterControls` parity (`upstream/src/system.h:861-896`, `main.cpp:20`).
/// 4. `Document::TagSet` multi-cell edit-exit, timestamp, `SetText` rich-text reset, formula sync,
///    and `TAGADD`/`TAGREMOVE` hygiene (`upstream/src/document.h:4853-4870, 3774-3787`).
/// 5. `System::AddImageToList` image scale clamping (`[1/16, 100]`) across `.cts` binary loading,
///    `Picture` construction/mutation/Codable, deduplication, and workbench paste/import (`upstream/src/system.h:898-906`, `main.cpp:22-23`).
final class Wave26UpstreamCppParityTests: XCTestCase {

    // MARK: - Helpers

    private func makePNG(width: Int = 8, height: Int = 8, seed: UInt8 = 1) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4 + 0] = seed &+ UInt8(i % 251)
            pixels[i * 4 + 1] = 0x40
            pixels[i * 4 + 2] = 0xc0
            pixels[i * 4 + 3] = 0xff
        }
        return try TreeSheetsImageResampler.encode(
            RGBAPixelBuffer(width: width, height: height, data: pixels),
            format: .png
        )
    }

    /// Builds a minimal CTS v31 binary containing one PNG image with an arbitrary raw 10-byte
    /// 80-bit IEEE extended float as its display scale so corrupt/malicious `.cts` files can be tested.
    private func makeRawCTSWithImageScaleBytes(_ rawExtended10Bytes: [UInt8], pngBytes: Data) throws -> Data {
        precondition(rawExtended10Bytes.count == 10)
        var baseSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        baseSheet.images = [Picture(format: .png, scale: 1.0, bytes: pngBytes)]
        baseSheet.root.grid!.cells[0].image = 0
        baseSheet.root.grid!.cells[0].text = "Photo"
        let validCTS = try TreeSheetsCTS.writeCTS(baseSheet)
        var bytes = [UInt8](validCTS)
        // Header layout for CTS v31 unencrypted:
        // [0..3] "TSFF", [4] version(31), [5] flags(0), [6] selW, [7] selH, [8] zoom, [9] autoExport,
        // [10] 'I' (73), [11..20] 10-byte 80-bit extended display_scale
        XCTAssertEqual(bytes[10], 73) // 'I'
        for i in 0..<10 {
            bytes[11 + i] = rawExtended10Bytes[i]
        }
        return Data(bytes)
    }

    private func maxDepth(of grid: Grid, currentDepth: Int = 1) -> Int {
        var deepest = currentDepth
        for cell in grid.cells {
            if let sub = cell.grid {
                deepest = max(deepest, maxDepth(of: sub, currentDepth: currentDepth + 1))
            }
        }
        return deepest
    }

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
        for rel in [".build/debug/TreeSheetsApp", ".build/arm64-apple-macosx/debug/TreeSheetsApp"] {
            let candidate = repoRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(userDataDir: URL, extraArgs: [String] = []) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--headless",
            "--agent",
            "--agent-endpoint=\(endpointMarker.path)",
            "--user-data-dir=\(userDataDir.path)"
        ]
        args.append(contentsOf: extraArgs)
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var resolvedSockPath: String? = nil
        var resolvedToken: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave26Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
            }
            let candidateSock: String
            if let written = try? String(contentsOf: endpointMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty {
                candidateSock = written
            } else {
                candidateSock = expectedSockPath
            }
            let candidateTokenPath = candidateSock + ".token"
            if FileManager.default.fileExists(atPath: candidateSock),
               let tok = try? String(contentsOfFile: candidateTokenPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !tok.isEmpty {
                resolvedSockPath = candidateSock
                resolvedToken = tok
                break
            }
            usleep(25_000)
        }
        guard let sockPath = resolvedSockPath, let token = resolvedToken else {
            proc.terminate()
            proc.waitUntilExit()
            throw NSError(domain: "Wave26Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for TreeSheetsApp agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sockPath, tokenPath: sockPath + ".token", token: token)
    }

    // MARK: - 1. ToggleCheck Inline-Edit Caret Shifting & Rich-Text Preservation

    func testToggleCheckInlineEditCaretShiftingRichTextAndMultiSelections() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        sheet.root.grid![0, 0].text = "Hello World"
        sheet.root.grid![0, 0].runs = [TextRun(start: 6, length: 5, style: TextStyleFlags.bold.rawValue, color: 0x0044aa)]
        sheet.root.grid![0, 0].links = [TextLink(start: 0, length: 5, internalLink: false, target: "https://example.com")]
        sheet.root.grid![0, 0].edited = 1

        let d = SheetDocument(doc: sheet)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.begin(.offset(3))
        d.editing?.caret = Caret(start: 3, end: 8, backward: true)

        var opts = EditCommandOptions()

        // 1A. Inserting "☐ " while inline editing keeps edit mode active and shifts caret by +2
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertNotNil(d.editing, "TOGGLECHECK must NOT forcibly exit inline edit mode")
        XCTAssertEqual(d.one?.text, "☐ Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 5, end: 10, backward: true))
        XCTAssertEqual(d.one?.runs, [TextRun(start: 8, length: 5, style: TextStyleFlags.bold.rawValue, color: 0x0044aa)])
        XCTAssertEqual(d.one?.links, [TextLink(start: 2, length: 5, internalLink: false, target: "https://example.com")])
        XCTAssertGreaterThan(d.one?.edited ?? 0, 1)

        // Undo restores pre-toggle text, runs, links, AND pre-toggle caret; Redo restores post-toggle caret
        d.undo()
        XCTAssertEqual(d.one?.text, "Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 3, end: 8, backward: true))
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: TextStyleFlags.bold.rawValue, color: 0x0044aa)])
        XCTAssertEqual(d.one?.links, [TextLink(start: 0, length: 5, internalLink: false, target: "https://example.com")])

        d.redo()
        XCTAssertEqual(d.one?.text, "☐ Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 5, end: 10, backward: true))

        // 1B. Toggling "☐" -> "☑" keeps caret shift = 0 and preserves rich runs/links
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.one?.text, "☑ Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 5, end: 10, backward: true))
        XCTAssertEqual(d.one?.runs, [TextRun(start: 8, length: 5, style: TextStyleFlags.bold.rawValue, color: 0x0044aa)])
        XCTAssertEqual(d.one?.links, [TextLink(start: 2, length: 5, internalLink: false, target: "https://example.com")])

        // 1C. CHECKCLICK while ticked toggles "☑" -> "☐" WITHOUT removing checkbox and preserves inline edit
        _ = try TreeSheetsEditCommands.execute("CHECKCLICK", on: d, options: &opts)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.one?.text, "☐ Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 5, end: 10, backward: true))

        // 1D. Toggle back to "☑", then remove "☑ " -> shift = -2, caret returns to (3, 8)
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertEqual(d.one?.text, "☑ Hello World")
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.one?.text, "Hello World")
        XCTAssertEqual(d.editing?.caret, Caret(start: 3, end: 8, backward: true))
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: TextStyleFlags.bold.rawValue, color: 0x0044aa)])
        XCTAssertEqual(d.one?.links, [TextLink(start: 0, length: 5, internalLink: false, target: "https://example.com")])

        // 1E. Clamping caret to >= 0 when removing "☑ " while caret sits inside prefix
        d.finish()
        d.doc.root.grid![0, 0].text = "☑ Hello"
        d.begin(.offset(1))
        d.editing?.caret = Caret(start: 1, end: 3, backward: false)
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.one?.text, "Hello")
        XCTAssertEqual(d.editing?.caret, Caret(start: 0, end: 1, backward: false))

        // 1F. Removing "☑" WITHOUT trailing space ("☑Hello") shifts caret by -1
        d.finish()
        d.doc.root.grid![0, 0].text = "☑Hello"
        d.begin(.offset(1))
        d.editing?.caret = Caret(start: 1, end: 6, backward: false)
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.one?.text, "Hello")
        XCTAssertEqual(d.editing?.caret, Caret(start: 0, end: 5, backward: false))

        // 1G. Multi-cell & scattered `extraSelections` cycle atomically
        d.finish()
        d.doc.root.grid![0, 0].text = "Alpha"
        d.doc.root.grid![1, 0].text = "Untouched"
        d.doc.root.grid![2, 0].text = "☐ Gamma"
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.toggleSelection(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        XCTAssertEqual(d.multiSelectedCellPaths(recursive: false).count, 2)

        // First TOGGLECHECK: only cell without checkbox gets "☐ "; existing "☐ Gamma" is untouched
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "☐ Alpha")
        XCTAssertEqual(d.doc.root.grid![1, 0].text, "Untouched")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "☐ Gamma")

        // Second TOGGLECHECK: all have boxes -> all get ticked
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "☑ Alpha")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "☑ Gamma")

        // CHECKCLICK on all-ticked scattered selection unticks without removing
        _ = try TreeSheetsEditCommands.execute("CHECKCLICK", on: d, options: &opts)
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "☐ Alpha")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "☐ Gamma")

        // Tick then remove in a single atomic undo step
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        _ = try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "Alpha")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "Gamma")
        d.undo()
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "☑ Alpha")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "☑ Gamma")

        // 1H. Thin & nil selections return NoSel() (`TreeSheetsError.missingSelection`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("TOGGLECHECK", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }
        d.choose(nil)
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("CHECKCLICK", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
        }
    }

    // MARK: - 2. IsTSV Disambiguation & FilterControls in pasteText

    func testIsTSVTabIndentedOutlineDisambiguationAndFilterControls() throws {
        // 2A. Exact C++ `System::IsTSV` predicate (`upstream/src/system.h:868-873`)
        XCTAssertFalse(TreeSheetsGrids.isTSV(["\tTotal"]))
        XCTAssertFalse(TreeSheetsGrids.isTSV(["\tChild 1", "\t\tGrandchild 1"]))
        XCTAssertFalse(TreeSheetsGrids.isTSV(["  \tOne", "\t  Two", "   \t\tThree"]))
        XCTAssertTrue(TreeSheetsGrids.isTSV(["A\tB"]))
        XCTAssertTrue(TreeSheetsGrids.isTSV(["\tA\tB", "\t\tC"]))
        XCTAssertTrue(TreeSheetsGrids.isTSV(["  \tKey\tValue"]))

        // 2B. Multi-line tab-indented outline MUST paste as a nested outline (NOT a flat TSV table!)
        let outlineDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        try TreeSheetsGrids.pasteText(in: outlineDoc, input: "\tChild 1\n\t\tGrandchild 1\n\tChild 2")
        XCTAssertEqual(outlineDoc.doc.root.grid?.cols, 1, "Tab-indented outline must not become multi-column TSV")
        XCTAssertEqual(outlineDoc.doc.root.grid?.rows, 2)
        XCTAssertEqual(outlineDoc.doc.root.grid?[0, 0].text, "Child 1")
        XCTAssertEqual(outlineDoc.doc.root.grid?[0, 0].grid?.cells.map(\.text), ["Grandchild 1"])
        XCTAssertEqual(outlineDoc.doc.root.grid?[0, 1].text, "Child 2")

        // 2C. Forced TSV (`PASTETSV`) on the same tab-indented lines produces flat 3-column TSV
        let forcedTSVDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        try TreeSheetsGrids.pasteText(in: forcedTSVDoc, input: "\tChild 1\n\t\tGrandchild 1", forceTable: true)
        XCTAssertEqual(forcedTSVDoc.doc.root.grid?.cols, 3)
        XCTAssertEqual(forcedTSVDoc.doc.root.grid?.rows, 2)
        XCTAssertEqual(forcedTSVDoc.doc.root.grid?[0, 0].text, "")
        XCTAssertEqual(forcedTSVDoc.doc.root.grid?[1, 0].text, "Child 1")
        XCTAssertEqual(forcedTSVDoc.doc.root.grid?[2, 1].text, "Grandchild 1")

        // 2D. Multi-line real TSV with a leading-tab first row still pastes as TSV because row 2 has a tab after CountCol
        let mixedTSVDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        try TreeSheetsGrids.pasteText(in: mixedTSVDoc, input: "\tTotal\nItem\t42")
        XCTAssertEqual(mixedTSVDoc.doc.root.grid?.cols, 2)
        XCTAssertEqual(mixedTSVDoc.doc.root.grid?.rows, 2)
        XCTAssertEqual(mixedTSVDoc.doc.root.grid?.cells.map(\.text), ["", "Total", "Item", "42"])

        // 2E. Single-line paste filters ASCII controls (< 0x20 -> ' ') in both grid mode and inline edit mode
        let ctrlDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        try TreeSheetsGrids.pasteText(in: ctrlDoc, input: "Hello\u{0007}\u{0001}World\u{001F}!")
        XCTAssertEqual(ctrlDoc.doc.root.grid?[0, 0].text, "Hello  World !")

        // While inline-editing, single-line leading-tab text inserts space-filtered text instead of turning into TSV
        ctrlDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        ctrlDoc.begin(.offset(5))
        try TreeSheetsGrids.pasteText(in: ctrlDoc, input: "\tTab\u{000B}Val")
        XCTAssertNotNil(ctrlDoc.editing)
        XCTAssertEqual(ctrlDoc.doc.root.grid?[0, 0].text, "Hello Tab Val  World !")
        XCTAssertEqual(ctrlDoc.editing?.caret, Caret(start: 13, end: 13, backward: false))
    }

    // MARK: - 3. FillRows Max-Depth Clamping, CountCol & FilterControls Parity

    func testFillRowsMaxDepthClampingCountColAndFilterControls() throws {
        // 3A. Exact C++ `CountCol` counts only `' '` and `'\t'` (1 per character)
        XCTAssertEqual(TreeSheetsExchange.countLeadingIndent("  \t\tHello"), 4)
        XCTAssertEqual(TreeSheetsExchange.countLeadingIndent("\u{0007}Bell"), 0)
        XCTAssertEqual(TreeSheetsExchange.countLeadingIndent("\u{00A0}NBSP"), 0)

        // 3B. `clampDepth: true` turns lines deeper than `maxDepth` into sibling rows at the deepest allowed level
        let shallowLines = [
            "L0",
            " L1",
            "  L2",
            "   L3",
            "    L4",
            "   L3b",
            " L1b",
            "L0b"
        ].joined(separator: "\n")
        let clamped3 = try TreeSheetsExchange.indented(shallowLines, maxDepth: 3, clampDepth: true)
        XCTAssertEqual(maxDepth(of: clamped3), 3)
        XCTAssertEqual(clamped3.cells.map(\.text), ["L0", "L0b"])
        let l0Sub = try XCTUnwrap(clamped3.cells[0].grid)
        XCTAssertEqual(l0Sub.cells.map(\.text), ["L1", "L1b"])
        let l1Sub = try XCTUnwrap(l0Sub.cells[0].grid)
        XCTAssertEqual(l1Sub.cells.map(\.text), ["L2", "L3", "L4", "L3b"])
        XCTAssertNil(l1Sub.cells[0].grid)

        // 3C. 700-level deep outline with `clampDepth: true` (default `maxDepth = 500`) succeeds cleanly
        let deep700 = (0..<700).map { String(repeating: " ", count: $0) + "item\($0)" }.joined(separator: "\n")
        let clamped500 = try TreeSheetsExchange.indented(deep700, clampDepth: true)
        XCTAssertEqual(maxDepth(of: clamped500), TreeSheetsConstants.maxDepth)
        // Walk down to depth 499 (`item498`) and verify its grid holds `item499..item699` (201 siblings at depth 500)
        var cursorGrid: Grid? = clamped500
        for level in 0..<499 {
            let g = try XCTUnwrap(cursorGrid)
            XCTAssertEqual(g.cells.count, 1)
            XCTAssertEqual(g.cells[0].text, "item\(level)")
            cursorGrid = g.cells[0].grid
        }
        let deepestGrid = try XCTUnwrap(cursorGrid)
        XCTAssertEqual(deepestGrid.cells.count, 201)
        XCTAssertEqual(deepestGrid.cells.first?.text, "item499")
        XCTAssertEqual(deepestGrid.cells.last?.text, "item699")
        XCTAssertNil(deepestGrid.cells.first?.grid)

        // Default `clampDepth: false` preserves hardening throw contract
        XCTAssertThrowsError(try TreeSheetsExchange.indented(deep700))

        // 3D. Intermediate de-indent re-enters existing child subgrid (`0 -> 4 -> 2` -> B and C are siblings under A)
        let reenter = try TreeSheetsExchange.indented("A\n    B\n  C")
        XCTAssertEqual(reenter.cells.map(\.text), ["A"])
        XCTAssertEqual(reenter.cells[0].grid?.cells.map(\.text), ["B", "C"])

        // 3E. Leading tabs + control chars in text are filtered 1-for-1 (`FilterControls`)
        let tabCtrl = try TreeSheetsExchange.indented("\tRoot\u{0007}1\n\t\tLeaf\tInline\u{001F}Z")
        XCTAssertEqual(tabCtrl.cells.map(\.text), ["Root 1"])
        XCTAssertEqual(tabCtrl.cells[0].grid?.cells.map(\.text), ["Leaf Inline Z"])
    }

    // MARK: - 4. TagSet Multi-Cell Edit-Exit, Timestamp & Rich-Text Reset Hygiene

    func testTagSetMultiCellEditExitTimestampRichTextResetAndTagAddRemove() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        sheet.root.grid![0, 0].text = "Urgent task"
        sheet.root.grid![0, 0].runs = [TextRun(start: 0, length: 6, style: TextStyleFlags.bold.rawValue, color: 0xff0000)]
        sheet.root.grid![0, 0].links = [TextLink(start: 0, length: 11, internalLink: false, target: "https://example.com")]
        sheet.root.grid![0, 0].edited = 1

        sheet.root.grid![1, 0].text = "Keep Me"
        sheet.root.grid![1, 0].edited = 1

        sheet.root.grid![2, 0].text = "=10+20"
        sheet.root.grid![2, 0].type = 6 // CT_FORMULA
        sheet.root.grid![2, 0].runs = [TextRun(start: 0, length: 6, style: TextStyleFlags.italic.rawValue, color: nil)]
        sheet.root.grid![2, 0].edited = 1

        sheet.setTag("Urgent", background: 0xffe0e0, foreground: 0xcc0000)

        let d = SheetDocument(doc: sheet)

        // 4A. Missing/thin selection returns NoSel() (`missingSelection`)
        d.choose(nil)
        XCTAssertThrowsError(try d.applyTag("Urgent")) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0))
        XCTAssertThrowsError(try d.applyTag("Urgent")) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
        }

        // 4B. Applying tag while inline-editing exits inline edit, clears runs/links, resets formula type, updates timestamp
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.begin(.end)
        XCTAssertNotNil(d.editing)
        try d.applyTag("Urgent")
        XCTAssertNil(d.editing, "TagSet must exit inline edit mode")
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "Urgent")
        XCTAssertTrue(d.doc.root.grid![0, 0].runs.isEmpty, "TagSet must clear stale rich-text runs (SetText)")
        XCTAssertTrue(d.doc.root.grid![0, 0].links.isEmpty, "TagSet must clear stale hyperlinks (SetText)")
        XCTAssertGreaterThan(d.doc.root.grid![0, 0].edited, 1)
        XCTAssertEqual(d.doc.tagColors(for: "Urgent")?.background, 0xffe0e0)
        XCTAssertEqual(d.doc.tagColors(for: "Urgent")?.foreground, 0xcc0000)

        // Undo restores original text, runs, links, and timestamp
        d.undo()
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "Urgent task")
        XCTAssertEqual(d.doc.root.grid![0, 0].runs.count, 1)
        XCTAssertEqual(d.doc.root.grid![0, 0].links.count, 1)

        // 4C. Multi-cell scattered `extraSelections` (`[0]` rich text + `[2]` formula) in ONE atomic undo step
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.toggleSelection(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        try d.applyTag("Urgent\u{0007}")

        XCTAssertEqual(d.doc.root.grid![0, 0].text, "Urgent ")
        XCTAssertTrue(d.doc.root.grid![0, 0].runs.isEmpty)
        XCTAssertTrue(d.doc.root.grid![0, 0].links.isEmpty)
        XCTAssertEqual(d.doc.root.grid![1, 0].text, "Keep Me")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "Urgent ")
        XCTAssertEqual(d.doc.root.grid![2, 0].type, 0, "Formula cell must revert to CT_DATA after TagSet")
        XCTAssertTrue(d.doc.root.grid![2, 0].runs.isEmpty)
        XCTAssertGreaterThan(d.doc.root.grid![2, 0].edited, 1)

        d.undo()
        XCTAssertEqual(d.doc.root.grid![0, 0].text, "Urgent task")
        XCTAssertEqual(d.doc.root.grid![2, 0].text, "=10+20")
        XCTAssertEqual(d.doc.root.grid![2, 0].type, 6)

        // 4D. `TAGADD` / `TAGREMOVE` return NoSel() on missing selection (`document.h:3047`),
        //     and iterate 0 cells cleanly with zero undo on thin selection (`document.h:3774-3787`).
        var opts = EditCommandOptions()
        d.choose(nil)
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
        }
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("TAGREMOVE", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
        }
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))
        let revBeforeThinTag = d.revision
        let tagsBeforeThinTag = d.doc.tags
        XCTAssertNoThrow(try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts))
        XCTAssertNoThrow(try TreeSheetsEditCommands.execute("TAGREMOVE", on: d, options: &opts))
        XCTAssertEqual(d.revision, revBeforeThinTag, "TAGADD/TAGREMOVE on thin selection must be zero-undo no-ops")
        XCTAssertEqual(d.doc.tags, tagsBeforeThinTag)
    }

    // MARK: - 5. AddImageToList Scale Clamping on .cts Load, Construction & Import

    func testAddImageToListScaleClampingOnCTSLoadAndConstruction() throws {
        let png = try makePNG(width: 12, height: 10, seed: 7)

        // 5A. `Picture.init`, mutation `didSet`, and Codable decoding all clamp to `[1/16, 100]` (non-finite -> `1.0`)
        XCTAssertEqual(Picture(format: .png, scale: .nan, bytes: png).scale, 1.0)
        XCTAssertEqual(Picture(format: .png, scale: .infinity, bytes: png).scale, 1.0)
        XCTAssertEqual(Picture(format: .png, scale: -.infinity, bytes: png).scale, 1.0)
        XCTAssertEqual(Picture(format: .png, scale: 0.0, bytes: png).scale, TreeSheetsConstants.minImageScale)
        XCTAssertEqual(Picture(format: .png, scale: -5.0, bytes: png).scale, TreeSheetsConstants.minImageScale)
        XCTAssertEqual(Picture(format: .png, scale: 1e-12, bytes: png).scale, TreeSheetsConstants.minImageScale)
        XCTAssertEqual(Picture(format: .png, scale: 1000.0, bytes: png).scale, TreeSheetsConstants.maxImageScale)
        XCTAssertEqual(Picture(format: .png, scale: 2.5, bytes: png).scale, 2.5)

        var mutablePic = Picture(format: .png, scale: 2.0, bytes: png)
        mutablePic.scale = 0.0
        XCTAssertEqual(mutablePic.scale, TreeSheetsConstants.minImageScale)
        mutablePic.scale = .nan
        XCTAssertEqual(mutablePic.scale, 1.0)
        mutablePic.scale = 500.0
        XCTAssertEqual(mutablePic.scale, TreeSheetsConstants.maxImageScale)

        // Codable JSON decoding with extreme/zero scale clamps on decode
        let encodedValid = try JSONEncoder().encode(Picture(format: .png, scale: 1.0, bytes: png))
        var jsonObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedValid) as? [String: Any])
        jsonObj["scale"] = 0.0001
        let rawJSON = try JSONSerialization.data(withJSONObject: jsonObj)
        let decodedPic = try JSONDecoder().decode(Picture.self, from: rawJSON)
        XCTAssertEqual(decodedPic.scale, TreeSheetsConstants.minImageScale)

        // 5B. `pictureIndex` (`AddImageToList`) deduplicates pictures whose clamped scales match
        var dedupSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        let idxTinyA = TreeSheetsPictures.pictureIndex(in: &dedupSheet, picture: Picture(format: .png, scale: 1e-9, bytes: png))
        let idxTinyB = TreeSheetsPictures.pictureIndex(in: &dedupSheet, picture: Picture(format: .png, scale: 1.0 / 16.0, bytes: png))
        XCTAssertEqual(idxTinyA, idxTinyB)
        let idxHugeA = TreeSheetsPictures.pictureIndex(in: &dedupSheet, picture: Picture(format: .png, scale: 9999.0, bytes: png))
        let idxHugeB = TreeSheetsPictures.pictureIndex(in: &dedupSheet, picture: Picture(format: .png, scale: 100.0, bytes: png))
        XCTAssertEqual(idxHugeA, idxHugeB)
        XCTAssertNotEqual(idxTinyA, idxHugeA)

        // 5C. Corrupted 80-bit extended floats in raw `.cts` binary files clamp safely on `readCTS` & never produce NaN layout
        let corruptVectors: [(label: String, bytes: [UInt8], expected: Double)] = [
            ("zero",     [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], TreeSheetsConstants.minImageScale),
            ("neg-zero", [0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], TreeSheetsConstants.minImageScale),
            ("neg-five", [0xc0, 0x01, 0xa0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], TreeSheetsConstants.minImageScale),
            ("subnorm",  [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], TreeSheetsConstants.minImageScale),
            ("pos-inf",  [0x7f, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], 1.0),
            ("neg-inf",  [0xff, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], 1.0),
            ("qnan",     [0x7f, 0xff, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], 1.0),
            ("huge",     [0x40, 0x10, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], TreeSheetsConstants.maxImageScale)
        ]

        for vector in corruptVectors {
            let ctsData = try makeRawCTSWithImageScaleBytes(vector.bytes, pngBytes: png)
            let loaded = try TreeSheetsCTS.readCTS(ctsData)
            XCTAssertEqual(loaded.images.count, 1, "Failed vector: \(vector.label)")
            XCTAssertEqual(loaded.images[0].scale, vector.expected, accuracy: 1e-12, "Mismatch on vector: \(vector.label)")
            let layout = TreeSheetsLayout.layout(sheet: loaded)
            XCTAssertTrue(layout.w.isFinite && layout.w > 0 && layout.w < 10_000, "Invalid layout width for \(vector.label)")
            XCTAssertTrue(layout.h.isFinite && layout.h > 0 && layout.h < 10_000, "Invalid layout height for \(vector.label)")
        }
    }

    // MARK: - 6. Live `--agent` E2E Workbench Parity Test

    func testWave26WorkbenchE2EToggleCheckIsTSVFillRowsTagSetAndImageScale() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave26-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: tempDir)
        defer { session.terminateAndWait() }
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 6A. Inline-editing TOGGLECHECK shifts caret by +2 / 0 / -2 without exiting edit mode
        let initialNew = try session.command("NEW")
        let countBeforeImport = (initialNew["openCount"] as? Int) ?? 0
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "Plan",
            "caretStart": 1,
            "caretEnd": 4
        ])
        let afterBoxAdd = try session.command("TOGGLECHECK")
        XCTAssertEqual(afterBoxAdd["isEditing"] as? Bool, true)
        XCTAssertEqual(afterBoxAdd["cellText"] as? String, "☐ Plan")
        let caret1 = afterBoxAdd["editingCaret"] as? [String: Any]
        XCTAssertEqual(caret1?["start"] as? Int, 3)
        XCTAssertEqual(caret1?["end"] as? Int, 6)

        let afterTick = try session.command("TOGGLECHECK")
        XCTAssertEqual(afterTick["isEditing"] as? Bool, true)
        XCTAssertEqual(afterTick["cellText"] as? String, "☑ Plan")
        let caret2 = afterTick["editingCaret"] as? [String: Any]
        XCTAssertEqual(caret2?["start"] as? Int, 3)
        XCTAssertEqual(caret2?["end"] as? Int, 6)

        let afterUnbox = try session.command("TOGGLECHECK")
        XCTAssertEqual(afterUnbox["isEditing"] as? Bool, true)
        XCTAssertEqual(afterUnbox["cellText"] as? String, "Plan")
        let caret3 = afterUnbox["editingCaret"] as? [String: Any]
        XCTAssertEqual(caret3?["start"] as? Int, 1)
        XCTAssertEqual(caret3?["end"] as? Int, 4)

        // 6B. Pasting tab-indented multi-line outline via clipboard produces nested outline (NOT flat TSV)
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "\tTopic A\n\t\tSubtopic A1"
        ])
        _ = try session.command("PASTE")
        let topicState = try session.command("getState", args: ["path": "1"])
        XCTAssertEqual(topicState["cellText"] as? String, "Topic A")
        let subtopicState = try session.command("getState", args: ["path": "1.0"])
        XCTAssertEqual(subtopicState["cellText"] as? String, "Subtopic A1")

        // 6C. Importing 550-level deep indented text file (`IMPTXTI`) clamps cleanly to depth 500 without failing
        let deepTxtURL = tempDir.appendingPathComponent("deep-outline.txt")
        let deepOutline = (0..<550).map { String(repeating: "\t", count: $0) + "node\($0)" }.joined(separator: "\n")
        try deepOutline.write(to: deepTxtURL, atomically: true, encoding: .utf8)
        let afterImport = try session.command("openFile", args: ["path": deepTxtURL.path])
        XCTAssertEqual((afterImport["openCount"] as? Int) ?? 0, countBeforeImport + 1)
        let rootNodeState = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(rootNodeState["cellText"] as? String, "node0")

        // 6D. TAGADD + TAGSET resets formula type, clears rich runs, exits inline edit, and rejects thin selection with NoSel()
        _ = try session.command("NEW")
        _ = try session.command("setCellText", args: ["path": "0", "text": "Priority"])
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("TAGADD")
        _ = try session.command("setCellText", args: ["path": "1", "text": "=2+2"])
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("BOLD")
        _ = try session.command("setInlineEdit", args: ["path": "1", "text": "=2+2", "caretStart": 0, "caretEnd": 2])
        let afterTagSet = try session.command("TAGSET", args: ["index": 0])
        XCTAssertEqual(afterTagSet["isEditing"] as? Bool, false)
        XCTAssertEqual(afterTagSet["cellText"] as? String, "Priority")
        XCTAssertEqual(afterTagSet["cellType"] as? Int, 0)
        XCTAssertEqual((afterTagSet["cellRuns"] as? [[String: Any]])?.count, 0)

        // Thin selection TAGSET sets NoSel() status message
        _ = try session.command("selectCell", args: ["x": 0, "y": 0, "w": 0, "h": 1])
        let thinTagSet = try session.command("TAGSET")
        XCTAssertEqual(thinTagSet["statusMessage"] as? String, "This operation requires a selection.")

        // 6E. Pasting image with extreme scales via simulated pasteboard clamps cleanly in `makePicture`
        let pngBytes = try makePNG(width: 16, height: 16, seed: 3)
        _ = try session.command("selectCell", args: ["path": "2"])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGBase64": pngBytes.base64EncodedString(),
            "externalImageScale": 1e-9
        ])
        let afterTinyImg = try session.command("PASTE")
        XCTAssertEqual(afterTinyImg["cellImageScale"] as? Double ?? -1, TreeSheetsConstants.minImageScale, accuracy: 1e-12)

        _ = try session.command("selectCell", args: ["path": "3"])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGBase64": pngBytes.base64EncodedString(),
            "externalImageScale": 9999.0
        ])
        let afterHugeImg = try session.command("PASTE")
        XCTAssertEqual(afterHugeImg["cellImageScale"] as? Double ?? -1, TreeSheetsConstants.maxImageScale, accuracy: 1e-12)
    }
}
