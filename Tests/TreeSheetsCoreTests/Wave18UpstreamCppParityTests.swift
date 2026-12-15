import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 18 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`
/// (`upstream/src/tsframe.h`, `document.h`, `cell.h`, `grid.h`, `evaluator.h`, `text.h`).
final class Wave18UpstreamCppParityTests: XCTestCase {

    // MARK: - 1. Formula Autocomplete State Machine (`upstream/src/tsframe.h:28-41, 1210-1252, 2017-2060`, `evaluator.h:382-488`)

    func testFormulaAutocompleteStateKeyboardNavigationCaretAndIMESuppression() throws {
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        var incomeGrid = try Grid(cols: 1, rows: 1)
        incomeGrid.cells[0].text = "120"
        sheet.root.grid!.cells[0] = Cell(text: "Income", grid: incomeGrid)
        var expensesGrid = try Grid(cols: 1, rows: 1)
        expensesGrid.cells[0].text = "45"
        sheet.root.grid!.cells[1] = Cell(text: "Expenses", grid: expensesGrid)
        sheet.root.grid!.cells[2] = Cell(text: "=", type: 6)

        let names = TreeSheetsFormulas.availableNames(in: sheet, from: [2])
        var state = FormulaAutocompleteState(availableNames: names)

        // 1. Typing "=SU" shows function completions (`evaluator.h:467-487`), initially unselected (`macos.mm:79`)
        state.update(text: "=SU", caretUTF16: 3, isFocused: true, isComposing: false)
        XCTAssertTrue(state.isVisible)
        XCTAssertNil(state.selectedIndex)
        XCTAssertTrue(state.suggestions.contains("=SUM("))
        XCTAssertTrue(state.suggestions.contains("=SUBSTITUTE("))

        // Return without explicit Down/Up highlight does NOT hijack commit (`tsframe.h:2053-2055`)
        XCTAssertNil(state.accept(requireExplicitSelection: true, text: "=SU", caretUTF16: 3))

        // Down / Up wrap-around selection
        XCTAssertTrue(state.moveDown())
        XCTAssertEqual(state.selectedIndex, 0)
        XCTAssertTrue(state.moveUp())
        XCTAssertEqual(state.selectedIndex, state.suggestions.count - 1)
        XCTAssertTrue(state.moveDown())
        XCTAssertEqual(state.selectedIndex, 0)

        // Caret preservation when completing in the middle of a formula (`=SU + 10` with caret at 3)
        let sumIndex = try XCTUnwrap(state.suggestions.firstIndex(of: "=SUM("))
        let acceptedMid = try XCTUnwrap(state.accept(index: sumIndex, text: "=SU + 10", caretUTF16: 3))
        XCTAssertEqual(acceptedMid.text, "=SUM( + 10")
        XCTAssertEqual(acceptedMid.caretUTF16, 5)
        // Follow-up argument completions immediately populate inside `=SUM(` (`evaluator.h:440-465`)
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.suggestions.contains("=SUM(Income)"))
        XCTAssertTrue(state.suggestions.contains("=SUM(Expenses)"))

        // Accepting `=SUM(Inc` via Tab completes to `=SUM(Income)` and closes popup (no further completions after `)`)
        state.update(text: "=SUM(Inc", caretUTF16: 8, isFocused: true, isComposing: false)
        XCTAssertEqual(state.suggestions, ["=SUM(Income)"])
        let acceptedArg = try XCTUnwrap(state.accept(requireExplicitSelection: false, text: "=SUM(Inc", caretUTF16: 8))
        XCTAssertEqual(acceptedArg.text, "=SUM(Income)")
        XCTAssertEqual(acceptedArg.caretUTF16, 12)
        XCTAssertFalse(state.isVisible)

        // Two-stage Escape: 1st dismiss hides popup while keeping draft; 2nd dismiss returns false -> caller reverts
        state.update(text: "=S", caretUTF16: 2, isFocused: true, isComposing: false)
        XCTAssertTrue(state.isVisible)
        XCTAssertTrue(state.dismiss())
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.dismiss())

        // CJK IME composition (`hasMarkedText() == true`) hides suggestions and ignores navigation
        state.update(text: "=S", caretUTF16: 2, isFocused: true, isComposing: true)
        XCTAssertFalse(state.isVisible)
        XCTAssertFalse(state.moveDown())
        XCTAssertFalse(state.moveUp())
    }

    // MARK: - 2. LINK / LINKREV / LINKIMG / LINKIMGREV (`upstream/src/document.h:3851-3873`, `cell.h:677-699`, `grid.h:457-467`)

    func testLinkAndLinkImageParityWrappingStylePriorityUnfoldZoomAndStatusMessages() throws {
        // Part A: Empty text & missing image status messages (`document.h:3855-3869`)
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 4, rows: 1))
        doc.doc.root.grid!.cells[0].text = ""
        doc.doc.root.grid!.cells[1].text = "UniqueOnly"
        doc.doc.root.grid!.cells[2].text = "Target"
        doc.doc.root.grid!.cells[3].text = "Target"
        doc.doc.root.grid!.cells[3].style = TextStyleFlags.bold.rawValue

        func runLink(_ cmd: String) throws -> String {
            var msg = ""
            var opts = EditCommandOptions(message: { msg = $0 })
            try TreeSheetsEditCommands.execute(cmd, on: doc, options: &opts)
            return msg
        }

        // Empty cell -> "No text in this cell." (must NOT jump to another empty cell!)
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertEqual(try runLink("LINK"), "No text in this cell.")
        XCTAssertEqual(doc.onePath, [0])

        // No image -> "No image in this cell."
        XCTAssertEqual(try runLink("LINKIMG"), "No image in this cell.")
        XCTAssertEqual(doc.onePath, [0])

        // Unique text -> "No matching cell found!"
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertEqual(try runLink("LINK"), "No matching cell found!")
        XCTAssertEqual(doc.onePath, [1])

        // Part B: Style-difference priority (`cell.h:686-692`) & forward/reverse wrap
        var styleSheet = Sheet.makeEmpty(cols: 4, rows: 1)
        styleSheet.root.grid!.cells[0] = Cell(text: "Topic") // plain
        styleSheet.root.grid!.cells[1] = Cell(text: "Topic") // plain (same style as [0])
        styleSheet.root.grid!.cells[2] = Cell(text: "Topic")
        styleSheet.root.grid!.cells[2].style = TextStyleFlags.bold.rawValue // bold (different style!)
        styleSheet.root.grid!.cells[3] = Cell(text: "Topic") // plain
        let styleDoc = SheetDocument(doc: styleSheet)
        styleDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // From plain [0], `LINK` skips same-style [1] and jumps directly to differently-styled bold [2] (`cell.h:686-692`)!
        try TreeSheetsEditCommands.execute("LINK", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [2], "LINK must prefer differently-styled matching cell (`cell.h:686-692`)")

        // From bold [2], all plain cells ([3], [0], [1]) differ in style -> forward wraps [3] -> [0] -> [1], reverse goes backward
        try TreeSheetsEditCommands.execute("LINK", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [3])

        // Same-style wrap across [0], [1], [3] when no differently-styled cell exists:
        styleDoc.doc.root.grid!.cells[2].text = "Other"
        styleDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("LINK", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [1])
        try TreeSheetsEditCommands.execute("LINK", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [3])
        try TreeSheetsEditCommands.execute("LINK", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [0], "LINK must wrap around to first match")
        try TreeSheetsEditCommands.execute("LINKREV", on: styleDoc)
        XCTAssertEqual(styleDoc.onePath, [3], "LINKREV must wrap backward to last match")

        // Part C: Unfolding folded ancestor grid when jumping to a hidden match (`document.h:897-902`)
        var foldSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        foldSheet.root.grid!.cells[0] = Cell(text: "DeepKey")
        var subGrid = try Grid(cols: 1, rows: 1)
        subGrid.cells[0] = Cell(text: "DeepKey")
        subGrid.folded = true
        foldSheet.root.grid!.cells[1] = Cell(text: "Folder", grid: subGrid)
        let foldDoc = SheetDocument(doc: foldSheet)
        foldDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("LINK", on: foldDoc)
        XCTAssertEqual(foldDoc.onePath, [1, 0])
        XCTAssertEqual(foldDoc.doc.root.grid?.cells[1].grid?.folded, false, "LINK must unfold folded ancestor grids (`document.h:897-902`)")

        // Part D: `LINKIMG` / `LINKIMGREV` skips `-1` image cells & wraps forward/reverse (`document.h:3858-3872`)
        var imgSheet = Sheet.makeEmpty(cols: 4, rows: 1)
        let pngBytes = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
                             0x00, 0x00, 0x00, 0x10, 0x00, 0x00, 0x00, 0x10])
        imgSheet.images = [Picture(format: .png, scale: 1.0, bytes: pngBytes)]
        imgSheet.root.grid!.cells[0].image = 0
        imgSheet.root.grid!.cells[1].image = -1
        imgSheet.root.grid!.cells[2].image = 0
        imgSheet.root.grid!.cells[3].image = -1
        let imgDoc = SheetDocument(doc: imgSheet)
        imgDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("LINKIMG", on: imgDoc)
        XCTAssertEqual(imgDoc.onePath, [2])
        try TreeSheetsEditCommands.execute("LINKIMGREV", on: imgDoc)
        XCTAssertEqual(imgDoc.onePath, [0])
    }

    // MARK: - 3. URL Scheme Detection & Relative Local File Resolution (`upstream/src/text.h:173-180`, `document.h:1274-1293`)

    func testURLSchemeExtractionAndRelativeLocalFileResolution() {
        // `Text::HasURLScheme` (`text.h:173-180`)
        XCTAssertTrue(TreeSheetsRichText.hasURLScheme("https://treesheets.org"))
        XCTAssertTrue(TreeSheetsRichText.hasURLScheme("mailto:user@example.com"))
        XCTAssertTrue(TreeSheetsRichText.hasURLScheme("vscode://file/tmp/a"))
        XCTAssertTrue(TreeSheetsRichText.hasURLScheme("custom+v1.0-app:open"))
        XCTAssertFalse(TreeSheetsRichText.hasURLScheme("C:\\Users\\demo.txt"), "Single-letter drive prefix must not be treated as URL scheme")
        XCTAssertFalse(TreeSheetsRichText.hasURLScheme("notes/readme.md"))
        XCTAssertFalse(TreeSheetsRichText.hasURLScheme("123:invalid"))

        // URL extraction from cell text
        XCTAssertEqual(TreeSheetsRichText.extractURL(from: "Docs: https://treesheets.org/manual")?.absoluteString, "https://treesheets.org/manual")
        XCTAssertEqual(TreeSheetsRichText.extractURL(from: "See https://example.com/docs.")?.absoluteString, "https://example.com/docs")
        XCTAssertEqual(TreeSheetsRichText.extractURL(from: "www.example.org/guide")?.absoluteString, "https://www.example.org/guide")
        XCTAssertNil(TreeSheetsRichText.extractURL(from: "relative/file.txt"))

        // Relative path resolution against current `.cts` directory (`document.h:1274-1278`)
        let docURL = URL(fileURLWithPath: "/tmp/project/sheets/main.cts")
        let resolvedRel = TreeSheetsRichText.resolveLocalFileURL("../notes/todo.txt", relativeTo: docURL)
        XCTAssertEqual(resolvedRel?.path, "/tmp/project/notes/todo.txt")
        let resolvedAbs = TreeSheetsRichText.resolveLocalFileURL("/var/tmp/abs.pdf", relativeTo: docURL)
        XCTAssertEqual(resolvedAbs?.path, "/var/tmp/abs.pdf")
    }

    // MARK: - 4. End-to-End Headless App Test: Formula Autocomplete UI, BROWSE/BROWSEF & Full AppMenus Validation

    private final class AgentSession {
        let process: Process
        let socketPath: String
        let tokenPath: String
        let token: String
        private var nextID: Int = 1

        init(process: Process, socketPath: String, tokenPath: String, token: String) {
            self.process = process
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let idStr = "\(nextID)"
            nextID += 1
            var payload: [String: Any] = ["id": idStr, "token": token, "cmd": cmd]
            for (k, v) in extra { payload[k] = v }
            var framed = try JSONSerialization.data(withJSONObject: payload)
            framed.append(0x0a)

            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw NSError(domain: "Wave18Agent", code: Int(errno)) }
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
            guard rc == 0 else { throw NSError(domain: "Wave18Agent", code: Int(errno)) }

            try framed.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < framed.count {
                    let n = Darwin.write(fd, base.advanced(by: written), framed.count - written)
                    if n > 0 { written += n } else if errno != EINTR { throw NSError(domain: "Wave18Agent", code: Int(errno)) }
                }
            }

            var responseBytes = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    responseBytes.append(chunk, count: n)
                    if responseBytes.contains(0x0a) { break }
                } else if n == 0 {
                    break
                } else if errno != EINTR {
                    throw NSError(domain: "Wave18Agent", code: Int(errno))
                }
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any])
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            XCTAssertEqual(reply["ok"] as? Bool, true, "Command \(name) failed: \(reply["error"] ?? "")")
            return try XCTUnwrap(reply["result"] as? [String: Any])
        }

        func terminateAndWait() {
            if process.isRunning {
                process.terminate()
                process.waitUntilExit()
            }
            unlink(socketPath)
            unlink(tokenPath)
        }
    }

    private func locateTreeSheetsAppExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let buildBinDir = testBundleURL.deletingLastPathComponent()
        let direct = buildBinDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        for rel in [".build/debug/TreeSheetsApp", ".build/arm64-apple-macosx/debug/TreeSheetsApp", ".build/release/TreeSheetsApp"] {
            let candidate = repoRoot.appendingPathComponent(rel)
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        throw XCTSkip("TreeSheetsApp executable not found")
    }

    private func launchSession(userDataDir: URL, files: [URL] = []) throws -> AgentSession {
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let executable = try locateTreeSheetsAppExecutable()
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = ["--isolated", "--headless", "--agent", "--user-data-dir=\(userDataDir.path)"] + files.map(\.path)
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSock = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let expectedTok = expectedSock + ".token"
        let deadline = Date().addingTimeInterval(10.0)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: expectedSock) {
                let tok = try String(contentsOfFile: expectedTok, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                return AgentSession(process: proc, socketPath: expectedSock, tokenPath: expectedTok, token: tok)
            }
            usleep(20_000)
        }
        proc.terminate()
        XCTFail("Timed out waiting for agent socket at \(expectedSock)")
        throw NSError(domain: "Wave18Agent", code: -1)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty, id != "-" {
                    result[id] = item
                }
                if let children = item["items"] as? [[String: Any]] {
                    walk(children)
                }
            }
        }
        for top in menus {
            if let children = top["items"] as? [[String: Any]] {
                walk(children)
            }
        }
        return result
    }

    func testWave18EndToEndFormulaAutocompleteBrowseLinksAndFullMenuValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave18-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let subDir = tempDir.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let localNoteURL = subDir.appendingPathComponent("readme.txt")
        try "hello relative file".write(to: localNoteURL, atomically: true, encoding: .utf8)
        let linkedCTSURL = subDir.appendingPathComponent("child.cts")
        var linkedSheet = Sheet.makeEmpty(cols: 1, rows: 1)
        linkedSheet.root.grid!.cells[0].text = "OpenedRelativeCTS"
        try TreeSheetsCTS.writeCTS(linkedSheet).write(to: linkedCTSURL)

        let mainCTSURL = tempDir.appendingPathComponent("main.cts")
        var sheet = Sheet.makeEmpty(cols: 3, rows: 3)
        // [0] (0,0): Income grid (`100`, `50`) for live formula autocomplete
        var incomeGrid = try Grid(cols: 1, rows: 2)
        incomeGrid.cells[0].text = "100"
        incomeGrid.cells[1].text = "50"
        sheet.root.grid!.cells[0] = Cell(text: "Income", grid: incomeGrid)
        // [1] (1,0): target formula cell
        sheet.root.grid!.cells[1] = Cell(text: "Placeholder")
        // [2] (2,0): plain cell with URL in text
        sheet.root.grid!.cells[2] = Cell(text: "Docs: https://treesheets.org/manual")
        // [3] (0,1): relative file path to `linked/readme.txt`
        sheet.root.grid!.cells[3] = Cell(text: "linked/readme.txt")
        // [4] (1,1): relative `.cts` path `linked/child.cts`
        sheet.root.grid!.cells[4] = Cell(text: "linked/child.cts")
        // [5] (2,1): nonexistent file path
        sheet.root.grid!.cells[5] = Cell(text: "linked/does-not-exist.txt")
        // [6] (0,2): cell with embedded URL link
        sheet.root.grid!.cells[6] = Cell(
            text: "Visit Site",
            links: [TextLink(start: 0, length: 10, internalLink: false, target: "https://example.org/embedded")]
        )
        // [7] (1,2): cell with PNG image
        let pngData = Data([
            0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d,
            0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x08,
            0x08, 0x06, 0x00, 0x00, 0x00, 0xc4, 0x0f, 0xbe, 0x8b
        ])
        sheet.images = [Picture(format: .png, scale: 1.0, bytes: pngData)]
        sheet.root.grid!.cells[7] = Cell(text: "HasImg", image: 0)
        // [8] (2,2): plain empty cell
        sheet.root.grid!.cells[8] = Cell(text: "")
        try TreeSheetsCTS.writeCTS(sheet).write(to: mainCTSURL)

        let session = try launchSession(userDataDir: tempDir.appendingPathComponent("profile"), files: [mainCTSURL])
        defer { session.terminateAndWait() }
        _ = try session.command("lang:en")

        // 1. Live FormatInspectorView Formula Autocomplete probe (`upstream/src/tsframe.h:28-41, 1210-1252, 2017-2060`)
        _ = try session.command("selectCell", args: ["path": "1"])
        let acReply = try session.command("testFormulaAutocomplete")
        let acReport = try XCTUnwrap(acReply["formulaAutocompleteReport"] as? [String: Any])
        XCTAssertEqual(acReport["foundFormulaField"] as? Bool, true)
        XCTAssertEqual(acReport["downHandled"] as? Bool, true)
        XCTAssertEqual(acReport["tabHandled"] as? Bool, true)
        XCTAssertEqual(acReport["afterFirstTabText"] as? String, "=SUM(")
        XCTAssertEqual(acReport["afterFirstTabCaret"] as? Int, 5)
        XCTAssertEqual(acReport["stillInFormulaAfterTab"] as? Bool, true)
        XCTAssertEqual(acReport["afterArgTabText"] as? String, "=SUM(Income)")
        XCTAssertEqual(acReport["afterArgTabCaret"] as? Int, 12)
        XCTAssertEqual(acReport["afterFirstEscText"] as? String, "=S")
        XCTAssertEqual(acReport["canvasFocusedAfterFirstEsc"] as? Bool, false)
        XCTAssertEqual(acReport["canvasFocusedAfterSecondEsc"] as? Bool, true)
        XCTAssertEqual(acReport["imeHasMarkedTextBlocksIntercept"] as? Bool, true)
        XCTAssertEqual(acReport["committedText"] as? String, "=SUM(Income)")
        XCTAssertEqual(acReport["committedType"] as? Int, 6)
        XCTAssertEqual(acReport["canvasFocusedAfterCommit"] as? Bool, true)
        XCTAssertEqual(acReply["displayText"] as? String, "150")

        // 2. BROWSE & BROWSEF parity (`upstream/src/document.h:1274-1293, 3731-3772`)
        // 2a. Embedded URL hyperlink in [6]
        _ = try session.command("selectCell", args: ["path": "6"])
        let browseEmbedded = try session.command("BROWSE")
        XCTAssertEqual(browseEmbedded["lastOpenedLinks"] as? [String], ["https://example.org/embedded"])

        // 2b. Plain URL inside cell text [2]
        _ = try session.command("selectCell", args: ["path": "2"])
        let browseTextURL = try session.command("BROWSE")
        XCTAssertEqual(browseTextURL["lastOpenedLinks"] as? [String], ["https://treesheets.org/manual"])

        // 2c. Relative local file path in [3] resolved against `main.cts`'s directory
        _ = try session.command("selectCell", args: ["path": "3"])
        let browseRelFile = try session.command("BROWSEF")
        XCTAssertEqual(browseRelFile["lastOpenedLinks"] as? [String], [localNoteURL.standardizedFileURL.absoluteString])

        // 2d. Nonexistent file in [5] reports `"At least one file could not be opened."` (`document.h:3766`)
        _ = try session.command("selectCell", args: ["path": "5"])
        let browseMissing = try session.command("BROWSEF")
        XCTAssertEqual(browseMissing["statusMessage"] as? String, "At least one file could not be opened.")

        // 2e. Relative `.cts` file in [4] opens in-app!
        _ = try session.command("selectCell", args: ["path": "4"])
        let browseRelCTS = try session.command("BROWSEF")
        XCTAssertEqual(browseRelCTS["openCount"] as? Int, 2)
        XCTAssertEqual(browseRelCTS["documentName"] as? String, "child.cts")
        // Switch back to `main.cts`
        _ = try session.command("activateTab", args: ["path": mainCTSURL.path])

        // 3. Full `AppMenus.swift` validation, checkmarks, tri-state & option toggles (`upstream/src/tsframe.h`)
        // 3a. Single cell [0] has subgrid, no image; UNDO enabled after formula commit, REDO disabled
        _ = try session.command("selectCell", args: ["path": "0"])
        var menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["UNDO"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["REDO"]?["enabled"] as? Bool, false)
        XCTAssertEqual(menus["CUT"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["COPY"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["PASTE"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["DELGRID"]?["enabled"] as? Bool, true, "[0] has subgrid -> DELGRID enabled")
        XCTAssertEqual(menus["COLLAPSE"]?["enabled"] as? Bool, false, "1x1 selection -> COLLAPSE disabled")
        XCTAssertEqual(menus["SORT"]?["enabled"] as? Bool, false, "1x1 selection -> SORT disabled")
        XCTAssertEqual(menus["SORTD"]?["enabled"] as? Bool, false)
        XCTAssertEqual(menus["IMAGER"]?["enabled"] as? Bool, false, "[0] has no image -> IMAGER disabled")
        XCTAssertEqual(menus["FILTEROFF"]?["enabled"] as? Bool, false, "No active filter -> FILTEROFF disabled")
        XCTAssertEqual(menus["MARKDATA"]?["checked"] as? Bool, true)
        XCTAssertEqual(menus["MARKFORMULA"]?["checked"] as? Bool, false)

        // 3b. Single cell [2] has NO subgrid -> DELGRID disabled; [7] has image -> IMAGER & LINKIMG enabled; [8] empty -> LINK disabled
        _ = try session.command("selectCell", args: ["path": "2"])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["DELGRID"]?["enabled"] as? Bool, false, "Cell without subgrid -> DELGRID disabled")

        _ = try session.command("selectCell", args: ["path": "7"])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["IMAGER"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["LINKIMG"]?["enabled"] as? Bool, true)

        _ = try session.command("selectCell", args: ["path": "8"])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["LINK"]?["enabled"] as? Bool, false, "Empty cell -> LINK disabled")

        // 3c. Multi-cell selection [0..1] (1x2 horizontal, cell [0]=DATA, cell [1]=FORMULA) -> COLLAPSE enabled,
        //     BROWSE enabled, MARKDATA & MARKFORMULA `.mixed`, MARKCODE `.off`!
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("ALIGNLEFT")
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("ALIGNCENTER")
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["COLLAPSE"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["BROWSE"]?["enabled"] as? Bool, true, "BROWSE enabled on multi-cell selection (`document.h:3743`)")
        XCTAssertEqual(menus["BROWSEF"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["MARKDATA"]?["mixed"] as? Bool, true)
        XCTAssertEqual(menus["MARKFORMULA"]?["mixed"] as? Bool, true)
        XCTAssertEqual(menus["MARKCODE"]?["mixed"] as? Bool, false)
        XCTAssertEqual(menus["MARKCODE"]?["checked"] as? Bool, false)
        // Mixed alignment: ONLY present alignments (`ALIGNLEFT`, `ALIGNCENTER`) are `.mixed`, absent ones (`ALIGNAUTO`, `ALIGNRIGHT`) are `.off`!
        XCTAssertEqual(menus["ALIGNLEFT"]?["mixed"] as? Bool, true)
        XCTAssertEqual(menus["ALIGNCENTER"]?["mixed"] as? Bool, true)
        XCTAssertEqual(menus["ALIGNAUTO"]?["mixed"] as? Bool, false)
        XCTAssertEqual(menus["ALIGNRIGHT"]?["mixed"] as? Bool, false)

        // 3d. 1x2 vertical selection -> SORT & SORTD enabled; thin selection -> SORT & SORTD disabled!
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 2])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["SORT"]?["enabled"] as? Bool, true)
        XCTAssertEqual(menus["SORTD"]?["enabled"] as? Bool, true)

        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 0, "h": 2])
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["SORT"]?["enabled"] as? Bool, false, "Thin vertical selection must NOT enable SORT")
        XCTAssertEqual(menus["SORTD"]?["enabled"] as? Bool, false)

        // 3e. Radio groups: `ROUND0..6`, `AUTOEXPORT_HTML_*` + `AUTOEXPORT_PDF`, `BORD0..5`, `DEFAULTIMAGE_PNG/JPEG`
        _ = try session.command("ROUND4")
        _ = try session.command("AUTOEXPORT_HTML_WITH_IMAGES")
        _ = try session.command("AUTOEXPORT_PDF")
        _ = try session.command("BORD3")
        _ = try session.command("DEFAULTIMAGE_JPEG")
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        for r in 0...6 {
            XCTAssertEqual(menus["ROUND\(r)"]?["checked"] as? Bool, r == 4, "ROUND\(r) radio state")
        }
        XCTAssertEqual(menus["AUTOEXPORT_HTML_NONE"]?["checked"] as? Bool, false)
        XCTAssertEqual(menus["AUTOEXPORT_HTML_WITH_IMAGES"]?["checked"] as? Bool, true)
        XCTAssertEqual(menus["AUTOEXPORT_HTML_WITHOUT_IMAGES"]?["checked"] as? Bool, false)
        XCTAssertEqual(menus["AUTOEXPORT_PDF"]?["checked"] as? Bool, true)
        for b in 0...5 {
            XCTAssertEqual(menus["BORD\(b)"]?["checked"] as? Bool, b == 3, "BORD\(b) border state")
        }
        XCTAssertEqual(menus["DEFAULTIMAGE_PNG"]?["checked"] as? Bool, false)
        XCTAssertEqual(menus["DEFAULTIMAGE_JPEG"]?["checked"] as? Bool, true)

        // 3f. Option toggles reflect live state before & after toggling
        let optionToggles = [
            "HOVERSHADOW", "CENTERED", "THINSELC", "SHRINKTEXT", "FASTRENDER",
            "INNERBORDERCOLOR", "INVERTRENDER", "SCALED", "CASESENSITIVESEARCH",
            "RESTRICTVIEW", "MAKEBAKS", "AUTOSAVE", "FSWATCH", "SAVEDISMISS",
            "MINCLOSE", "STARTMINIMIZED", "GLOBALKEY", "TOTRAY", "SINGLETRAY",
            "SHOWTBAR", "SHOWSBAR", "BOTTOMTABS", "ZOOMSCR", "HOVERZOOM", "FLATCOPY"
        ]
        let beforeToggles = menus
        for opt in optionToggles {
            let wasChecked = try XCTUnwrap(beforeToggles[opt]?["checked"] as? Bool, "Missing menu item \(opt)")
            _ = try session.command(opt)
            let afterOne = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
            XCTAssertEqual(afterOne[opt]?["checked"] as? Bool, !wasChecked, "Menu checkmark for \(opt) must flip on toggle")
            // Restore original state
            _ = try session.command(opt)
        }

        // `DEFAULTJPEG` alias toggles `DEFAULTIMAGE_JPEG` / `DEFAULTIMAGE_PNG`
        _ = try session.command("DEFAULTJPEG")
        let afterDefaultJPEG = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(afterDefaultJPEG["DEFAULTIMAGE_JPEG"]?["checked"] as? Bool, false)
        XCTAssertEqual(afterDefaultJPEG["DEFAULTIMAGE_PNG"]?["checked"] as? Bool, true)

        // 3g. Filter active -> FILTEROFF enabled
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("FILTERBYTEXT")
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["FILTEROFF"]?["enabled"] as? Bool, true, "Active filter must enable FILTEROFF")
        _ = try session.command("FILTEROFF")
        menus = flattenMenus((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertEqual(menus["FILTEROFF"]?["enabled"] as? Bool, false, "Clearing filter must disable FILTEROFF")
    }
}
