import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 27 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_HYPERLINK` dialog pre-fill, empty/collapsed guard, typing-URL auto-switch (`Text::IsURL`),
///    whitespace trimming, inline-edit preservation, and unmatched internal link status warning
///    (`upstream/src/document.h:3875-3927, 4683-4708`, `text.h:159-180`).
/// 2. `SelectionHasLink()` & `SelectionHasNote()` menu validation & checkmarks, plus inline-range
///    style checkmarks (`upstream/src/document.h:4664-4713`, `tsframe.h:1429-1528`).
/// 3. `formatCells` inline-edit `caret.backward` / `caret.leading` / `editing.changed` preservation
///    across style toggles, inline text color, and Undo/Redo (`upstream/src/grid.h:981-1007, 1053-1074`).
/// 4. `setColor` `ClearRunColors` run normalization (pruning base-styled runs & coalescing adjacent
///    matching runs with zero stale `.cts` runs) and `A_COLCELL` persistence (`upstream/src/cell.h:737-744`,
///    `document.h:3929`).
final class Wave27UpstreamCppParityTests: XCTestCase {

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
                throw NSError(domain: "AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply for payload \(payload["name"] ?? payload["cmd"] ?? "?") (running=\(process.isRunning), status=\(process.isRunning ? 0 : process.terminationStatus))"])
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
                throw NSError(domain: "Wave27Test", code: 2, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely with status \(proc.terminationStatus)"])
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
            throw NSError(domain: "Wave27Test", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for TreeSheetsApp agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sockPath, tokenPath: sockPath + ".token", token: token)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty, id != "-" {
                    out[id] = item
                }
                if let children = item["items"] as? [[String: Any]] {
                    walk(children)
                }
            }
        }
        walk(menus)
        return out
    }

    // MARK: - 1. Text::IsURL, SelectedLink, & A_HYPERLINK Draft Pre-Fill / Apply

    func testIsURLAndSelectedLinkDraftAndApplyHyperlinkParity() throws {
        // 1A. `Text::IsURL` (`upstream/src/text.h:159-170`)
        XCTAssertTrue(TreeSheetsRichText.isURL("http://example.com"))
        XCTAssertTrue(TreeSheetsRichText.isURL("https://example.com/a/b?c=1#frag"))
        XCTAssertTrue(TreeSheetsRichText.isURL("ftp://files.example.org/pub"))
        XCTAssertTrue(TreeSheetsRichText.isURL("file:///Users/alice/notes.cts"))
        XCTAssertTrue(TreeSheetsRichText.isURL("HTTPS://UPPER.EXAMPLE"))

        XCTAssertFalse(TreeSheetsRichText.isURL(""))
        XCTAssertFalse(TreeSheetsRichText.isURL("://missing-scheme"))
        XCTAssertFalse(TreeSheetsRichText.isURL("123://numeric-scheme"))
        XCTAssertFalse(TreeSheetsRichText.isURL("http2://alnum-scheme"))
        XCTAssertFalse(TreeSheetsRichText.isURL("https://example.com/has space"))
        XCTAssertFalse(TreeSheetsRichText.isURL("https://example.com/\ttab"))
        XCTAssertFalse(TreeSheetsRichText.isURL("mailto:user@example.com"))
        XCTAssertFalse(TreeSheetsRichText.isURL("www.example.com"))
        XCTAssertFalse(TreeSheetsRichText.isURL("C:\\Windows\\System32"))
        XCTAssertFalse(TreeSheetsRichText.isURL("Project: Alpha"))

        // 1B. `selectedLinkDraft` smart pre-fill & empty/collapsed guards (`upstream/src/document.h:3875-3900, 4685-4701`)
        var sheet = Sheet.makeEmpty(cols: 6, rows: 1)
        sheet.root.grid![0, 0].text = ""                               // empty cell
        sheet.root.grid![1, 0].text = "https://treesheets.org"         // URL scheme
        sheet.root.grid![2, 0].text = "TargetCell"                     // matches [3, 0]
        sheet.root.grid![3, 0].text = "TargetCell"                     // target cell
        sheet.root.grid![4, 0].text = "='Calc' & 99"                   // formula target -> "Calc99"
        sheet.root.grid![4, 0].type = 6
        sheet.root.grid![5, 0].text = "See Calc99 and mailto:hi@a.io!" // mixed text for inline range selection

        let d = SheetDocument(doc: sheet)

        // Empty cell -> nil draft & applyHyperlink returns false without creating undo step
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertNil(d.selectedLinkDraft(), "Empty cell must yield nil link draft (`document.h:3881`)")
        XCTAssertFalse(try d.applyHyperlink(target: "https://ignored.test", internalLink: false))
        XCTAssertFalse(d.canUndo, "Rejected applyHyperlink on empty cell must not record undo")

        // URL scheme cell -> pre-fills target as external URL
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        let urlDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(urlDraft.from, 0)
        XCTAssertEqual(urlDraft.to, 22)
        XCTAssertEqual(urlDraft.target, "https://treesheets.org")
        XCTAssertFalse(urlDraft.internalLink)
        XCTAssertNil(urlDraft.existingLink)

        // Matching cell title -> pre-fills target as internal link
        d.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        let internalDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(internalDraft.target, "TargetCell")
        XCTAssertTrue(internalDraft.internalLink)

        // Cell matching ONLY itself (after clearing [2, 0]) -> empty target, external=false
        d.modifyOne { $0.text = "UniqueOnlyHere" }
        let uniqueDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(uniqueDraft.target, "")
        XCTAssertFalse(uniqueDraft.internalLink)

        // Inline editing on [5, 0]: "See Calc99 and mailto:hi@a.io!"
        d.choose(GridSelection(grid: [], x: 5, y: 0, w: 1, h: 1))
        d.begin(.offset(4)) // collapsed caret with no existing link
        XCTAssertNil(d.selectedLinkDraft(), "Collapsed caret not touching a link must yield nil draft (`document.h:3881`)")
        XCTAssertFalse(try d.applyHyperlink(target: "Calc99", internalLink: true))

        // Select "Calc99" [4, 10) -> matches formula cell [4, 0]!
        d.editing?.caret = Caret(start: 4, end: 10, backward: true, leading: true)
        let formulaDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(formulaDraft.from, 4)
        XCTAssertEqual(formulaDraft.to, 10)
        XCTAssertEqual(formulaDraft.target, "Calc99")
        XCTAssertTrue(formulaDraft.internalLink)

        // Commit link with surrounding whitespace while inline editing -> preserves inline edit & backward/leading caret!
        XCTAssertTrue(try d.applyHyperlink(target: "  Calc99  ", internalLink: true))
        XCTAssertNotNil(d.editing, "applyHyperlink must preserve active inline edit (`document.h:3918-3922`)")
        XCTAssertEqual(d.editing?.caret, Caret(start: 4, end: 10, backward: true, leading: true))
        XCTAssertEqual(d.one?.links, [TextLink(start: 4, length: 6, internalLink: true, target: "Calc99")])

        // Collapsed caret at exact end boundary (pos 10) -> expands to existing link [4, 10)!
        d.editing?.caret = Caret(start: 10, end: 10, backward: false)
        let endBoundaryDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(endBoundaryDraft.from, 4)
        XCTAssertEqual(endBoundaryDraft.to, 10)
        XCTAssertEqual(endBoundaryDraft.target, "Calc99")
        XCTAssertTrue(endBoundaryDraft.internalLink)
        XCTAssertEqual(endBoundaryDraft.existingLink, TextLink(start: 4, length: 6, internalLink: true, target: "Calc99"))

        // Select "mailto:hi@a.io" [15, 29) -> `HasURLScheme` is true -> pre-fills external target
        d.editing?.caret = Caret(start: 15, end: 29, backward: false)
        let mailtoDraft = try XCTUnwrap(d.selectedLinkDraft())
        XCTAssertEqual(mailtoDraft.target, "mailto:hi@a.io")
        XCTAssertFalse(mailtoDraft.internalLink)

        // Undo restores pre-link state & caret cleanly
        d.undo()
        XCTAssertEqual(d.one?.links, [])
        XCTAssertEqual(d.editing?.caret, Caret(start: 4, end: 10, backward: true, leading: true))
    }

    // MARK: - 2. SelectionHasLink, SelectionHasNote & Inline Style States

    func testSelectionHasLinkSelectionHasNoteAndInlineStyleStates() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid![0, 0].text = "Hello World"
        sheet.root.grid![0, 0].links = [TextLink(start: 0, length: 5, internalLink: false, target: "https://a.test")]
        sheet.root.grid![0, 0].runs = [TextRun(start: 0, length: 5, style: TextStyleFlags.bold.rawValue | TextStyleFlags.italic.rawValue)]
        sheet.root.grid![0, 0].note = "Important note"
        sheet.root.grid![1, 0].text = "Plain"

        let d = SheetDocument(doc: sheet)

        // Single cell with link & note (not editing)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(d.selectionHasLink)
        XCTAssertTrue(d.selectionHasNote)
        XCTAssertTrue(d.isCommandChecked("HYPERLINK"))
        XCTAssertTrue(d.isCommandChecked("EDITNOTE"))
        // Whole cell is only partially bold -> styleState == .off
        XCTAssertEqual(d.styleState(for: .bold), .off)

        // Inline editing: caret inside link [0, 5) vs end boundary (5) vs outside (6)
        d.begin(.offset(2))
        XCTAssertTrue(d.selectionHasLink)
        XCTAssertTrue(d.selectionHasNote)
        d.editing?.caret = Caret(start: 5, end: 5, backward: false) // end boundary `links.At(from - 1)`
        XCTAssertTrue(d.selectionHasLink)
        d.editing?.caret = Caret(start: 6, end: 6, backward: false) // outside link
        XCTAssertFalse(d.selectionHasLink)
        XCTAssertFalse(d.isCommandChecked("HYPERLINK"))

        // Inline range selecting "Hello" [0, 5) -> bold & italic are .on, underline is .off
        d.editing?.caret = Caret(start: 0, end: 5, backward: true)
        XCTAssertTrue(d.selectionHasLink)
        XCTAssertEqual(d.styleState(for: .bold), .on)
        XCTAssertEqual(d.styleState(for: .italic), .on)
        XCTAssertEqual(d.styleState(for: .underline), .off)

        // Inline range selecting "World" [6, 11) -> no link, bold is .off
        d.editing?.caret = Caret(start: 6, end: 11, backward: false)
        XCTAssertFalse(d.selectionHasLink)
        XCTAssertEqual(d.styleState(for: .bold), .off)

        // Plain cell [1, 0]
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertFalse(d.selectionHasLink)
        XCTAssertFalse(d.selectionHasNote)

        // Multi-cell selection -> SelectionHasLink() and SelectionHasNote() are false (`selected.GetCell() == nullptr`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertFalse(d.selectionHasLink)
        XCTAssertFalse(d.selectionHasNote)
    }

    // MARK: - 3. formatCells Inline-Edit Caret Preservation & Undo/Redo

    func testFormatCellsPreservesBackwardLeadingCaretAndUncommittedEditAcrossUndoRedo() throws {
        var sheet = Sheet.makeEmpty(cols: 1, rows: 1)
        sheet.root.grid![0, 0].text = "Hello World"
        let d = SheetDocument(doc: sheet)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.begin(.offset(6))
        d.editing?.caret = Caret(start: 6, end: 11, backward: true, leading: true)

        var opts = EditCommandOptions()

        // 3A. Style toggles preserve backward, leading, start, end
        for cmd in ["BOLD", "ITALIC", "UNDERLINE", "STRIKETHROUGH", "TT"] {
            _ = try TreeSheetsEditCommands.execute(cmd, on: d, options: &opts)
            XCTAssertNotNil(d.editing, "\(cmd) must keep inline edit active")
            XCTAssertEqual(
                d.editing?.caret,
                Caret(start: 6, end: 11, backward: true, leading: true),
                "\(cmd) must preserve caret.backward and caret.leading (`grid.h:981-1007`)"
            )
        }
        let expectedAllStyle: UInt32 = 1 | 2 | 4 | 8 | 16
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: expectedAllStyle, color: nil)])

        // 3B. Inline text color preserves backward, leading, start, end
        d.setColor(target: .text, color: 0xcc2200)
        XCTAssertNotNil(d.editing)
        XCTAssertEqual(d.editing?.caret, Caret(start: 6, end: 11, backward: true, leading: true))
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: expectedAllStyle, color: 0xcc2200)])

        // Undo inline text color -> restores pre-color runs AND backward/leading caret; Redo restores both!
        d.undo()
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: expectedAllStyle, color: nil)])
        XCTAssertEqual(d.editing?.caret, Caret(start: 6, end: 11, backward: true, leading: true))
        d.redo()
        XCTAssertEqual(d.one?.runs, [TextRun(start: 6, length: 5, style: expectedAllStyle, color: 0xcc2200)])
        XCTAssertEqual(d.editing?.caret, Caret(start: 6, end: 11, backward: true, leading: true))

        // 3C. Uncommitted inline typing (`editing.changed == true`) is NOT prematurely finished by formatCells
        let d2 = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        d2.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d2.begin(.all)
        d2.typeText("=1+2")
        XCTAssertEqual(d2.editing?.changed, true)
        XCTAssertEqual(d2.one?.type, 0, "Formula type must not commit until editing finishes")

        d2.editing?.caret = Caret(start: 1, end: 4, backward: true, leading: true)
        _ = try TreeSheetsEditCommands.execute("BOLD", on: d2, options: &opts)
        XCTAssertEqual(d2.editing?.changed, true, "formatCells must preserve editing.changed")
        XCTAssertEqual(d2.editing?.caret, Caret(start: 1, end: 4, backward: true, leading: true))
        XCTAssertEqual(d2.one?.type, 0, "formatCells must not prematurely commit formula type while still editing")
        XCTAssertEqual(d2.one?.runs, [TextRun(start: 1, length: 3, style: 1, color: nil)])

        // First undo reverts ONLY bold while preserving uncommitted "=1+2" and backward caret
        d2.undo()
        XCTAssertEqual(d2.one?.text, "=1+2")
        XCTAssertEqual(d2.one?.runs, [])
        XCTAssertEqual(d2.editing?.changed, true)
        XCTAssertEqual(d2.editing?.caret, Caret(start: 1, end: 4, backward: true, leading: true))

        // Finishing edit now commits formula type `6`
        d2.finish()
        XCTAssertNil(d2.editing)
        XCTAssertEqual(d2.one?.type, 6)
    }

    // MARK: - 4. setColor ClearRunColors Normalization & Zero Stale .cts Runs

    func testSetColorClearRunColorsNormalizesRunsAndCleanCTSRoundTrip() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        // Cell [0]: color-only run + two adjacent bold runs with different colors
        sheet.root.grid![0, 0].text = "Alpha Beta Gamma"
        sheet.root.grid![0, 0].runs = [
            TextRun(start: 0, length: 5, style: 0, color: 0xff0000),
            TextRun(start: 6, length: 4, style: TextStyleFlags.bold.rawValue, color: 0x00aa00),
            TextRun(start: 10, length: 6, style: TextStyleFlags.bold.rawValue, color: 0x0000ff)
        ]
        // Cell [1]: purely color-only runs
        sheet.root.grid![1, 0].text = "ColorOnly"
        sheet.root.grid![1, 0].runs = [
            TextRun(start: 0, length: 5, style: 0, color: 0xaa1122),
            TextRun(start: 5, length: 4, style: 0, color: 0x334455)
        ]
        // Cell [2]: tag cell (must update tag foreground, not clear cell runs)
        sheet.setTag("Urgent", background: 0xffeeee, foreground: 0xff0000)
        sheet.root.grid![2, 0].text = "Urgent"
        sheet.root.grid![2, 0].runs = [TextRun(start: 0, length: 6, style: 0, color: 0x123456)]

        let d = SheetDocument(doc: sheet)

        // Apply whole-cell text color to [0] and [1]
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        d.setColor(target: .text, color: 0x112233)

        let cell0 = try XCTUnwrap(d.doc.cell(at: [0]))
        XCTAssertEqual(cell0.color, 0x112233)
        XCTAssertEqual(
            cell0.runs,
            [TextRun(start: 6, length: 10, style: TextStyleFlags.bold.rawValue, color: nil)],
            "Base-styled color run must be pruned and adjacent matching bold runs must coalesce (`cell.h:742`)"
        )

        let cell1 = try XCTUnwrap(d.doc.cell(at: [1]))
        XCTAssertEqual(cell1.color, 0x112233)
        XCTAssertEqual(cell1.runs, [], "Pure color-only runs must be completely pruned after ClearRunColors")

        // Verify .cts binary serialization round-trip has zero stale runs
        let ctsBytes = try TreeSheetsCTS.writeCTS(d.doc)
        let reloaded = try TreeSheetsCTS.readCTS(ctsBytes)
        XCTAssertEqual(reloaded.cell(at: [0])?.runs, [TextRun(start: 6, length: 10, style: TextStyleFlags.bold.rawValue, color: nil)])
        XCTAssertEqual(reloaded.cell(at: [1])?.runs, [])

        // Tag cell [2]: updates tag foreground color without clearing run colors (`cell.h:738-740`)
        d.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        d.setColor(target: .text, color: 0x008844)
        XCTAssertEqual(d.doc.tagColors(for: "Urgent")?.foreground, 0x008844)
        XCTAssertEqual(d.doc.cell(at: [2])?.runs, [TextRun(start: 0, length: 6, style: 0, color: 0x123456)])
    }

    // MARK: - 5. End-to-End Headless TreeSheetsApp: HYPERLINK Dialog, Menus, formatCells, Localization & COLCELL

    func testEndToEndHeadlessHyperlinkDialogMenusFormatCellsAndColcellPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ts-wave27-e2e-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: tempDir)
        defer { session.terminateAndWait() }

        _ = try session.command("setLanguage", args: ["lang": "en"])

        // Create 5x1 sheet:
        // [0]: "" (empty)
        // [1]: "https://treesheets.org" (URL scheme)
        // [2]: "TargetNode" (matches [3])
        // [3]: "TargetNode" (target cell, background 0x4488cc)
        // [4]: "Hello World" (for inline editing, link, note, style checkmarks, backward caret)
        _ = try session.command("NEW", args: ["columns": 5, "rows": 1])
        _ = try session.command("setCellText", args: ["path": "1", "text": "https://treesheets.org"])
        _ = try session.command("setCellText", args: ["path": "2", "text": "TargetNode"])
        _ = try session.command("setCellText", args: ["path": "3", "text": "TargetNode"])
        _ = try session.command("setCellText", args: ["path": "4", "text": "Hello World"])

        // 5A. HYPERLINK on empty cell -> rejected with "No text in this cell." and no dialog!
        _ = try session.command("selectCell", args: ["path": "0"])
        let emptyLinkAttempt = try session.command("HYPERLINK")
        XCTAssertTrue(emptyLinkAttempt["activeDialog"] is NSNull, "HYPERLINK on empty cell must NOT open dialog")
        XCTAssertEqual(emptyLinkAttempt["statusMessage"] as? String, "No text in this cell.")

        // 5B. HYPERLINK on URL cell -> pre-fills URL with internal=false
        _ = try session.command("selectCell", args: ["path": "1"])
        let urlDialogState = try session.command("HYPERLINK")
        let urlDlg = try XCTUnwrap(urlDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(urlDlg["kind"] as? String, "editHyperlink")
        XCTAssertEqual(urlDlg["initialTarget"] as? String, "https://treesheets.org")
        XCTAssertEqual(urlDlg["initialInternal"] as? Bool, false)
        _ = try session.command("dismissDialog")

        // 5C. HYPERLINK on cell matching sibling cell -> pre-fills target with internal=true,
        //     and typing a URL automatically switches internal -> false (`document.h:3903-3908`)!
        _ = try session.command("selectCell", args: ["path": "2"])
        let internalDialogState = try session.command("HYPERLINK")
        let intDlg = try XCTUnwrap(internalDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(intDlg["initialTarget"] as? String, "TargetNode")
        XCTAssertEqual(intDlg["initialInternal"] as? Bool, true)
        XCTAssertEqual(intDlg["internal"] as? Bool, true)

        let afterTypingURL = try session.command("updateHyperlinkDialog", args: ["target": "  https://swift.org/docs  "])
        let typedDlg = try XCTUnwrap(afterTypingURL["activeDialog"] as? [String: Any])
        XCTAssertEqual(typedDlg["internal"] as? Bool, false, "Typing a URL must auto-switch link dialog to external (`document.h:3904-3908`)")
        _ = try session.command("dismissDialog")

        // 5D. Unmatched internal link commit -> sets statusMessage "No matching cell found!";
        //     matched internal link commit -> clears statusMessage ""!
        let unmatchedCommit = try session.command("editHyperlink", args: ["target": "NonExistentCell", "internal": true])
        XCTAssertEqual(unmatchedCommit["statusMessage"] as? String, "No matching cell found!")

        let matchedCommit = try session.command("editHyperlink", args: ["target": "  TargetNode  ", "internal": true])
        XCTAssertEqual(matchedCommit["statusMessage"] as? String, "")
        let cell2Links = try XCTUnwrap(matchedCommit["cellLinks"] as? [[String: Any]])
        XCTAssertEqual(cell2Links.count, 1)
        XCTAssertEqual(cell2Links[0]["target"] as? String, "TargetNode")
        XCTAssertEqual(cell2Links[0]["internal"] as? Bool, true)

        // 5E. Menu checkmarks (`HYPERLINK`, `EDITNOTE`, `BOLD`, `ITALIC`) & inline collapsed caret guard
        _ = try session.command("selectCell", args: ["path": "4"])
        _ = try session.command("editNote", args: ["note": "Cell 4 Note"])
        // Inline select "Hello" [0, 5) backwards with leading=true -> apply BOLD + link!
        _ = try session.command("beginEdit", args: ["path": "4", "caret": 0, "caretEnd": 5, "backward": true, "leading": true])
        let afterBold = try session.command("BOLD")
        XCTAssertEqual(afterBold["isEditing"] as? Bool, true)
        let boldCaret = try XCTUnwrap(afterBold["editingCaret"] as? [String: Any])
        XCTAssertEqual(boldCaret["start"] as? Int, 0)
        XCTAssertEqual(boldCaret["end"] as? Int, 5)
        XCTAssertEqual(boldCaret["backward"] as? Bool, true, "formatCells must preserve backward caret in workbench")
        XCTAssertEqual(boldCaret["leading"] as? Bool, true, "formatCells must preserve leading caret in workbench")

        let afterInlineLink = try session.command("editHyperlink", args: ["target": "https://hello.test", "internal": false])
        XCTAssertEqual(afterInlineLink["isEditing"] as? Bool, true, "editHyperlink must keep inline edit active")

        // Menu checkmarks while "Hello" [0, 5) is selected: HYPERLINK=on, EDITNOTE=on, BOLD=on, ITALIC=off
        let menusOnLink = flattenMenus(try XCTUnwrap(try session.command("getMenus")["menus"] as? [[String: Any]]))
        XCTAssertEqual(menusOnLink["HYPERLINK"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusOnLink["HYPERLINK"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menusOnLink["EDITNOTE"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusOnLink["BOLD"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusOnLink["ITALIC"]?["checked"] as? Bool, false)

        // Context menu checkmarks must also match!
        let ctxOnLink = flattenMenus(try XCTUnwrap(try session.command("getCanvasContextMenu")["contextMenu"] as? [[String: Any]]))
        XCTAssertEqual(ctxOnLink["HYPERLINK"]?["checked"] as? Bool, true)
        XCTAssertEqual(ctxOnLink["EDITNOTE"]?["checked"] as? Bool, true)
        XCTAssertEqual(ctxOnLink["BOLD"]?["checked"] as? Bool, true)

        // Move collapsed caret outside link (pos 8 inside "World"): HYPERLINK checkmark -> false, BOLD -> false,
        // and invoking HYPERLINK must NOT open dialog and must report "No text in this cell."!
        _ = try session.command("beginEdit", args: ["path": "4", "caret": 8, "caretEnd": 8])
        let menusOffLink = flattenMenus(try XCTUnwrap(try session.command("getMenus")["menus"] as? [[String: Any]]))
        XCTAssertEqual(menusOffLink["HYPERLINK"]?["checked"] as? Bool, false)
        XCTAssertEqual(menusOffLink["EDITNOTE"]?["checked"] as? Bool, true)
        XCTAssertEqual(menusOffLink["BOLD"]?["checked"] as? Bool, false)
        let collapsedLinkAttempt = try session.command("HYPERLINK")
        XCTAssertTrue(collapsedLinkAttempt["activeDialog"] is NSNull)
        XCTAssertEqual(collapsedLinkAttempt["statusMessage"] as? String, "No text in this cell.")

        // Multi-cell selection: HYPERLINK & COLCELL disabled, HYPERLINK/EDITNOTE checkmarks off
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        let menusMulti = flattenMenus(try XCTUnwrap(try session.command("getMenus")["menus"] as? [[String: Any]]))
        XCTAssertEqual(menusMulti["HYPERLINK"]?["enabled"] as? Bool, false)
        XCTAssertEqual(menusMulti["HYPERLINK"]?["checked"] as? Bool, false)
        XCTAssertEqual(menusMulti["EDITNOTE"]?["checked"] as? Bool, false)
        XCTAssertEqual(menusMulti["COLCELL"]?["enabled"] as? Bool, false)

        // 5F. Simplified & Traditional Chinese localization of new Wave 27 strings
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        _ = try session.command("selectCell", args: ["path": "0"])
        let zhCNEmpty = try session.command("HYPERLINK")
        XCTAssertEqual(zhCNEmpty["statusMessage"] as? String, "此单元格中没有文本。")
        _ = try session.command("selectCell", args: ["path": "1"])
        let zhCNMissing = try session.command("editHyperlink", args: ["target": "NoSuchCell", "internal": true])
        XCTAssertEqual(zhCNMissing["statusMessage"] as? String, "未找到匹配的单元格！")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        _ = try session.command("selectCell", args: ["path": "0"])
        let zhTWEmpty = try session.command("HYPERLINK")
        XCTAssertEqual(zhTWEmpty["statusMessage"] as? String, "此儲存格中沒有文字。")
        _ = try session.command("selectCell", args: ["path": "1"])
        let zhTWMissing = try session.command("editHyperlink", args: ["target": "NoSuchCell", "internal": true])
        XCTAssertEqual(zhTWMissing["statusMessage"] as? String, "找不到符合的儲存格！")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 5G. COLCELL copies cell.background to settings.customColor and persists preferences across relaunch
        _ = try session.command("selectCell", args: ["path": "3"])
        _ = try session.command("applyColor", args: ["target": "cell", "color": 0x4488cc, "recursive": false])
        let colcellState = try session.command("COLCELL")
        XCTAssertEqual(colcellState["customColor"] as? Int, 0x4488cc)
        XCTAssertEqual(colcellState["statusMessage"] as? String, "")

        session.terminateAndWait()

        // Relaunch with same userDataDir and confirm persisted customColor == 0x4488cc
        let session2 = try launchSession(userDataDir: tempDir)
        defer { session2.terminateAndWait() }
        let relaunchedState = try session2.command("getState")
        XCTAssertEqual(relaunchedState["customColor"] as? Int, 0x4488cc, "COLCELL must persist customColor in preferences")
    }
}
