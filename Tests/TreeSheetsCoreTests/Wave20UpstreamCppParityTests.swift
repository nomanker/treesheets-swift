import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 20 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// - Auto-Export companion files & unused image compaction on Save (`upstream/src/document.h:306-386, 425-439, 2096-2099`, `system.h:286-292, 925-938`)
/// - `textruns.h` rich-text runs, hyperlink spans & UTF-16/Unicode scalar alignment (`upstream/src/textruns.h:35-318`, `text.h:426-477, 1347-1356`, `document.h:4685-4701`)
/// - Font size bounds/default, tab cycling across split panes, script list lifecycle, & `ENTERGRIDN` validation (`upstream/src/main.cpp:26-51`, `document.h:2707-2749, 2789-2790, 3311-3336`, `tsframe.h:1736-1755, 2244-2249, 2475-2485`, `wxtools.h:288-333`)
final class Wave20UpstreamCppParityTests: XCTestCase {

    // MARK: - Synthetic Valid PNG Helper

    /// Minimal valid 1x1 RGB PNG with customizable RGB byte so each generated Picture has a distinct content hash.
    private static func makeDistinctPNG(r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        let rgba = try RGBAPixelBuffer(width: 2, height: 2, data: [
            r, g, b, 255, r, g, b, 255,
            r, g, b, 255, r, g, b, 255
        ])
        return try TreeSheetsImageResampler.encode(rgba, format: .png)
    }

    // MARK: - 1. Unused Image Compaction & CTS Image Table GC (`document.h:307-318, 2096-2099`, `system.h:925-938`)

    func testUnusedImageCompactionOnSaveAndInMemoryUndoPreservation() throws {
        let pngA = try Self.makeDistinctPNG(r: 255, g: 0, b: 0)
        let pngB = try Self.makeDistinctPNG(r: 0, g: 255, b: 0)
        let pngC = try Self.makeDistinctPNG(r: 0, g: 0, b: 255)

        let picA = Picture(format: .png, scale: 1.0, bytes: pngA)
        let picB = Picture(format: .png, scale: 1.0, bytes: pngB)
        let picC = Picture(format: .png, scale: 1.0, bytes: pngC)

        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.putPicture(picA)
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.putPicture(picB)
        d.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        d.putPicture(picC)

        XCTAssertEqual(d.doc.images.count, 3)
        XCTAssertEqual(d.doc.cell(at: [0])?.image, 0)
        XCTAssertEqual(d.doc.cell(at: [1])?.image, 1)
        XCTAssertEqual(d.doc.cell(at: [2])?.image, 2)

        // Remove middle image via `IMAGER` (`document.h:3720`, `EditCommands.swift:934`)
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        var opts = EditCommandOptions()
        try TreeSheetsEditCommands.execute("IMAGER", on: d, options: &opts)
        XCTAssertEqual(d.doc.cell(at: [1])?.image, -1)

        // Delete third cell via `eraseCells` (shrinks 3x1 grid -> 2x1, removing image C's cell)
        d.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        d.eraseCells()
        XCTAssertEqual(d.doc.root.grid?.cols, 2)
        XCTAssertNil(d.doc.cell(at: [2]))

        // Save to `.cts` (`document.h:307-318`): unreferenced images B and C must be compacted out on disk
        let ctsData = try TreeSheetsCTS.writeCTS(d.sheetForSave())
        let reloaded = try TreeSheetsCTS.readCTS(ctsData)
        XCTAssertEqual(reloaded.images.count, 1, "Saved .cts must compact out unreferenced images (`document.h:309-318`)")
        XCTAssertEqual(reloaded.images[0].bytes, pngA)
        XCTAssertEqual(reloaded.cell(at: [0])?.image, 0)
        XCTAssertEqual(reloaded.cell(at: [1])?.image, -1)
        XCTAssertEqual(reloaded.root.grid?.cols, 2)

        // Compact live in-memory image table (`system.h:925-938`) without dirtying or breaking undo snapshots!
        let revBefore = d.revision
        let dirtyBefore = d.dirty
        let removedCount = d.compactUnusedImages()
        XCTAssertEqual(removedCount, 2)
        XCTAssertEqual(d.doc.images.count, 1)
        XCTAssertEqual(d.doc.images[0].bytes, pngA)
        XCTAssertEqual(d.revision, revBefore, "Image table compaction must not bump revision")
        XCTAssertEqual(d.dirty, dirtyBefore, "Image table compaction must not alter dirty state")
        XCTAssertEqual(d.lastInsertedPicture?.bytes, pngC, "lastInsertedPicture must survive GC (`system.h:936`)")

        // Undo MUST cleanly restore both deleted images (`system.h:932` undo snapshot preservation)!
        d.undo() // restores cell [2] image C
        let imgIdxC = try XCTUnwrap(d.doc.cell(at: [2])?.image)
        XCTAssertGreaterThanOrEqual(imgIdxC, 0)
        XCTAssertEqual(d.doc.images[imgIdxC].bytes, pngC, "Undo after compaction must restore deleted cell image C")

        d.undo() // restores cell [1] image B (removed by IMAGER)
        let imgIdxB = try XCTUnwrap(d.doc.cell(at: [1])?.image)
        XCTAssertGreaterThanOrEqual(imgIdxB, 0)
        XCTAssertEqual(d.doc.images[imgIdxB].bytes, pngB, "Undo after compaction must restore IMAGER image B")

        // Dangling out-of-range image index must be sanitized cleanly in both `writeCTS` and `compactUnusedImages`
        var danglingSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        danglingSheet.root.modifyCell(at: [0]) { $0.image = 99 }
        let danglingCTS = try TreeSheetsCTS.writeCTS(danglingSheet)
        let decodedDangling = try TreeSheetsCTS.readCTS(danglingCTS)
        XCTAssertEqual(decodedDangling.images.count, 0)
        XCTAssertEqual(decodedDangling.cell(at: [0])?.image, -1)
    }

    // MARK: - 2. `textruns.h` Rich-Text Runs, Hyperlinks & UTF-16/Unicode Scalar Alignment

    func testTextRunsCoalescingSplittingBoundariesAndStyleTogglesParity() {
        // 2a. Run splitting, coalescing adjacent identical runs, and dropping base-style runs (`textruns.h:81-94, 149-197`)
        var cell = Cell(text: "Hello World!")
        TreeSheetsRichText.formatRange(&cell, start: 0, end: 5) { $0.style |= TextStyleFlags.bold.rawValue }
        TreeSheetsRichText.formatRange(&cell, start: 5, end: 11) { $0.style |= TextStyleFlags.bold.rawValue }
        XCTAssertTrue(TreeSheetsRichText.validRuns(cell))
        XCTAssertEqual(cell.runs, [TextRun(start: 0, length: 11, style: TextStyleFlags.bold.rawValue, color: nil)],
                       "Adjacent identical runs must coalesce (`textruns.h:87-88`)")

        // Partial-range toggle off in the middle splits cleanly into two runs (`textruns.h:172-191`)
        TreeSheetsRichText.setStyle(&cell, flag: .bold, on: false, range: (3, 8))
        XCTAssertTrue(TreeSheetsRichText.validRuns(cell))
        XCTAssertEqual(cell.runs, [
            TextRun(start: 0, length: 3, style: TextStyleFlags.bold.rawValue, color: nil),
            TextRun(start: 8, length: 3, style: TextStyleFlags.bold.rawValue, color: nil)
        ])

        // Deleting the gap [3, 8) brings the two identical runs together and coalesces them (`textruns.h:119-129`)
        TreeSheetsRichText.replaceText(&cell, start: 3, length: 5, inserted: "", typing: false)
        XCTAssertEqual(cell.text, "Helrld!")
        XCTAssertTrue(TreeSheetsRichText.validRuns(cell))
        XCTAssertEqual(cell.runs, [TextRun(start: 0, length: 6, style: TextStyleFlags.bold.rawValue, color: nil)],
                       "Removing gap between identical runs must coalesce them (`textruns.h:128`)")

        // 2b. Inserting at run boundaries (`textruns.h:107-116`):
        // pos == 0 when run starts at 0 extends run; pos == run.end() extends run; pos == run.start (> 0) shifts run right.
        var boundary = Cell(text: "aBCd")
        TreeSheetsRichText.setStyle(&boundary, flag: .italic, on: true, range: (1, 3))
        // Insert at start == 1 (right before italic "BC"): takes style of char BEFORE (plain 'a') -> italic shifts to [2, 4)
        TreeSheetsRichText.replaceText(&boundary, start: 1, length: 0, inserted: "X", typing: true)
        XCTAssertEqual(boundary.text, "aXBCd")
        XCTAssertEqual(boundary.runs, [TextRun(start: 2, length: 2, style: TextStyleFlags.italic.rawValue, color: nil)])
        // Insert at end == 4 (right after italic "BC"): extends preceding italic run -> [2, 5)
        TreeSheetsRichText.replaceText(&boundary, start: 4, length: 0, inserted: "Y", typing: true)
        XCTAssertEqual(boundary.text, "aXBCYd")
        XCTAssertEqual(boundary.runs, [TextRun(start: 2, length: 3, style: TextStyleFlags.italic.rawValue, color: nil)])

        // Insert at pos == 0 when run starts at 0 extends the run (`textruns.h:110`)
        var leadingRun = Cell(text: "AB")
        TreeSheetsRichText.setStyle(&leadingRun, flag: .underline, on: true, range: (0, 1))
        TreeSheetsRichText.replaceText(&leadingRun, start: 0, length: 0, inserted: "Z", typing: true)
        XCTAssertEqual(leadingRun.text, "ZAB")
        XCTAssertEqual(leadingRun.runs, [TextRun(start: 0, length: 2, style: TextStyleFlags.underline.rawValue, color: nil)])

        // 2c. Find & Replace (`typing: false`) inherits style of first replaced character (`textruns.h:133-144`)
        var rep = Cell(text: "aBCd")
        TreeSheetsRichText.setStyle(&rep, flag: .strikethrough, on: true, range: (1, 2)) // 'B'
        TreeSheetsRichText.setStyle(&rep, flag: .fixed, on: true, range: (2, 3))         // 'C'
        TreeSheetsRichText.replaceText(&rep, start: 1, length: 2, inserted: "WXYZ", typing: false)
        XCTAssertEqual(rep.text, "aWXYZd")
        XCTAssertTrue(TreeSheetsRichText.validRuns(rep))
        XCTAssertEqual(rep.runs, [TextRun(start: 1, length: 4, style: TextStyleFlags.strikethrough.rawValue, color: nil)],
                       "Replace must give replacement the style of the first replaced character (`textruns.h:131-144`)")

        // 2d. `hasStyle` / `formatRange` / `setStyle` handle out-of-bounds, empty, and color-masked runs cleanly (`text.h:426-471`)
        var styled = Cell(text: "abc")
        TreeSheetsRichText.formatRange(&styled, start: 0, end: 3) {
            $0.style = TextStyleFlags.bold.rawValue | TextStyleFlags.fixed.rawValue
            $0.color = 0xff123456 // high alpha byte must be masked to 24-bit RGB (`text.h:468`)
        }
        XCTAssertEqual(styled.runs.first?.color, 0x123456)
        XCTAssertTrue(TreeSheetsRichText.hasStyle(styled, flag: .bold, range: (-5, 50)),
                      "Out-of-bounds range in hasStyle must clamp to text bounds")
        XCTAssertTrue(TreeSheetsRichText.hasStyle(styled, flag: .bold, range: (2, 2)),
                      "Empty range [2, 2) vacuously satisfies hasStyle (`text.h:426-432`)")
        let editedBefore = styled.edited
        TreeSheetsRichText.setStyle(&styled, flag: .italic, on: true, range: (2, 2))
        XCTAssertEqual(styled.edited, editedBefore, "Empty-range setStyle must be a clean no-op (`text.h:446`)")
        XCTAssertFalse(TreeSheetsRichText.hasStyle(styled, flag: .italic, range: (0, 3)))
    }

    func testHyperlinkBoundariesOverlapsSetLinkAtCaretAndCJKEmojiUTF16Alignment() throws {
        // 2e. Link insertion boundaries: typing inside a link extends it, typing at start or end does NOT (`textruns.h:246-255`)
        var linkCell = Cell(text: "see link now")
        TreeSheetsRichText.setLink(&linkCell, start: 4, end: 8, target: "https://a.test", internalLink: false)
        // Insert right before link (pos 4): link shifts right
        TreeSheetsRichText.replaceText(&linkCell, start: 4, length: 0, inserted: "!", typing: true)
        XCTAssertEqual(linkCell.links, [TextLink(start: 5, length: 4, internalLink: false, target: "https://a.test")])
        // Insert inside link (pos 7): link grows
        TreeSheetsRichText.replaceText(&linkCell, start: 7, length: 0, inserted: "X", typing: true)
        XCTAssertEqual(linkCell.links, [TextLink(start: 5, length: 5, internalLink: false, target: "https://a.test")])
        // Insert right after link (pos 10): link does NOT grow
        TreeSheetsRichText.replaceText(&linkCell, start: 10, length: 0, inserted: "?", typing: true)
        XCTAssertEqual(linkCell.links, [TextLink(start: 5, length: 5, internalLink: false, target: "https://a.test")])
        XCTAssertTrue(TreeSheetsRichText.validLinks(linkCell))

        // 2f. `setLinkAtCaret` overlapping multiple existing links + coalescing adjacent identical targets (`textruns.h:285-318`)
        var overlap = Cell(text: "aaabbbccc")
        TreeSheetsRichText.setLink(&overlap, start: 0, end: 4, target: "https://one", internalLink: false)
        TreeSheetsRichText.setLink(&overlap, start: 5, end: 9, target: "https://two", internalLink: false)
        // Overlap [2, 7) with "https://two" -> trims head [0, 2) to "one", merges [2, 7) with tail [7, 9) into [2, 9) "two"!
        TreeSheetsRichText.setLinkAtCaret(
            &overlap,
            caret: Caret(start: 7, end: 2, backward: true), // inverted caret must still work!
            target: "https://two",
            internalLink: false
        )
        XCTAssertTrue(TreeSheetsRichText.validLinks(overlap))
        XCTAssertEqual(overlap.links, [
            TextLink(start: 0, length: 2, internalLink: false, target: "https://one"),
            TextLink(start: 2, length: 7, internalLink: false, target: "https://two")
        ], "Overlapping link replacement must trim head and coalesce identical tail (`textruns.h:290-316`)")

        // 2g. Caret at the END boundary of a link updates/unlinks ONLY that link (`document.h:4685-4701` `SelectedLink`)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d.modifyOne { c in
            c.text = "first second"
            c.links = [
                TextLink(start: 0, length: 5, internalLink: true, target: "A"),
                TextLink(start: 6, length: 6, internalLink: true, target: "B")
            ]
        }
        // Collapsed caret at offset 5 (exact end boundary of "first")
        d.begin(.offset(5))
        XCTAssertEqual(d.explicitLinkAtCaret()?.target, "A",
                       "Collapsed caret at link end boundary must resolve that link (`document.h:4691`)")
        try d.applyHyperlink(target: "A2", internalLink: true)
        XCTAssertEqual(d.one?.links, [
            TextLink(start: 0, length: 5, internalLink: true, target: "A2"),
            TextLink(start: 6, length: 6, internalLink: true, target: "B")
        ], "Updating link at collapsed end boundary must NOT overwrite sibling link (`document.h:4691-4695`)")

        // Selecting a range that starts BEFORE a link and overlaps it must find that link in `explicitLinkAtCaret` (`document.h:4697-4699`)
        d.begin(.offset(3))
        d.editing?.caret = Caret(start: 3, end: 8, backward: false)
        XCTAssertEqual(d.explicitLinkAtCaret()?.target, "A2")
        d.editing?.caret = Caret(start: 5, end: 8, backward: false)
        XCTAssertEqual(d.explicitLinkAtCaret()?.target, "B",
                       "Range [5, 8) overlapping link [6, 12) must return first overlapping link (`document.h:4697-4699`)")

        // 2h. CJK + Emoji UTF-16 <-> Unicode scalar alignment & mid-surrogate guard (`textruns.h:35-63`)
        var emojiCell = Cell(text: "中文🚀世界") // scalars: 中(0), 文(1), 🚀(2, 2 UTF-16 units!), 世(3), 界(4)
        // UTF-16 offsets: 中=0..1, 文=1..2, 🚀=2..4, 世=4..5, 界=5..6
        TreeSheetsRichText.setLinkAtCaret(
            &emojiCell,
            caret: Caret(start: 2, end: 5, backward: false), // UTF-16 [2, 5) == scalars [2, 4) == "🚀世"
            target: "https://emoji.test",
            internalLink: false
        )
        XCTAssertTrue(TreeSheetsRichText.validLinks(emojiCell))
        XCTAssertEqual(emojiCell.links, [TextLink(start: 2, length: 2, internalLink: false, target: "https://emoji.test")])

        // Mid-surrogate caret replacing 😀 (0xD83D 0xDE00) -> 😁 (0xD83D 0xDE01) must NEVER produce U+FFFD!
        var surrogateCell = Cell(text: "😀")
        TreeSheetsRichText.setStyle(&surrogateCell, flag: .bold, on: true, range: (0, 1))
        TreeSheetsRichText.updateText(&surrogateCell, next: "😁", caret: Caret(start: 1, end: 2, backward: false))
        XCTAssertEqual(surrogateCell.text, "😁", "Mid-surrogate caret must fall back to scalar diff without U+FFFD corruption")
        XCTAssertTrue(TreeSheetsRichText.validRuns(surrogateCell))
    }

    // MARK: - 3. Headless App E2E: Auto-Export (Incl. Encrypted & Recovery Safety), Font Default, Split-Pane Tab Cycling, Scripts & ENTERGRIDN

    private final class AgentSession {
        let process: Process
        let socketPath: String
        let token: String
        private var nextID: Int = 1

        init(process: Process, socketPath: String, token: String) {
            self.process = process
            self.socketPath = socketPath
            self.token = token
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "Agent", code: Int(errno)) }
            defer { Darwin.close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let pathBytes = Array(socketPath.utf8CString)
            let cap = MemoryLayout.size(ofValue: addr.sun_path)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                    for (i, b) in pathBytes.enumerated() where i < cap { dst[i] = b }
                }
            }
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard rc == 0 else { throw NSError(domain: "Agent", code: Int(errno)) }

            var line = try JSONSerialization.data(withJSONObject: payload)
            line.append(0x0a)
            try line.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < line.count {
                    let n = Darwin.write(fd, base.advanced(by: written), line.count - written)
                    if n > 0 { written += n } else if errno != EINTR { throw NSError(domain: "Agent", code: Int(errno)) }
                }
            }

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    buf.append(chunk, count: n)
                    if buf.contains(0x0a) { break }
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    throw NSError(domain: "Agent", code: Int(errno))
                }
            }
            if let nl = buf.firstIndex(of: 0x0a) { buf = Data(buf[..<nl]) }
            return (try JSONSerialization.jsonObject(with: buf) as? [String: Any]) ?? [:]
        }

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let id = "\(nextID)"; nextID += 1
            return try sendRaw(["id": id, "token": token, "cmd": "command", "name": name, "args": args])
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
            let reply = try commandRaw(name, args: args)
            if (reply["ok"] as? Bool) != true {
                XCTFail("Agent command '\(name)' failed: \(reply["error"] ?? "unknown")", file: file, line: line)
            }
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func terminate() {
            if process.isRunning {
                _ = try? sendRaw(["id": "quit", "token": token, "cmd": "command", "name": "EXIT", "args": [:]])
                let deadline = Date().addingTimeInterval(3.0)
                while process.isRunning && Date() < deadline { usleep(25_000) }
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
        }
    }

    private func locateExecutable() throws -> URL {
        let binDir = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let direct = binDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) { return direct }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for rel in [".build/debug/TreeSheetsApp", ".build/arm64-apple-macosx/debug/TreeSheetsApp"] {
            let cand = root.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: cand.path) { return cand }
        }
        throw XCTSkip("TreeSheetsApp executable not found")
    }

    private func launchAgent(userDataDir: URL, files: [URL] = []) throws -> AgentSession {
        let exec = try locateExecutable()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let marker = userDataDir.appendingPathComponent("endpoint-\(UUID().uuidString).txt")
        let proc = Process()
        proc.executableURL = exec
        proc.arguments = [
            "--isolated", "--headless", "--agent", "-m",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(marker.path)"
        ] + files.map(\.path)
        try proc.run()

        let expectedSock = "/tmp/TreeSheets-agent-\(NSUserName())-\(proc.processIdentifier).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var resolvedSock: String? = nil
        var resolvedToken: String? = nil
        while Date() < deadline {
            if let text = try? String(contentsOf: marker, encoding: .utf8) {
                let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty && FileManager.default.fileExists(atPath: s) { resolvedSock = s }
            }
            if resolvedSock == nil && FileManager.default.fileExists(atPath: expectedSock) {
                resolvedSock = expectedSock
            }
            if let s = resolvedSock {
                let tPath = s + ".token"
                if let tok = try? String(contentsOfFile: tPath, encoding: .utf8) {
                    let trimmed = tok.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { resolvedToken = trimmed; break }
                }
            }
            usleep(25_000)
        }
        guard let sock = resolvedSock, let tok = resolvedToken else {
            proc.terminate()
            throw NSError(domain: "Agent", code: -1, userInfo: [NSLocalizedDescriptionKey: "Agent failed to start"])
        }
        return AgentSession(process: proc, socketPath: sock, token: tok)
    }

    func testAutoExportEncryptedSaveRecoverySafetyAndCompactionE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-wave20-autoexp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngBytes = try Self.makeDistinctPNG(r: 40, g: 120, b: 220)
        let pic = Picture(format: .png, scale: 1.0, bytes: pngBytes)
        let picHashName = TreeSheetsPictures.pictureName(pic)

        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.images = [pic]
        sheet.root.modifyCell(at: [0]) { $0.text = "SecretReport"; $0.image = 0 }
        sheet.root.modifyCell(at: [1]) { $0.text = "V1" }
        let ctsURL = tempDir.appendingPathComponent("report.cts")
        try TreeSheetsCTS.writeCTS(sheet).write(to: ctsURL)

        let session = try launchAgent(userDataDir: tempDir.appendingPathComponent("profile"), files: [ctsURL])
        defer { session.terminate() }

        // 1. Enable HTML with images + PDF (`document.h:370-382`) and Save -> writes .html + external image + .pdf!
        _ = try session.command("AUTOEXPORT_HTML_WITH_IMAGES")
        _ = try session.command("AUTOEXPORT_PDF")
        _ = try session.command("SAVE")

        let htmlURL = tempDir.appendingPathComponent("report.html")
        let pdfURL = tempDir.appendingPathComponent("report.pdf")
        let imgURL = tempDir.appendingPathComponent(picHashName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: htmlURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: pdfURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: imgURL.path))
        let htmlWithImg = try String(contentsOf: htmlURL, encoding: .utf8)
        XCTAssertTrue(htmlWithImg.contains("<img"), "AUTOEXPORT_HTML_WITH_IMAGES must emit <img> (`document.h:373-375`)")
        XCTAssertTrue(try Data(contentsOf: pdfURL).starts(with: Data("%PDF-".utf8)))

        // 2. Switch to HTML WITHOUT images + Encrypt `.cts` + Save -> encrypted `.cts`, plaintext `.bak` purged,
        //    companion `.html` overwritten WITHOUT `<img>` (`document.h:370-382, 427-428`)!
        _ = try session.command("AUTOEXPORT_HTML_WITHOUT_IMAGES")
        _ = try session.command("setPassword", args: ["password": "wave20-secret"])
        _ = try session.command("SAVE")

        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: ctsURL), "Saved .cts must be encrypted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("report.bak").path),
                       "Plaintext .bak must be purged on encrypted save (`document.h:427-428`)")
        let htmlNoImg = try String(contentsOf: htmlURL, encoding: .utf8)
        XCTAssertFalse(htmlNoImg.contains("<img"), "AUTOEXPORT_HTML_WITHOUT_IMAGES must overwrite HTML without <img>")
        XCTAssertTrue(htmlNoImg.contains("SecretReport"))

        // 3. SaveAs to a new location writes companions alongside the NEW path (`document.h:2281-2289, 370-382`)
        let copyURL = tempDir.appendingPathComponent("copy.cts")
        _ = try session.command("save", args: ["path": copyURL.path])
        XCTAssertTrue(TreeSheetsEncryption.isEncryptedFile(at: copyURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("copy.html").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("copy.pdf").path))

        // 4. Failed `.cts` save (destination blocked by directory) MUST preserve `.tmp` recovery file (`document.h:434-439`)!
        _ = try session.command("selectCell", args: ["path": [1]])
        _ = try session.command("setCellText", args: ["path": [1], "text": "UnsavedEdit"])
        _ = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        let copyTmpURL = tempDir.appendingPathComponent("copy.tmp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyTmpURL.path), "Autosave must write sibling .tmp")

        let blockedDirURL = tempDir.appendingPathComponent("blocked.cts")
        try FileManager.default.createDirectory(at: blockedDirURL, withIntermediateDirectories: true)
        let failedSaveReply = try session.commandRaw("save", args: ["path": blockedDirURL.path])
        XCTAssertEqual(failedSaveReply["ok"] as? Bool, false, "Saving over a directory must fail cleanly")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copyTmpURL.path),
                      "Failed SaveAs must NOT delete existing .tmp recovery file (`document.h:434-439`)")

        // 5. Removing image with `IMAGER` and saving compacts `imageCount` to 0 in memory & disk!
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("IMAGER")
        let afterSaveCompacted = try session.command("SAVE")
        XCTAssertEqual(afterSaveCompacted["imageCount"] as? Int, 0,
                       "Saving after IMAGER must compact live doc.images to 0 (`document.h:307-318`, `system.h:925-938`)")
        // And Undo restores the image cleanly in memory!
        let afterUndo = try session.command("UNDO")
        XCTAssertEqual(afterUndo["imageCount"] as? Int, 1)
        XCTAssertEqual(afterUndo["cellImage"] as? Int, 0)
    }

    func testFontBoundsResetDefaultSplitPaneTabCyclingScriptLifecycleAndEnterGridNValidationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-wave20-lifecycle-\(UUID().uuidString)")
        let profileDir = tempDir.appendingPathComponent("profile")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create 3 named files for tab cycling & 2 script files (+ symlink alias) for script dedup/persistence
        let fA = tempDir.appendingPathComponent("tabA.cts")
        let fB = tempDir.appendingPathComponent("tabB.cts")
        let fC = tempDir.appendingPathComponent("tabC.cts")
        for (url, label) in [(fA, "A"), (fB, "B"), (fC, "C")] {
            var s = Sheet.makeEmpty(cols: 2, rows: 2)
            s.root.modifyCell(at: [0]) { $0.text = label }
            try TreeSheetsCTS.writeCTS(s).write(to: url)
        }
        let script1 = tempDir.appendingPathComponent("alpha.lobster")
        let script2 = tempDir.appendingPathComponent("beta.lobster")
        let script1Link = tempDir.appendingPathComponent("alpha-alias.lobster")
        try Data("ts.goto_root()\n".utf8).write(to: script1)
        try Data("ts.goto_root()\n".utf8).write(to: script2)
        try FileManager.default.createSymbolicLink(at: script1Link, withDestinationURL: script1)

        let session1 = try launchAgent(userDataDir: profileDir, files: [fA, fB, fC])
        defer { session1.terminate() }

        // 1. Font size bounds [10, 20] & configured `defaultBaseSize` restored by `RESETFONTSIZE` (`main.cpp:26-51`, `document.h:2717-2749`)
        let setDef = try session1.command("setDefaultFontSize", args: ["size": 15])
        XCTAssertEqual((setDef["defaultBaseSize"] as? NSNumber)?.doubleValue, 15.0)
        XCTAssertEqual((setDef["baseSize"] as? NSNumber)?.doubleValue, 15.0)

        // Clamp upper bound at 20 (`g_max_deftextsize`)
        var fontState = setDef
        for _ in 0..<10 { fontState = try session1.command("INCFONTSIZE") }
        XCTAssertEqual((fontState["baseSize"] as? NSNumber)?.doubleValue, 20.0, "INCFONTSIZE must clamp at 20 (`main.cpp:29`)")

        // Clamp lower bound at 10 (`g_min_deftextsize`)
        for _ in 0..<15 { fontState = try session1.command("DECFONTSIZE") }
        XCTAssertEqual((fontState["baseSize"] as? NSNumber)?.doubleValue, 10.0, "DECFONTSIZE must clamp at 10 (`main.cpp:28`)")

        // RESETFONTSIZE restores configured `defaultBaseSize` (15), NOT hardcoded 12 (`document.h:2745-2749`)!
        let afterReset = try session1.command("RESETFONTSIZE")
        XCTAssertEqual((afterReset["baseSize"] as? NSNumber)?.doubleValue, 15.0,
                       "RESETFONTSIZE must restore g_deftextsize_default (`document.h:2746`)")

        // 2. Tab cycling (`NEXTFILE` / `PREVFILE`) in visual `tabLayout` order across reordered tabs & split panes (`tsframe.h:2244-2249`)
        // Move tabC before tabA, then split tabB into a right pane -> visual order is [tabC, tabA] | [tabB]
        _ = try session1.command("moveTab", args: ["source": "tabC.cts", "target": "tabA.cts", "position": "before"])
        let splitState = try session1.command("moveTab", args: ["source": "tabB.cts", "target": "tabA.cts", "position": "right"])
        XCTAssertEqual(splitState["paneCount"] as? Int, 2)

        // Activate tabC and cycle forward: C -> A -> B -> C
        _ = try session1.command("activateTab", args: ["path": "tabC.cts"])
        let step1 = try session1.command("NEXTFILE")
        XCTAssertEqual(step1["documentName"] as? String, "tabA.cts", "NEXTFILE must follow visual tabLayout order C -> A")
        let step2 = try session1.command("NEXTFILE")
        XCTAssertEqual(step2["documentName"] as? String, "tabB.cts", "NEXTFILE must cross split pane boundary A -> B")
        let step3 = try session1.command("NEXTFILE")
        XCTAssertEqual(step3["documentName"] as? String, "tabC.cts", "NEXTFILE must wrap B -> C")

        // Cycle backward: C -> B -> A -> C
        let back1 = try session1.command("PREVFILE")
        XCTAssertEqual(back1["documentName"] as? String, "tabB.cts", "PREVFILE must wrap C -> B across panes")
        let back2 = try session1.command("PREVFILE")
        XCTAssertEqual(back2["documentName"] as? String, "tabA.cts", "PREVFILE must follow visual order B -> A")

        // 3. `ADDSCRIPT` / `DETSCRIPT` deduplication (incl. symlink alias) & persistence (`tsframe.h:1736-1755, 2475-2485`, `system.h:168, 609-625`)
        let added1 = try session1.command("addScript", args: ["paths": [script1.path, script1Link.path, script2.path, script2.path]])
        let scriptsAfterAdd = try XCTUnwrap(added1["userScripts"] as? [String])
        XCTAssertEqual(scriptsAfterAdd.count, 2, "addScript must deduplicate exact and canonical symlink paths (`tsframe.h:2475-2477`)")

        // 4. `ENTERGRIDN` (`NEWGRID`) validation (`document.h:3311-3336`, `wxtools.h:288-333`)
        _ = try session1.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let multiCellAttempt = try session1.command("NEWGRID")
        XCTAssertTrue(multiCellAttempt["activeDialog"] is NSNull,
                      "ENTERGRIDN/NEWGRID on multi-cell selection must NOT open grid size dialog (`document.h:3313`)")
        XCTAssertFalse(((multiCellAttempt["statusMessage"] as? String) ?? "").isEmpty)

        // Single cell -> opens dialog, invalid rows does NOT clobber columns (`wxtools.h:313-319`), invalid submit fails cleanly
        _ = try session1.command("selectCell", args: ["path": [0]])
        let openedPrompt = try session1.command("ENTERGRIDN")
        let dlg1 = try XCTUnwrap(openedPrompt["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg1["kind"] as? String, "newSubgrid")

        let invalidRowsEdit = try session1.command("editGridSizeDialog", args: ["rows": "999"])
        let dlgInvalid = try XCTUnwrap(invalidRowsEdit["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgInvalid["columns"] as? String, "10",
                       "Out-of-range rows input must not clobber synced columns (`wxtools.h:315`)")
        let badSubmit = try session1.commandRaw("submitGridSizeDialog")
        XCTAssertEqual(badSubmit["ok"] as? Bool, false, "Out-of-range 999 rows must be rejected on submit")

        // Valid 3x4 subgrid creation succeeds
        _ = try session1.command("editGridSizeDialog", args: ["rows": "3", "columns": "4"])
        let createdSubgrid = try session1.command("submitGridSizeDialog")
        XCTAssertTrue(createdSubgrid["activeDialog"] is NSNull)
        XCTAssertEqual(createdSubgrid["selectedPath"] as? [Int], [0, 0])

        session1.terminate()

        // 5. Restart process with same profile -> verify persisted `defaultBaseSize` & `userScripts`, then `DETSCRIPT` removes & persists!
        let session2 = try launchAgent(userDataDir: profileDir)
        defer { session2.terminate() }
        let restored = try session2.command("inspect")
        XCTAssertEqual((restored["defaultBaseSize"] as? NSNumber)?.doubleValue, 15.0,
                       "defaultBaseSize must persist across restarts (`system.h:157-158`)")
        XCTAssertEqual((restored["userScripts"] as? [String])?.count, 2,
                       "userScripts must persist across restarts (`system.h:168, 609-625`)")

        let afterRemove = try session2.command("removeScript", args: ["path": script1Link.path])
        XCTAssertEqual((afterRemove["userScripts"] as? [String])?.count, 1,
                       "removeScript must match canonical symlink path and persist (`tsframe.h:1748-1755`)")
        _ = try session2.command("DETSCRIPT")
        let afterDetLast = try session2.command("inspect")
        XCTAssertEqual((afterDetLast["userScripts"] as? [String])?.count, 0)
        // Calling DETSCRIPT on empty list is a clean no-op
        _ = try session2.command("DETSCRIPT")
    }
}
