import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 37 regression & E2E suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_COLLAPSE` exact C++ `NoThin()` + `!fc->HasContent() && ct.IsEmpty()` guard (`upstream/src/document.h:3158-3185`, `cell.h:80-84`).
/// 2. `A_DELGRID` exact C++ `NoGrid()` on thin and non-subgrid selections with zero undo/dirty (`upstream/src/document.h:3611-3624`).
/// 3. `A_LINK*` & `A_FILTERBYCELLBG`/`TEXT`/`STYLE` exact C++ `NoSel()` vs `OneCell()` (`upstream/src/document.h:3047, 3845-3873, 3952-3969`).
/// 4. `A_HSWAP` & `A_HIFY` exact C++ error messages, localization (`zh_CN` & `zh_TW`), and zero-undo invariants (`upstream/src/document.h:3806-3842, 3931-3949`).
/// 5. `A_IMAGER` thin-selection & no-image zero-undo hygiene + non-recursive direct clearing (`upstream/src/document.h:3469-3476`, `grid.h:1559`).
/// 6. `A_ABOUT` exact C++ metadata, upstream attribution, libraries/vscode-icons attribution, localization, and headless inspection (`upstream/src/document.h:2619-2642`).
final class Wave37UpstreamCppParityTests: XCTestCase {

    // MARK: - Helpers

    private func makePNG(width: Int, height: Int, r: UInt8 = 60, g: UInt8 = 150, b: UInt8 = 230) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for idx in 0..<(width * height) {
            bytes[idx * 4 + 0] = r
            bytes[idx * 4 + 1] = g
            bytes[idx * 4 + 2] = b
            bytes[idx * 4 + 3] = 255
        }
        let rgba = try RGBAPixelBuffer(width: width, height: height, data: bytes)
        return try TreeSheetsImageResampler.encode(rgba, format: .png)
    }

    private func runEdit(_ cmd: String, on doc: SheetDocument) throws {
        var opts = EditCommandOptions()
        try TreeSheetsEditCommands.execute(cmd, on: doc, options: &opts)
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

    private func launchHeadlessSession(userDataDir: URL) throws -> RunningWorkbenchSession {
        let appURL = try builtAppBinaryURL()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointFile = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = appURL
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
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
        let sock = try XCTUnwrap(socketPath, "Timed out waiting for agent socket")
        let tokPath = sock + ".token"
        let token = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: tokPath, token: token)
    }

    // MARK: - 1. A_COLLAPSE Exact NoThin() & !fc->HasContent() && ct.IsEmpty() Guard

    func testCollapseNoThinAndHasContentGuardParityCore() throws {
        let png = try makePNG(width: 12, height: 12)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        d.doc.images = [Picture(format: .png, scale: 1.0, bytes: png)]
        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 1A. Missing selection -> exact C++ NoSel()
        d.choose(nil)
        XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 1B. Thin selections (horizontal & vertical) -> exact C++ NoThin() (`document.h:3159`)
        for thinSel in [
            GridSelection(grid: [], x: 0, y: 1, w: 2, h: 0),
            GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1)
        ] {
            d.choose(thinSel)
            XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation doesn't work on thin selections.")
            }
        }
        XCTAssertEqual(d.revision, baseRev)
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 1C. Single cell -> exact C++ "More than one cell must be selected." (`document.h:3160-3162`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "More than one cell must be selected.")
        }
        XCTAssertEqual(d.revision, baseRev)

        // 1D. `fc` empty & sibling has ONLY an image (`text == ""`, `image == 0`):
        //     `!fc->HasContent() && ct.IsEmpty()` -> must throw `"There is no content to collapse."` without wiping sibling image!
        d.doc.root.grid![1, 0].image = 0
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "There is no content to collapse.")
        }
        XCTAssertEqual(d.doc.root.grid?.cols, 3)
        XCTAssertEqual(d.doc.root.grid?[1, 0].image, 0, "Failed COLLAPSE must not destroy sibling image")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 1E. `fc` empty & sibling has ONLY a note (`text == ""`, `note == "memo"`):
        //     `!fc->HasContent() && ct.IsEmpty()` -> must throw `"There is no content to collapse."`!
        d.doc.root.grid![1, 0].image = -1
        d.doc.root.grid![1, 0].note = "sibling-note"
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "There is no content to collapse.")
        }
        XCTAssertEqual(d.doc.root.grid?[1, 0].note, "sibling-note")
        XCTAssertFalse(d.canUndo)

        // 1F. `fc` itself has ONLY a note (`HasContent() == HasHeader() || grid` -> false!) & sibling empty -> must reject!
        d.doc.root.grid![0, 0].note = "fc-note"
        d.doc.root.grid![1, 0].note = ""
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        XCTAssertThrowsError(try runEdit("COLLAPSE", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "There is no content to collapse.")
        }
        XCTAssertFalse(d.canUndo)

        // 1G. `fc` has an empty subgrid (`fc->HasContent() == true` because `grid != nil`) & sibling empty -> collapses!
        let subDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        subDoc.doc.root.grid![0, 0].grid = try Grid(cols: 1, rows: 1)
        subDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runEdit("COLLAPSE", on: subDoc)
        XCTAssertEqual(subDoc.doc.root.grid?.cols, 1, "COLLAPSE must succeed when fc has a subgrid (HasContent() == true)")
        XCTAssertNotNil(subDoc.doc.root.grid?[0, 0].grid, "COLLAPSE must preserve fc's subgrid")
        XCTAssertEqual(subDoc.doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))

        // 1H. `fc` has an image (`fc->HasContent() == true`) & sibling empty -> collapses and preserves `fc.image`!
        let imgDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        imgDoc.doc.images = [Picture(format: .png, scale: 1.0, bytes: png)]
        imgDoc.doc.root.grid![0, 0].image = 0
        imgDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runEdit("COLLAPSE", on: imgDoc)
        XCTAssertEqual(imgDoc.doc.root.grid?.cols, 1)
        XCTAssertEqual(imgDoc.doc.root.grid?[0, 0].image, 0)

        // 1I. `fc` rich-text + sibling text + sibling subgrid text -> preserves runs, appends recursively, undoes cleanly
        let richDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        richDoc.doc.root.grid![0, 0].text = "Lead"
        richDoc.doc.root.grid![0, 0].runs = [TextRun(start: 0, length: 4, style: TextStyleFlags.bold.rawValue)]
        richDoc.doc.root.grid![1, 0].text = "Body"
        var nested = try Grid(cols: 1, rows: 1)
        nested.cells[0].text = "Nested"
        richDoc.doc.root.grid![1, 0].grid = nested
        richDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runEdit("COLLAPSE", on: richDoc)
        XCTAssertEqual(richDoc.doc.root.grid?.cols, 1)
        XCTAssertEqual(richDoc.doc.root.grid?[0, 0].text, "Lead Body Nested")
        XCTAssertEqual(richDoc.doc.root.grid?[0, 0].runs.first?.style, TextStyleFlags.bold.rawValue)
        richDoc.undo()
        XCTAssertEqual(richDoc.doc.root.grid?.cols, 2)
        XCTAssertEqual(richDoc.doc.root.grid?[1, 0].grid?.cells[0].text, "Nested")
    }

    // MARK: - 2. A_DELGRID Exact C++ NoGrid() & Zero-Undo Parity

    func testDelGridExactNoGridAndZeroUndoParityCore() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.doc.root.grid![0, 0].text = "Alpha"
        d.doc.root.grid![1, 0].text = "Beta"
        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 2A. Missing selection -> exact C++ NoSel()
        d.choose(nil)
        XCTAssertThrowsError(try runEdit("DELGRID", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }

        // 2B. Thin selection -> exact C++ NoGrid() (`document.h:3612-3615`)
        d.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        XCTAssertThrowsError(try runEdit("DELGRID", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
        }

        // 2C. Single & multi-cell selection with no subgrids -> exact C++ NoGrid()
        for sel in [
            GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1),
            GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1)
        ] {
            d.choose(sel)
            XCTAssertThrowsError(try runEdit("DELGRID", on: d)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
            }
        }
        XCTAssertEqual(d.revision, baseRev, "Failing DELGRID must push zero undo snapshots")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 2D. Multi-cell selection where one cell has a subgrid -> removes subgrid & undoes atomically
        d.doc.root.grid![1, 0].grid = try Grid(cols: 1, rows: 2)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
        try runEdit("DELGRID", on: d)
        XCTAssertNil(d.doc.root.grid?[1, 0].grid)
        d.undo()
        XCTAssertEqual(d.doc.root.grid?[1, 0].grid?.rows, 2)
    }

    // MARK: - 3. A_LINK* & A_FILTERBYCELLBG/TEXT/STYLE Exact C++ NoSel() vs OneCell()

    func testLinkAndFilterByCellOneCellAndNoSelParityCore() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        d.doc.root.grid![0, 0].text = "Match"
        d.doc.root.grid![0, 0].background = 0xffeeaa
        d.doc.root.grid![0, 0].style = TextStyleFlags.bold.rawValue
        d.doc.root.grid![1, 0].text = "Other"
        d.doc.root.grid![0, 1].text = "Match"
        d.doc.root.grid![0, 1].background = 0xffeeaa
        d.doc.root.grid![0, 1].style = TextStyleFlags.bold.rawValue
        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 3A. LINK / LINKREV / LINKIMG / LINKIMGREV on missing, thin, and multi-cell selections
        for cmd in ["LINK", "LINKREV", "LINKIMG", "LINKIMGREV"] {
            d.choose(nil)
            XCTAssertThrowsError(try runEdit(cmd, on: d)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation requires a selection.", "\(cmd) with nil selection must throw NoSel()")
            }
            for nonSingle in [
                GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0),
                GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1)
            ] {
                d.choose(nonSingle)
                XCTAssertThrowsError(try runEdit(cmd, on: d)) { err in
                    XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.", "\(cmd) on non-single selection must throw OneCell()")
                }
            }
        }
        XCTAssertEqual(d.revision, baseRev)
        XCTAssertFalse(d.canUndo)

        // 3B. FILTERBYCELLBG / FILTERBYTEXT / FILTERBYSTYLE on nil (NoSel), thin (OneCell), and multi-cell (OneCell)
        try d.applyFilter(.search(term: "Other", caseSensitive: true))
        let priorFilter: Set<CellPath> = [[1]]
        XCTAssertEqual(d.filtered, priorFilter)
        let filterKinds: [FilterKind] = [.byCellBackground, .byCellText, .byCellStyle]
        for kind in filterKinds {
            d.choose(nil)
            XCTAssertThrowsError(try d.applyFilter(kind)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation requires a selection.", "\(kind) with nil selection must throw NoSel()")
            }
            XCTAssertEqual(d.filtered, priorFilter, "Failed filter must preserve prior active filter")

            for nonSingle in [
                GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0),
                GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1)
            ] {
                d.choose(nonSingle)
                XCTAssertThrowsError(try d.applyFilter(kind)) { err in
                    XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.", "\(kind) on non-single selection must throw OneCell()")
                }
                XCTAssertEqual(d.filtered, priorFilter)
            }
        }
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // Single cell succeeds for all three filter kinds
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        for kind in filterKinds {
            try d.applyFilter(kind)
            XCTAssertEqual(d.filtered, Set([[0], [2]]))
        }
    }

    // MARK: - 4. A_HSWAP & A_HIFY Exact C++ Error Messages & Zero-Undo Invariants

    func testHSwapAndHifyExactCppErrorMessagesAndZeroUndoParityCore() throws {
        // 4A. HIFY error messages (`document.h:3806-3814`)
        let hifyDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        hifyDoc.doc.root.grid![0, 0].text = "A"
        hifyDoc.doc.root.grid![0, 0].grid = try Grid(cols: 1, rows: 1)
        hifyDoc.markWritten(hifyDoc.saveVersion, recovery: false)
        let hifyBaseRev = hifyDoc.revision

        hifyDoc.choose(nil)
        XCTAssertThrowsError(try runEdit("HIFY", on: hifyDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }
        // Partial non-whole-grid multi-cell & thin selection -> OneCell()
        for badSel in [
            GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1),
            GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0)
        ] {
            hifyDoc.choose(badSel)
            XCTAssertThrowsError(try runEdit("HIFY", on: hifyDoc)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
            }
        }
        // Single cell with no subgrid -> NoGrid()
        hifyDoc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("HIFY", on: hifyDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a cell that contains a grid.")
        }
        // Whole grid containing a cell with a sub-grid -> exact C++ IsTable() message
        hifyDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2))
        XCTAssertThrowsError(try runEdit("HIFY", on: hifyDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Selected grid is not a table: cells must not already have sub-grids.")
        }
        XCTAssertEqual(hifyDoc.revision, hifyBaseRev)
        XCTAssertFalse(hifyDoc.canUndo)
        XCTAssertFalse(hifyDoc.dirty)

        // 1-column grid whose cell has a sub-grid also hits C++ IsTable() message first!
        let oneColSubDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 2))
        oneColSubDoc.doc.root.grid![0, 0].grid = try Grid(cols: 1, rows: 1)
        oneColSubDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 2))
        XCTAssertThrowsError(try runEdit("HIFY", on: oneColSubDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Selected grid is not a table: cells must not already have sub-grids.")
        }

        // 4B. HSWAP exact C++ error messages (`document.h:3845, 3931-3949`)
        let hswapDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        var child2x2 = try Grid(cols: 2, rows: 2)
        child2x2[0, 0].text = "Child"
        hswapDoc.doc.root.grid![0, 0].text = "RootA"
        hswapDoc.doc.root.grid![0, 0].grid = child2x2
        hswapDoc.markWritten(hswapDoc.saveVersion, recovery: false)
        let hswapBaseRev = hswapDoc.revision

        // Missing selection -> NoSel()
        hswapDoc.choose(nil)
        XCTAssertThrowsError(try runEdit("HSWAP", on: hswapDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }
        // Thin & multi-cell selection -> exact C++ OneCell()
        for nonSingle in [
            GridSelection(grid: [0], x: 0, y: 1, w: 1, h: 0),
            GridSelection(grid: [0], x: 0, y: 0, w: 2, h: 1)
        ] {
            hswapDoc.choose(nonSingle)
            XCTAssertThrowsError(try runEdit("HSWAP", on: hswapDoc)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation works on a single selected cell only.")
            }
        }
        // Top-level cell (`pp == nil`) -> "Cannot move this cell up in the hierarchy."
        hswapDoc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("HSWAP", on: hswapDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Cannot move this cell up in the hierarchy.")
        }
        // Empty cell text -> "Can only swap a cell that has text."
        hswapDoc.choose(GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("HSWAP", on: hswapDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Can only swap a cell that has text.")
        }
        // Grandparent is 2x2 -> "Can only move this cell into a Nx1 or 1xN grid."
        hswapDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("HSWAP", on: hswapDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Can only move this cell into a Nx1 or 1xN grid.")
        }
        XCTAssertEqual(hswapDoc.revision, hswapBaseRev)
        XCTAssertFalse(hswapDoc.canUndo)
        XCTAssertFalse(hswapDoc.dirty)

        // Grandparent is 1x2, parent is 2x2 -> "Can only move this cell from a Nx1 or 1xN grid."
        let from2dDoc = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 2))
        from2dDoc.doc.root.grid![0, 0].text = "Parent"
        from2dDoc.doc.root.grid![0, 0].grid = child2x2
        from2dDoc.markWritten(from2dDoc.saveVersion, recovery: false)
        from2dDoc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertThrowsError(try runEdit("HSWAP", on: from2dDoc)) { err in
            XCTAssertEqual(err.localizedDescription, "Can only move this cell from a Nx1 or 1xN grid.")
        }
        XCTAssertFalse(from2dDoc.canUndo)
        XCTAssertFalse(from2dDoc.dirty)
    }

    // MARK: - 5. A_IMAGER Thin-Selection & No-Image Zero-Undo Hygiene

    func testImageRemoveHygieneAndNonRecursiveParityCore() throws {
        let png = try makePNG(width: 16, height: 16)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.doc.images = [Picture(format: .png, scale: 1.0, bytes: png)]

        // Cell [0]: NO direct image, but its subgrid HAS an image
        var sub0 = try Grid(cols: 1, rows: 1)
        sub0.cells[0].image = 0
        d.doc.root.grid![0, 0].text = "NoDirectImage"
        d.doc.root.grid![0, 0].grid = sub0

        // Cell [1]: HAS a direct image AND its subgrid ALSO has an image
        var sub1 = try Grid(cols: 1, rows: 1)
        sub1.cells[0].image = 0
        d.doc.root.grid![1, 0].image = 0
        d.doc.root.grid![1, 0].grid = sub1

        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 5A. Missing selection -> exact C++ NoSel()
        d.choose(nil)
        XCTAssertThrowsError(try runEdit("IMAGER", on: d)) { err in
            XCTAssertEqual(err.localizedDescription, "This operation requires a selection.")
        }

        // 5B. Thin selection -> clean no-op (no error, zero undo, zero dirty) matching C++ `foreachcellinsel`
        d.choose(GridSelection(grid: [], x: 0, y: 1, w: 2, h: 0))
        try runEdit("IMAGER", on: d)
        XCTAssertEqual(d.revision, baseRev, "IMAGER on thin selection must push zero undo")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 5C. Cell [0] has no direct image (only nested subgrid image) -> clean no-op, zero undo, subgrid preserved!
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try runEdit("IMAGER", on: d)
        XCTAssertEqual(d.revision, baseRev, "IMAGER when no direct selected cell has an image must push zero undo")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)
        XCTAssertEqual(d.doc.root.grid?[0, 0].grid?.cells[0].image, 0, "Nested subgrid image must stay intact")

        // 5D. Cell [1] has a direct image -> clears direct image non-recursively, preserves nested subgrid image, 1 undo!
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        try runEdit("IMAGER", on: d)
        XCTAssertEqual(d.doc.root.grid?[1, 0].image, -1)
        XCTAssertEqual(d.doc.root.grid?[1, 0].grid?.cells[0].image, 0, "IMAGER must clear non-recursively (grid.h:1559)")
        XCTAssertTrue(d.canUndo)
        d.undo()
        XCTAssertEqual(d.doc.root.grid?[1, 0].image, 0)
        XCTAssertFalse(d.dirty)
    }

    // MARK: - 6. Headless E2E: Localized Error Messages (en / zh-Hans / zh-Hant) & A_ABOUT Metadata

    func testHeadlessE2EWave37LocalizationAndAboutMetadataParity() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave37-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir.appendingPathComponent("userdata", isDirectory: true))
        defer { session.stop() }

        // 6A. `ABOUT` in English (`upstream/src/document.h:2619-2642`)
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let aboutENState = try session.command("ABOUT")
        XCTAssertEqual(aboutENState["statusMessage"] as? String, "")
        let aboutEN = try XCTUnwrap(aboutENState["activeDialog"] as? [String: Any], "ABOUT must open inspectable dialog")
        XCTAssertEqual(aboutEN["kind"] as? String, "about")
        XCTAssertEqual(aboutEN["title"] as? String, "About TreeSheets")
        XCTAssertEqual(aboutEN["name"] as? String, "TreeSheets")
        XCTAssertEqual(aboutEN["version"] as? String, "2.24.14")
        XCTAssertEqual(aboutEN["copyright"] as? String, "(C) 2026 Wouter van Oortmerssen and Tobias Predel")
        XCTAssertEqual(aboutEN["tagline"] as? String, "The Free Form Hierarchical Information Organizer")
        XCTAssertEqual(aboutEN["usesLabel"] as? String, "Uses")
        let libs = try XCTUnwrap(aboutEN["libraries"] as? [String])
        XCTAssertTrue(libs.contains(where: { $0.contains("Swift") && $0.contains("Metal") }))
        XCTAssertTrue(libs.contains("Lobster (Apache License 2.0)"))
        XCTAssertTrue(libs.contains("Monocypher (BSD 2-Clause License)"))
        let iconsAttrEN = try XCTUnwrap(aboutEN["iconsAttribution"] as? String)
        XCTAssertTrue(iconsAttrEN.contains("Some icons are based on vscode-icons by Microsoft (CC BY 4.0):"))
        XCTAssertTrue(iconsAttrEN.contains("https://github.com/microsoft/vscode-icons"))
        XCTAssertTrue(iconsAttrEN.contains("https://creativecommons.org/licenses/by/4.0/"))
        let descEN = try XCTUnwrap(aboutEN["description"] as? String)
        XCTAssertTrue(descEN.contains("The Free Form Hierarchical Information Organizer"))
        XCTAssertTrue(descEN.contains("Uses:"))
        let closedAbout = try session.command("cancelActiveDialog")
        XCTAssertTrue(closedAbout["activeDialog"] is NSNull)

        // 6B. `ABOUT` & all Wave 37 command guards localized in `zh-Hans` (`zh_CN`)
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let aboutCNState = try session.command("ABOUT")
        let aboutCN = try XCTUnwrap(aboutCNState["activeDialog"] as? [String: Any])
        XCTAssertEqual(aboutCN["title"] as? String, "关于 TreeSheets")
        XCTAssertEqual(aboutCN["copyright"] as? String, "(C) 2026 Wouter van Oortmerssen and Tobias Predel")
        XCTAssertEqual(aboutCN["tagline"] as? String, "自由形态层级信息整理工具")
        XCTAssertEqual(aboutCN["usesLabel"] as? String, "使用")
        let iconsAttrCN = try XCTUnwrap(aboutCN["iconsAttribution"] as? String)
        XCTAssertTrue(iconsAttrCN.contains("部分图标基于 Microsoft 的 vscode-icons（CC BY 4.0）："))
        _ = try session.command("cancelActiveDialog")

        // Create a fresh 2x2 sheet to verify zero-undo & exact zh_CN guard messages
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        let initialState = try session.command("getState")
        XCTAssertEqual(initialState["canUndo"] as? Bool, false)
        XCTAssertEqual(initialState["dirty"] as? Bool, false)

        // Thin selection: COLLAPSE -> NoThin, DELGRID -> NoGrid, LINK -> OneCell, FILTERBYCELLBG -> OneCell, IMAGER -> clean no-op
        _ = try session.command("selectCell", args: ["x": 0, "y": 1, "w": 2, "h": 0])
        XCTAssertEqual((try session.command("COLLAPSE"))["statusMessage"] as? String, "此操作不适用于细长选择区。")
        XCTAssertEqual((try session.command("DELGRID"))["statusMessage"] as? String, "此操作要求单元格包含一个网格。")
        XCTAssertEqual((try session.command("LINK"))["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")
        XCTAssertEqual((try session.command("FILTERBYCELLBG"))["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")
        XCTAssertEqual((try session.command("HSWAP"))["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")
        let afterThinImageR = try session.command("IMAGER")
        XCTAssertEqual(afterThinImageR["statusMessage"] as? String, "")
        XCTAssertEqual(afterThinImageR["canUndo"] as? Bool, false, "Failing guards + thin IMAGER must push zero undo")
        XCTAssertEqual(afterThinImageR["dirty"] as? Bool, false, "Failing guards + thin IMAGER must not dirty document")

        // Single empty cell: COLLAPSE -> More than one cell; DELGRID -> NoGrid; HSWAP -> Cannot move up; IMAGER -> clean no-op
        _ = try session.command("selectCell", args: ["path": "0"])
        XCTAssertEqual((try session.command("COLLAPSE"))["statusMessage"] as? String, "必须选择多个单元格。")
        XCTAssertEqual((try session.command("DELGRID"))["statusMessage"] as? String, "此操作要求单元格包含一个网格。")
        XCTAssertEqual((try session.command("HSWAP"))["statusMessage"] as? String, "无法在层级中上移此单元格。")
        let afterNoImgImageR = try session.command("IMAGER")
        XCTAssertEqual(afterNoImgImageR["statusMessage"] as? String, "")
        XCTAssertEqual(afterNoImgImageR["canUndo"] as? Bool, false)
        XCTAssertEqual(afterNoImgImageR["dirty"] as? Bool, false)

        // Multi-cell empty selection: COLLAPSE -> There is no content to collapse; FILTERBYTEXT/STYLE -> OneCell
        _ = try session.command("SELECTALL")
        XCTAssertEqual((try session.command("COLLAPSE"))["statusMessage"] as? String, "没有可折叠的内容。")
        XCTAssertEqual((try session.command("FILTERBYTEXT"))["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")
        XCTAssertEqual((try session.command("FILTERBYSTYLE"))["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")

        // Create a subgrid in cell [0], select all root grid, then run HIFY -> exact zh_CN IsTable() message
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("ENTERGRID")
        _ = try session.command("selectCell", args: ["path": "0"])
        _ = try session.command("SELECTALL")
        XCTAssertEqual(
            (try session.command("HIFY"))["statusMessage"] as? String,
            "所选网格不是表格：单元格不能已有子网格。"
        )

        // 6C. Spot-check `zh-Hant` (`zh_TW`) localization for `DELGRID` and `ABOUT`
        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        _ = try session.command("selectCell", args: ["path": "1"])
        XCTAssertEqual((try session.command("DELGRID"))["statusMessage"] as? String, "此操作需要包含網格的儲存格。")
        let aboutTW = try XCTUnwrap((try session.command("ABOUT"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(aboutTW["tagline"] as? String, "自由形態階層資訊整理工具")
        XCTAssertTrue((aboutTW["iconsAttribution"] as? String ?? "").contains("部分圖示基於 Microsoft 的 vscode-icons（CC BY 4.0）："))
        _ = try session.command("cancelActiveDialog")
    }
}
