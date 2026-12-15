import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 22 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Rich-text & hyperlink inline substring Copy/Cut/Paste (`CopyTextRange` `document.h:1128-1145`,
///    `Text::OverlayRuns` + `Text::Insert` `text.h:1330-1356`, `Cell::Paste` `cell.h:594-612`,
///    `PASTETEXT` stripping `document.h:4280`, `Text::FilterControls` `text.h:24-29` & `document.h:4234`).
/// 2. `DEFAULTJPEG` (`sys->defaultimageformat`) clipboard image encoding with Retina `scaleFactor`
///    and `.cts` `'J'` vs `'I'` round-trip (`document.h:4310-4333`).
/// 3. Atomic temp-file + rename exports & `EXPHTMLTE` companion images + `"Error writing image file!"`
///    failure reporting (`document.h:2174-2249`).
/// 4. `Cell::Paste` subgrid `relsize` adjustment clamped to `[-32 - bias, 8 + bias]` (`cell.h:625-629`)
///    and `CopyText()` TSV vs indented-text auto-selection (`document.h:1119-1126`).
final class Wave22UpstreamCppParityTests: XCTestCase {

    // MARK: - Helpers

    private static func makeDistinctPNG(width: Int = 4, height: Int = 4, r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        var data = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            data[i * 4 + 0] = r
            data[i * 4 + 1] = g
            data[i * 4 + 2] = b
            data[i * 4 + 3] = 255
        }
        let rgba = try RGBAPixelBuffer(width: width, height: height, data: data)
        return try TreeSheetsImageResampler.encode(rgba, format: .png)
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

        func commandExpectingError(_ name: String, args: [String: Any] = [:]) throws -> String {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            XCTAssertEqual(reply["ok"] as? Bool, false, "Expected agent command '\(name)' to fail")
            return (reply["error"] as? String) ?? ""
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
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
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
                throw NSError(domain: "Wave22Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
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
            usleep(40_000)
        }
        guard let sock = resolvedSockPath, let tok = resolvedToken else {
            proc.terminate()
            throw NSError(domain: "Wave22Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
    }

    // MARK: - 1. Unit Tests: CopyTextRange, OverlayRuns, FilterControls & Inline Rich Paste

    func testCopyTextRangeOverlayRunsAndFilterControlsWithCJKAndEmoji() throws {
        // Source text: "前缀😀Bold红🔗链接后缀"
        // Scalar indices:
        //  0: '前' (UTF-16: 0..1)
        //  1: '缀' (UTF-16: 1..2)
        //  2: '😀' (UTF-16: 2..4, surrogate pair!)
        //  3..7: "Bold" (UTF-16: 4..8)
        //  7: '红' (UTF-16: 8..9)
        //  8: '🔗' (UTF-16: 9..11, surrogate pair!)
        //  9..11: "链接" (UTF-16: 11..13)
        //  11..13: "后缀" (UTF-16: 13..15)
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        var src = Cell(text: "前缀😀Bold红🔗链接后缀")
        src.style = TextStyleFlags.italic.rawValue // cell-level italic base style
        src.background = 0xffe4b5
        src.color = 0x112233
        src.type = 6 // CT_FORMULA (must be cleared to CT_DATA=0 by CopyTextRange)
        src.note = "Original cell note"
        src.image = 0
        src.grid = try Grid(cols: 1, rows: 1)
        src.grid?.cells[0].text = "NestedSubgridChild"
        // Bold + Italic on "Bold" (scalars 3..<7), Red + Italic + Fixed on "红" (scalar 7..<8)
        TreeSheetsRichText.formatRange(&src, start: 3, end: 7) { run in
            run.style |= TextStyleFlags.bold.rawValue
        }
        TreeSheetsRichText.formatRange(&src, start: 7, end: 8) { run in
            run.style |= TextStyleFlags.fixed.rawValue
            run.color = 0xff2200
        }
        // External hyperlink on "🔗链接" (scalars 8..<11)
        TreeSheetsRichText.setLink(&src, start: 8, end: 11, target: "https://example.org/docs", internalLink: false)
        // Internal hyperlink on "前缀" (scalars 0..<2) - outside selected slice
        TreeSheetsRichText.setLink(&src, start: 0, end: 2, target: "TargetCell", internalLink: true)
        sheet.root.grid!.cells[0] = src

        // Target cell [1]: "A🚀B End" with bold on "A🚀" (scalars 0..<2)
        var dst = Cell(text: "A🚀B End")
        TreeSheetsRichText.formatRange(&dst, start: 0, end: 2) { run in
            run.style = TextStyleFlags.bold.rawValue
        }
        sheet.root.grid!.cells[1] = dst

        // Empty cell [2]
        let doc = SheetDocument(doc: sheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.begin(.start)

        // Collapsed caret must return nil (no-op)
        XCTAssertNil(doc.copyEditingTextRange())

        // Selecting plain trailing slice "后缀" (UTF-16 13..<15, scalars 11..<13):
        // no runs & no links inside slice -> returns text with richClipboard == nil (`document.h:1138`)
        doc.editing?.caret = Caret(start: 13, end: 15, backward: false)
        let plainSlice = try XCTUnwrap(doc.copyEditingTextRange())
        XCTAssertEqual(plainSlice.text, "后缀")
        XCTAssertNil(plainSlice.richClipboard)

        // Selecting "😀Bold红🔗链接" (UTF-16 2..<13, scalars 2..<11):
        doc.editing?.caret = Caret(start: 2, end: 13, backward: false)
        let richSlice = try XCTUnwrap(doc.copyEditingTextRange())
        XCTAssertEqual(richSlice.text, "😀Bold红🔗链接")
        let richClip = try XCTUnwrap(richSlice.richClipboard)
        XCTAssertEqual(richClip.sheet.root.grid?.widths, [0], "CopyTextRange must set colwidth = 0 (`document.h:1144`)")
        let clipCell = try XCTUnwrap(richClip.sheet.root.grid?.cells.first)
        XCTAssertEqual(clipCell.text, "😀Bold红🔗链接")
        XCTAssertEqual(clipCell.type, 0, "CopyTextRange must set CT_DATA (`document.h:1139`)")
        XCTAssertNil(clipCell.grid, "CopyTextRange must clear subgrid (`document.h:1141`)")
        XCTAssertEqual(clipCell.image, -1, "CopyTextRange must clear image (`document.h:1142`)")
        XCTAssertEqual(clipCell.note, "", "CopyTextRange must clear note (`document.h:1143`)")
        XCTAssertEqual(clipCell.style, TextStyleFlags.italic.rawValue, "Base cell style preserved for OverlayRuns gaps")
        XCTAssertTrue(TreeSheetsRichText.validRuns(clipCell))
        XCTAssertTrue(TreeSheetsRichText.validLinks(clipCell))
        // Rebased runs: "Bold" at 1..<5, "红" at 5..<6
        XCTAssertEqual(clipCell.runs.count, 2)
        XCTAssertEqual(clipCell.runs[0], TextRun(start: 1, length: 4, style: TextStyleFlags.italic.rawValue | TextStyleFlags.bold.rawValue, color: nil))
        XCTAssertEqual(clipCell.runs[1], TextRun(start: 5, length: 1, style: TextStyleFlags.italic.rawValue | TextStyleFlags.fixed.rawValue, color: 0xff2200))
        // Rebased link: "🔗链接" at 6..<9
        XCTAssertEqual(clipCell.links, [TextLink(start: 6, length: 3, internalLink: false, target: "https://example.org/docs")])
        doc.finish()

        // Paste rich slice into cell [1] ("A🚀B End") replacing "B" (UTF-16 3..<4, scalar 2..<3):
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        doc.begin(.start)
        doc.editing?.caret = Caret(start: 3, end: 4, backward: false)
        XCTAssertTrue(doc.pasteRichTextInEditor(from: clipCell))

        let pastedCell = try XCTUnwrap(doc.doc.cell(at: [1]))
        XCTAssertEqual(pastedCell.text, "A🚀😀Bold红🔗链接 End")
        XCTAssertEqual(pastedCell.style, 0, "Non-empty target cell keeps its own base style (`cell.h:601`)")
        XCTAssertEqual(pastedCell.background, 0xffffff, "Non-empty target cell keeps its own background (`cell.h:601`)")
        XCTAssertTrue(TreeSheetsRichText.validRuns(pastedCell))
        XCTAssertTrue(TreeSheetsRichText.validLinks(pastedCell))

        // Caret moved right after inserted slice: UTF-16 3 + "😀Bold红🔗链接".utf16.count (11) = 14
        XCTAssertEqual(doc.editing?.caret.start, 14)
        XCTAssertEqual(doc.editing?.caret.end, 14)

        // Verify exact shifted runs (including cell-level italic on uncovered segments "😀" and "🔗链接"!):
        //  0..<2: "A🚀" -> bold
        //  2..<3: "😀" -> italic (from src.style!)
        //  3..<7: "Bold" -> bold|italic
        //  7..<8: "红" -> italic|fixed, color 0xff2200
        //  8..<11: "🔗链接" -> italic (from src.style!)
        //  11..<15: " End" -> plain (0, nil) -> dropped by normalizeRuns
        XCTAssertEqual(pastedCell.runs, [
            TextRun(start: 0, length: 2, style: TextStyleFlags.bold.rawValue, color: nil),
            TextRun(start: 2, length: 1, style: TextStyleFlags.italic.rawValue, color: nil),
            TextRun(start: 3, length: 4, style: TextStyleFlags.italic.rawValue | TextStyleFlags.bold.rawValue, color: nil),
            TextRun(start: 7, length: 1, style: TextStyleFlags.italic.rawValue | TextStyleFlags.fixed.rawValue, color: 0xff2200),
            TextRun(start: 8, length: 3, style: TextStyleFlags.italic.rawValue, color: nil)
        ])
        XCTAssertEqual(pastedCell.links, [
            TextLink(start: 8, length: 3, internalLink: false, target: "https://example.org/docs")
        ])

        // Undo restores pre-paste text, runs, links, and caret
        doc.undo()
        let undoneCell = try XCTUnwrap(doc.doc.cell(at: [1]))
        XCTAssertEqual(undoneCell.text, "A🚀B End")
        XCTAssertEqual(undoneCell.runs, [TextRun(start: 0, length: 2, style: TextStyleFlags.bold.rawValue, color: nil)])
        XCTAssertEqual(undoneCell.links, [])

        // Paste into EMPTY cell [2] while inline-editing copies base cell style/colors (`cell.h:601-606`)
        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        doc.begin(.start)
        XCTAssertTrue(doc.pasteRichTextInEditor(from: clipCell))
        let emptyTarget = try XCTUnwrap(doc.doc.cell(at: [2]))
        XCTAssertEqual(emptyTarget.text, "😀Bold红🔗链接")
        XCTAssertEqual(emptyTarget.style, TextStyleFlags.italic.rawValue)
        XCTAssertEqual(emptyTarget.background, 0xffe4b5)
        XCTAssertEqual(emptyTarget.color, 0x112233)
        XCTAssertEqual(emptyTarget.runs, clipCell.runs)
        XCTAssertEqual(emptyTarget.links, clipCell.links)

        // Coalescing check: pasting a bold segment adjacent to an existing bold run merges into one run
        var coalesced = Cell(text: "Hello World")
        TreeSheetsRichText.formatRange(&coalesced, start: 0, end: 5) { $0.style = TextStyleFlags.bold.rawValue }
        var boldInsert = Cell(text: "Bold")
        TreeSheetsRichText.formatRange(&boldInsert, start: 0, end: 4) { $0.style = TextStyleFlags.bold.rawValue }
        TreeSheetsRichText.replaceText(&coalesced, start: 5, length: 0, inserted: boldInsert.text, typing: true)
        TreeSheetsRichText.overlayRuns(&coalesced, at: 5, source: boldInsert)
        XCTAssertEqual(coalesced.text, "HelloBold World")
        XCTAssertEqual(coalesced.runs, [TextRun(start: 0, length: 9, style: TextStyleFlags.bold.rawValue, color: nil)])

        // Text::FilterControls 1-for-1 offset preservation (`upstream/src/text.h:24-29`)
        let rawControls = "A\r\nB\tC\0D\u{0007}E"
        let filtered = TreeSheetsRichText.filterControls(rawControls)
        XCTAssertEqual(filtered.unicodeScalars.count, rawControls.unicodeScalars.count)
        XCTAssertEqual(filtered, "A  B C D E")
    }

    // MARK: - 2. Unit Tests: Cell::Paste Subgrid RelSize Adjustment & CopyText TSV vs Indented-Text

    func testCellPasteSubgridRelSizeAdjustmentAndClamping() throws {
        var sheet = Sheet.makeEmpty(cols: 4, rows: 1)

        // Cell [0]: heading + nested 2-level subgrid, source.size = -4, child = -2, grandchild = 0
        var src = Cell(text: "Section")
        src.size = -4
        var sub = try Grid(cols: 1, rows: 1)
        sub.cells[0].text = "Child"
        sub.cells[0].size = -2
        var grand = try Grid(cols: 1, rows: 1)
        grand.cells[0].text = "Grandchild"
        grand.cells[0].size = 0
        sub.cells[0].grid = grand
        src.grid = sub
        sheet.root.grid!.cells[0] = src

        // Target [1]: size = +2 -> offset = 2 - (-4) = +6 -> child = +4, grandchild = +6
        sheet.root.grid!.cells[1].size = 2

        // Target [2]: extreme positive clamp test (target.size = +6, source.size = -20 -> offset = +26; at bias=0 maxRelsize = 8)
        sheet.root.grid!.cells[2].size = 6

        // Target [3]: extreme negative clamp test (target.size = -30, source.size = +6 -> offset = -36; at bias=0 minRelsize = -32)
        sheet.root.grid!.cells[3].size = -30

        let doc = SheetDocument(doc: sheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let clipNormal = try doc.copySelection()

        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        try doc.pasteSheet(clipNormal.sheet)
        XCTAssertEqual(doc.doc.cell(at: [1])?.size, 2)
        XCTAssertEqual(doc.doc.cell(at: [1, 0])?.size, 4, "Child relsize shifted by target - source (+6)")
        XCTAssertEqual(doc.doc.cell(at: [1, 0, 0])?.size, 6, "Grandchild relsize shifted recursively by +6")

        // Positive clamp at bias = 0 -> maxRelsize = 8
        var extremeSmallSrc = src
        extremeSmallSrc.size = -20
        extremeSmallSrc.grid?.cells[0].size = 0
        var clipPosClamp = Sheet.makeEmpty(cols: 1, rows: 1)
        clipPosClamp.root.grid?.cells[0] = extremeSmallSrc
        doc.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        try doc.pasteSheet(clipPosClamp)
        XCTAssertEqual(doc.doc.cell(at: [2, 0])?.size, 8, "Positive relsize clamped to 8 + pathscalebias (`text.h:281`)")

        // Negative clamp at bias = 0 -> minRelsize = -32
        var extremeBigSrc = src
        extremeBigSrc.size = 6
        extremeBigSrc.grid?.cells[0].size = -10
        var clipNegClamp = Sheet.makeEmpty(cols: 1, rows: 1)
        clipNegClamp.root.grid?.cells[0] = extremeBigSrc
        doc.choose(GridSelection(grid: [], x: 3, y: 0, w: 1, h: 1))
        try doc.pasteSheet(clipNegClamp)
        XCTAssertEqual(doc.doc.cell(at: [3, 0])?.size, -32, "Negative relsize clamped to -32 - pathscalebias (`text.h:282`)")
    }

    func testCopyTextTSVVsIndentedTextAutoSelection() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid!.cells[0].text = "A1"
        sheet.root.grid!.cells[1].text = "B1"
        sheet.root.grid!.cells[2].text = "\"Quoted\""
        sheet.root.grid!.cells[3].text = "D2"

        let doc = SheetDocument(doc: sheet)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))

        // 1. No subgrids -> TSV (`A_EXPTSV`), quoting cells starting with `"` (`cell.h:357-359`)
        let tsvClip = try doc.copySelection()
        XCTAssertEqual(tsvClip.text, "A1\tB1\n\"\"\"Quoted\"\"\"\tD2\n")

        // 2. Add a subgrid to cell [1] -> indented text (`A_EXPTEXT`) when flatCopy == false
        var sub = try Grid(cols: 1, rows: 2)
        sub.cells[0].text = "Child1"
        sub.cells[1].text = "Child2"
        doc.doc.root.grid!.cells[1].grid = sub

        let indentedClip = try doc.copySelection()
        XCTAssertTrue(indentedClip.text.contains("B1\n  Child1\n  Child2\n"), "Selection with subgrid must use indented text (`document.h:1121-1125`)")
        XCTAssertFalse(indentedClip.text.contains("A1\tB1"))

        // 3. Same selection with flatCopy (`flatHidden != nil`) -> TSV (`A_EXPTSV`), omitting subgrids!
        let flatClip = try doc.copySelection(flatHidden: { _, _ in false })
        XCTAssertEqual(flatClip.text, "A1\tB1\n\"\"\"Quoted\"\"\"\tD2\n", "flatCopy must force TSV and omit subgrid children")
    }

    // MARK: - 3. E2E Headless Workbench Tests: Rich Inline Copy/Cut/Paste, DEFAULTJPEG, Atomic Exports & CopyText

    func testWave22EndToEndRichClipboardDefaultJPEGAtomicExportAndCopyText() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave22Parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let userDataDir = tmpDir.appendingPathComponent("userdata", isDirectory: true)
        let seedCTS = tmpDir.appendingPathComponent("wave22-seed.cts")

        // Build seed sheet with rich cell [0] (CJK + Emoji + bold/red runs + hyperlink + italic base + note + subgrid)
        var seed = Sheet.makeEmpty(cols: 2, rows: 3)
        var richSrc = Cell(text: "前😀BoldRedLink后")
        richSrc.style = TextStyleFlags.italic.rawValue
        richSrc.note = "KeepOutOfRangeCopy"
        var sub = try Grid(cols: 1, rows: 1)
        sub.cells[0].text = "SubChild"
        richSrc.grid = sub
        // Scalar layout:
        //  0:'前', 1:'😀', 2..9:"BoldRed", 9..13:"Link", 13:'后'
        // UTF-16 layout:
        //  0:'前', 1..3:'😀', 3..10:"BoldRed", 10..14:"Link", 14:'后'
        TreeSheetsRichText.formatRange(&richSrc, start: 2, end: 9) { run in
            run.style |= TextStyleFlags.bold.rawValue
            run.color = 0xdd1122
        }
        TreeSheetsRichText.setLink(&richSrc, start: 9, end: 13, target: "https://treesheets.org", internalLink: false)
        seed.root.grid!.cells[0] = richSrc
        seed.root.grid!.cells[1].text = "Start  End"
        seed.root.grid!.cells[2].text = "CutDest:"
        seed.root.grid!.cells[3].text = "PlainDest:"
        try TreeSheetsCTS.writeCTS(seed).write(to: seedCTS)

        let session = try launchSession(userDataDir: userDataDir, extraArgs: [seedCTS.path])
        defer { session.terminateAndWait() }

        _ = try session.command("configurePasteboard", args: ["mode": "simulated", "behavior": "normal"])

        // --- 3A. Inline Rich Substring COPY -> Inline PASTE preserves runs, colors, base style & links ---
        // Select "😀BoldRedLink" (UTF-16 1..<14) in cell [0]
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "前😀BoldRedLink后",
            "caretStart": 1,
            "caretEnd": 14
        ])
        let afterRichCopy = try session.command("COPY")
        XCTAssertEqual(afterRichCopy["pasteboardText"] as? String, "😀BoldRedLink")

        // Switch to inline edit on cell [1] ("Start  End", caret at 6) and PASTE
        _ = try session.command("setInlineEdit", args: [
            "path": "1",
            "text": "Start  End",
            "caretStart": 6,
            "caretEnd": 6
        ])
        _ = try session.command("PASTE")
        let dest1 = try session.command("getState", args: ["path": "1"])
        XCTAssertEqual(dest1["cellText"] as? String, "Start 😀BoldRedLink End")
        XCTAssertEqual(dest1["note"] as? String, "", "Range copy must not carry source cell note")
        let dest1Runs = try XCTUnwrap(dest1["cellRuns"] as? [[String: Any]])
        // Scalar offsets in "Start 😀BoldRedLink End":
        //  0..6: "Start " (plain)
        //  6..7: "😀" (italic from src.style)
        //  7..14: "BoldRed" (italic|bold, color 0xdd1122)
        //  14..18: "Link" (italic from src.style)
        //  18..22: " End" (plain)
        XCTAssertEqual(dest1Runs.count, 3)
        XCTAssertEqual(dest1Runs[0]["start"] as? Int, 6)
        XCTAssertEqual(dest1Runs[0]["length"] as? Int, 1)
        XCTAssertEqual(dest1Runs[0]["style"] as? Int, Int(TextStyleFlags.italic.rawValue))
        XCTAssertEqual(dest1Runs[1]["start"] as? Int, 7)
        XCTAssertEqual(dest1Runs[1]["length"] as? Int, 7)
        XCTAssertEqual(dest1Runs[1]["style"] as? Int, Int(TextStyleFlags.italic.rawValue | TextStyleFlags.bold.rawValue))
        XCTAssertEqual(dest1Runs[1]["color"] as? Int, 0xdd1122)
        XCTAssertEqual(dest1Runs[2]["start"] as? Int, 14)
        XCTAssertEqual(dest1Runs[2]["length"] as? Int, 4)
        XCTAssertEqual(dest1Runs[2]["style"] as? Int, Int(TextStyleFlags.italic.rawValue))

        let dest1Links = try XCTUnwrap(dest1["cellLinks"] as? [[String: Any]])
        XCTAssertEqual(dest1Links.count, 1)
        XCTAssertEqual(dest1Links[0]["start"] as? Int, 14)
        XCTAssertEqual(dest1Links[0]["length"] as? Int, 4)
        XCTAssertEqual(dest1Links[0]["target"] as? String, "https://treesheets.org")

        // --- 3B. Inline Rich Substring CUT -> Inline PASTE & PASTETEXT stripping ---
        // Cut "BoldRed" (UTF-16 3..<10) from cell [0]
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "前😀BoldRedLink后",
            "caretStart": 3,
            "caretEnd": 10
        ])
        let afterRichCut = try session.command("CUT")
        XCTAssertEqual(afterRichCut["pasteboardText"] as? String, "BoldRed")
        XCTAssertEqual(afterRichCut["editingText"] as? String, "前😀Link后")

        // PASTE into inline editor of cell [2] ("CutDest:", caret at 8) -> retains bold+italic+red!
        _ = try session.command("setInlineEdit", args: [
            "path": "2",
            "text": "CutDest:",
            "caretStart": 8,
            "caretEnd": 8
        ])
        _ = try session.command("PASTE")
        let dest2 = try session.command("getState", args: ["path": "2"])
        XCTAssertEqual(dest2["cellText"] as? String, "CutDest:BoldRed")
        let dest2Runs = try XCTUnwrap(dest2["cellRuns"] as? [[String: Any]])
        XCTAssertEqual(dest2Runs.count, 1)
        XCTAssertEqual(dest2Runs[0]["start"] as? Int, 8)
        XCTAssertEqual(dest2Runs[0]["length"] as? Int, 7)
        XCTAssertEqual(dest2Runs[0]["color"] as? Int, 0xdd1122)

        // PASTETEXT into inline editor of cell [3] ("PlainDest:", caret at 10) -> strips rich runs & links!
        _ = try session.command("setInlineEdit", args: [
            "path": "3",
            "text": "PlainDest:",
            "caretStart": 10,
            "caretEnd": 10
        ])
        _ = try session.command("PASTETEXT")
        let dest3 = try session.command("getState", args: ["path": "3"])
        XCTAssertEqual(dest3["cellText"] as? String, "PlainDest:BoldRed")
        XCTAssertEqual((dest3["cellRuns"] as? [[String: Any]])?.count, 0, "PASTETEXT while editing MUST strip rich runs")
        XCTAssertEqual((dest3["cellLinks"] as? [[String: Any]])?.count, 0, "PASTETEXT while editing MUST strip hyperlinks")

        // FilterControls 1-for-1 in inline editor paste
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "X\r\nY\tZ\0\u{0007}W"
        ])
        _ = try session.command("setInlineEdit", args: [
            "path": "3",
            "text": ">>",
            "caretStart": 2,
            "caretEnd": 2
        ])
        _ = try session.command("PASTE")
        let dest3Filtered = try session.command("getState", args: ["path": "3"])
        XCTAssertEqual(dest3Filtered["cellText"] as? String, ">>X  Y Z  W", "Control chars < 0x20 must map 1-for-1 to spaces")

        // --- 3C. DEFAULTJPEG clipboard bitmap encoding + Retina 2x scale + .cts round-trip ---
        let pngData = try Self.makeDistinctPNG(width: 16, height: 12, r: 40, g: 120, b: 220)
        let pngB64 = pngData.base64EncodedString()

        // Exit inline edit
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 2, "w": 1, "h": 1])
        _ = try session.command("setPreference", args: ["id": "DEFAULTJPEG", "value": false])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGBase64": pngB64,
            "externalImageScale": 2.0
        ])
        _ = try session.command("PASTE")
        let cell4PNG = try session.command("getState", args: ["path": "4"])
        XCTAssertEqual(cell4PNG["cellImageFormat"] as? String, "I", "DEFAULTJPEG == false must store PNG ('I')")
        XCTAssertEqual((cell4PNG["cellImageScale"] as? Double) ?? 0, 2.0, accuracy: 0.01)

        // Toggle DEFAULTJPEG == true -> pasted PNG bitmap encoded as JPEG ('J') with Retina scale 2.0!
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 2, "w": 1, "h": 1])
        _ = try session.command("setPreference", args: ["id": "DEFAULTJPEG", "value": true])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGBase64": pngB64,
            "externalImageScale": 2.0
        ])
        _ = try session.command("PASTE")
        let cell5JPEG = try session.command("getState", args: ["path": "5"])
        XCTAssertEqual(cell5JPEG["cellImageFormat"] as? String, "J", "DEFAULTJPEG == true must store JPEG ('J')")
        XCTAssertEqual((cell5JPEG["cellImageScale"] as? Double) ?? 0, 2.0, accuracy: 0.01)
        let jpegFileName = try XCTUnwrap(cell5JPEG["cellImageName"] as? String)
        XCTAssertTrue(jpegFileName.hasSuffix(".jpg"))

        // Save .cts and verify round-trip preserves both 'I' PNG and 'J' JPEG with scale == 2.0
        _ = try session.command("SAVE")
        let reloaded = try TreeSheetsCTS.readCTS(Data(contentsOf: seedCTS))
        let reloadedPNGIdx = try XCTUnwrap(reloaded.cell(at: [4])?.image)
        let reloadedJPEGIdx = try XCTUnwrap(reloaded.cell(at: [5])?.image)
        XCTAssertEqual(reloaded.images[reloadedPNGIdx].format, .png)
        XCTAssertEqual(reloaded.images[reloadedPNGIdx].scale, 2.0, accuracy: 0.01)
        XCTAssertEqual(reloaded.images[reloadedJPEGIdx].format, .jpeg)
        XCTAssertEqual(reloaded.images[reloadedJPEGIdx].scale, 2.0, accuracy: 0.01)
        XCTAssertEqual(reloaded.images[reloadedJPEGIdx].bytes.prefix(2), Data([0xff, 0xd8]), "Stored JPEG bytes must begin with SOI marker")

        // --- 3D. Atomic Export Failure Safety & EXPHTMLTE Companion Images + Error Reporting ---
        let exportDir = tmpDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        // 1. Successful EXPHTMLTE writes HTML + both PNG and JPEG companion image files
        let htmlOut = exportDir.appendingPathComponent("sheet.html")
        _ = try session.command("exportFile", args: ["format": "EXPHTMLTE", "path": htmlOut.path])
        XCTAssertTrue(FileManager.default.fileExists(atPath: htmlOut.path))
        let pngFileName = try XCTUnwrap(cell4PNG["cellImageName"] as? String)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent(pngFileName).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: exportDir.appendingPathComponent(jpegFileName).path))
        // Verify zero stray temp files left in exportDir
        let exportedEntries = try FileManager.default.contentsOfDirectory(atPath: exportDir.path)
        XCTAssertFalse(exportedEntries.contains(where: { $0.hasSuffix(".tmp") }), "Atomic export must not leave stray temp files")

        // 2. Blocking companion image path with a directory causes EXPHTMLTE to report "Error writing image file!"
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let blockedExportDir = tmpDir.appendingPathComponent("blocked-img-export", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedExportDir, withIntermediateDirectories: true)
        let blockingImageDir = blockedExportDir.appendingPathComponent(jpegFileName, isDirectory: true)
        try FileManager.default.createDirectory(at: blockingImageDir, withIntermediateDirectories: true)
        let blockedHTML = blockedExportDir.appendingPathComponent("blocked.html")
        let imgErr = try session.commandExpectingError("exportFile", args: ["format": "EXPHTMLTE", "path": blockedHTML.path])
        XCTAssertTrue(imgErr.contains("Error writing image file!"), "EXPHTMLTE image write failure must report 'Error writing image file!' (got: \(imgErr))")
        let blockedEntries = try FileManager.default.contentsOfDirectory(atPath: blockedExportDir.path)
        XCTAssertFalse(blockedEntries.contains(where: { $0.hasSuffix(".tmp") }), "Failed companion image export must clean up temp files")

        // 3. Atomic export failure into read-only directory preserves pre-existing sentinel files untouched with zero stray temp files
        let roDir = tmpDir.appendingPathComponent("readonly-export", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        let sentinelText = "SENTINEL-DO-NOT-CORRUPT"
        let sentinelXML = roDir.appendingPathComponent("keep.xml")
        let sentinelJSON = roDir.appendingPathComponent("keep.json")
        try Data(sentinelText.utf8).write(to: sentinelXML)
        try Data(sentinelText.utf8).write(to: sentinelJSON)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

        _ = try session.commandExpectingError("exportFile", args: ["format": "EXPXML", "path": sentinelXML.path])
        _ = try session.commandExpectingError("exportFile", args: ["format": "EXPJSON", "path": sentinelJSON.path])
        XCTAssertEqual(try String(contentsOf: sentinelXML, encoding: .utf8), sentinelText, "Atomic export failure must leave existing XML file intact")
        XCTAssertEqual(try String(contentsOf: sentinelJSON, encoding: .utf8), sentinelText, "Atomic export failure must leave existing JSON file intact")
        let roEntries = try FileManager.default.contentsOfDirectory(atPath: roDir.path)
        XCTAssertEqual(Set(roEntries), Set(["keep.xml", "keep.json"]), "Failed atomic export must leave zero stray temp files")

        // --- 3E. CopyText() TSV vs Indented-Text + FLATCOPY toggle E2E ---
        // Row 1 ([2], [3]) has NO subgrids -> COPY writes TSV
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 2, "h": 1])
        let row1Copy = try session.command("COPY")
        XCTAssertEqual(row1Copy["pasteboardText"] as? String, "CutDest:BoldRed\t>>X  Y Z  W\n")

        // Row 0 ([0], [1]) includes cell [0] which HAS a subgrid ("SubChild") -> COPY writes indented text
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let row0Indented = try session.command("COPY")
        let row0Text = try XCTUnwrap(row0Indented["pasteboardText"] as? String)
        XCTAssertTrue(row0Text.contains("  SubChild\n"), "Selection with subgrid must copy as indented text (got: \(row0Text))")

        // Enable FLATCOPY -> same selection with subgrid now copies as TSV!
        _ = try session.command("setPreference", args: ["id": "FLATCOPY", "value": true])
        let row0Flat = try session.command("COPY")
        let row0FlatText = try XCTUnwrap(row0Flat["pasteboardText"] as? String)
        XCTAssertTrue(row0FlatText.contains("\tStart 😀BoldRedLink End\n"), "FLATCOPY must switch CopyText to TSV")
        XCTAssertFalse(row0FlatText.contains("SubChild"))
    }
}
