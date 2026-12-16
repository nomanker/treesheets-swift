import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 36 regression & E2E suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Exact `NoSel()` vs `NoThin()` disambiguation across `TRANSPOSE`, `RESETCOLOR`, `applyWithPath`
///    (`RESETSIZE`/`RESETSTYLE`), `copySelection`, `TreeSheetsGrids.block(in:)`, and `TAGADD`/`TAGREMOVE`
///    (`upstream/src/document.h:1264, 1320-1322, 3047, 3109-3111, 3519-3551, 3774-3803`).
/// 2. `A_IMAGESCW` (`IMGRESAMPLE`), `A_IMAGESCP`, `A_IMAGESCF`, and `A_PRINTSCALE` exact C++ bounds,
///    defaults, and localized prompts (`upstream/src/document.h:2761-2766, 3634-3662`).
/// 3. `A_IMAGESCN` no-image zero-undo guard & macOS `FromDIP(1.0)` == `1.0` scale parity
///    (`upstream/src/document.h:3664-3672, 4745-4767`, `tsframe.h:2355`, `image.h:38-46`).
/// 4. `A_TAGADD` exact C++ `{c->cellcolor, c->textcolor}` storage parity (`upstream/src/document.h:3774-3781`,
///    `text.h:932-939`, `cell.h:171`).
/// 5. `A_LASTIMAGE` nil-image no-op, thin-selection zero-undo no-op, missing-selection `NoSel()`,
///    and recursive subgrid application (`upstream/src/document.h:3047, 3519-3561`).
final class Wave36UpstreamCppParityTests: XCTestCase {

    // MARK: - Helpers

    private func makePNG(width: Int, height: Int, r: UInt8 = 40, g: UInt8 = 120, b: UInt8 = 220) throws -> Data {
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

        guard let sock = socketPath else {
            proc.terminate()
            throw NSError(domain: "Wave36Tests", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless agent socket"])
        }
        let tokPath = sock + ".token"
        let token = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: tokPath, token: token)
    }

    // MARK: - 1. Exact C++ NoSel() vs NoThin() Disambiguation

    func testNoSelVsNoThinDisambiguationCore() throws {
        let noSelMsg = "This operation requires a selection."
        let noThinMsg = "This operation doesn't work on thin selections."

        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        d.doc.root.grid![0, 0].text = "Alpha"
        d.doc.root.grid![1, 0].text = "Beta"
        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 1A. Missing selection (`doc.selection == nil`) -> exact C++ `NoSel()` (`.missingSelection`)
        d.choose(nil)

        XCTAssertThrowsError(try d.applyWithPath { _, _ in }) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, noSelMsg)
        }
        XCTAssertThrowsError(try d.copySelection()) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, noSelMsg)
        }
        XCTAssertThrowsError(try TreeSheetsGrids.block(in: d.doc)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, noSelMsg)
        }
        var opts = EditCommandOptions()
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, noSelMsg)
        }
        XCTAssertThrowsError(try TreeSheetsEditCommands.execute("TAGREMOVE", on: d, options: &opts)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .missingSelection)
            XCTAssertEqual(err.localizedDescription, noSelMsg)
        }

        // 1B. Thin selections (horizontal `w=1,h=0` AND vertical `w=0,h=1`) -> exact C++ `NoThin()`
        let thinSelections = [
            GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0),
            GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1)
        ]

        for thin in thinSelections {
            d.choose(thin)

            for cmd in ["TRANSPOSE", "RESETCOLOR", "RESETSIZE", "RESETSTYLE", "RESETWIDTH"] {
                XCTAssertThrowsError(try TreeSheetsEditCommands.execute(cmd, on: d, options: &opts)) { err in
                    XCTAssertEqual(
                        err.localizedDescription,
                        noThinMsg,
                        "\(cmd) on thin selection (\(thin.w)x\(thin.h)) must throw exact C++ NoThin()"
                    )
                }
            }

            XCTAssertThrowsError(try d.applyWithPath { _, _ in }) { err in
                XCTAssertEqual(err.localizedDescription, noThinMsg)
            }
            XCTAssertThrowsError(try d.copySelection()) { err in
                XCTAssertEqual(err.localizedDescription, noThinMsg)
            }
            XCTAssertThrowsError(try TreeSheetsGrids.block(in: d.doc)) { err in
                XCTAssertEqual(err.localizedDescription, noThinMsg)
            }

            // `TAGADD` / `TAGREMOVE` on thin selection (`document.h:3774-3787`) iterate 0 cells cleanly
            // with ZERO error, ZERO undo, ZERO dirty!
            XCTAssertNoThrow(try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts))
            XCTAssertNoThrow(try TreeSheetsEditCommands.execute("TAGREMOVE", on: d, options: &opts))
        }

        XCTAssertEqual(d.revision, baseRev, "Rejected NoSel/NoThin and thin-selection TAGADD/TAGREMOVE must never mutate revision")
        XCTAssertFalse(d.canUndo, "Zero undo snapshots may be recorded")
        XCTAssertFalse(d.dirty, "Document must remain clean")
    }

    // MARK: - 2. A_TAGADD Exact C++ `{c->cellcolor, c->textcolor}` Storage Parity

    func testTagAddExactCellAndTextColorStorageParity() throws {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
        // Cell [0]: default colors (`background = 0xffffff`, `color = 0x000000`)
        d.doc.root.grid![0, 0].text = "DefaultTag"
        d.doc.root.grid![0, 0].background = TreeSheetsConstants.defaultCellBackground
        d.doc.root.grid![0, 0].color = 0x000000
        // Cell [1]: explicit custom colors
        d.doc.root.grid![1, 0].text = "StyledTag"
        d.doc.root.grid![1, 0].background = 0xffe8cc
        d.doc.root.grid![1, 0].color = 0x114488
        // Cell [2]: empty cell (ignored by TAGADD)
        d.doc.root.grid![2, 0].text = ""
        d.markWritten(d.saveVersion, recovery: false)

        // 2A. TAGADD on default-colored cell stores exact `{0xffffff, 0x000000}` (`document.h:3777`), NOT `0xff0000`!
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        var opts = EditCommandOptions()
        try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)
        let defaultColors = try XCTUnwrap(d.doc.tagColors(for: "DefaultTag"))
        XCTAssertEqual(defaultColors.background, 0xffffff, "TAGADD must store c->cellcolor verbatim")
        XCTAssertEqual(defaultColors.foreground, 0x000000, "TAGADD must store c->textcolor verbatim (0x000000, not 0xff0000)")

        // Layout & tiny micro-bar resolution honor stored `0x000000` (`upstream/src/text.h:933, 948`)
        let rootBox = TreeSheetsLayout.layout(sheet: d.doc, options: ViewOptions())
        let cell0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: rootBox))
        XCTAssertEqual(TreeSheetsLayout.tinyLineColor(for: cell0Box, in: d.doc), 0x000000)

        // 2B. TAGADD on styled cell stores exact `{0xffe8cc, 0x114488}`
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)
        let styledColors = try XCTUnwrap(d.doc.tagColors(for: "StyledTag"))
        XCTAssertEqual(styledColors.background, 0xffe8cc)
        XCTAssertEqual(styledColors.foreground, 0x114488)

        // 2C. CTS binary round-trip preserves both `{0xffffff, 0x000000}` and `{0xffe8cc, 0x114488}`
        let encoded = try TreeSheetsCTS.writeCTS(d.doc)
        let decoded = try TreeSheetsCTS.readCTS(encoded)
        XCTAssertEqual(decoded.tagColors(for: "DefaultTag")?.background, 0xffffff)
        XCTAssertEqual(decoded.tagColors(for: "DefaultTag")?.foreground, 0x000000)
        XCTAssertEqual(decoded.tagColors(for: "StyledTag")?.background, 0xffe8cc)
        XCTAssertEqual(decoded.tagColors(for: "StyledTag")?.foreground, 0x114488)

        // 2D. Duplicate identical TAGADD and empty-cell TAGADD do NOT push redundant undo snapshots
        let revBeforeDup = d.revision
        try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)
        XCTAssertEqual(d.revision, revBeforeDup, "Duplicate identical TAGADD must be zero-undo no-op")
        d.choose(GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("TAGADD", on: d, options: &opts)
        XCTAssertEqual(d.revision, revBeforeDup, "TAGADD on empty cell must be zero-undo no-op")

        // 2E. RESETCOLOR on tagged cell resets tag to `{g_cellcolor_default, g_tagtextcolor_default}` (`0xffffff, 0xff0000`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        try TreeSheetsEditCommands.execute("RESETCOLOR", on: d, options: &opts)
        XCTAssertEqual(d.doc.tagColors(for: "DefaultTag")?.background, 0xffffff)
        XCTAssertEqual(d.doc.tagColors(for: "DefaultTag")?.foreground, 0xff0000)
    }

    // MARK: - 3. A_IMAGESCN Zero-Undo Guard & FromDIP(1.0) Scale Parity

    func testImagesCNZeroUndoAndFromDIPScaleParityCore() throws {
        let png = try makePNG(width: 40, height: 20)
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.doc.root.grid![0, 0].text = "NoImageCell"
        var sub = try Grid(cols: 1, rows: 1)
        sub.cells[0].text = "NestedNoImage"
        d.doc.root.grid![0, 0].grid = sub
        d.doc.images = [Picture(format: .png, scale: 1.0, bytes: png)]
        d.doc.root.grid![1, 0].image = 0
        d.markWritten(d.saveVersion, recovery: false)

        // 3A. Selection with NO images (including nested subgrid) -> zero-undo, zero-dirty no-op (`document.h:4753`)
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        let rev0 = d.revision
        d.scaleSelectedPicturesInView(percent: nil)
        XCTAssertEqual(d.revision, rev0, "IMAGESCN with no images in selection must not push undo")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 3B. Image already at `1.0` (`FromDIP(1.0)` on macOS) -> zero-undo, zero-dirty no-op
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        d.scaleSelectedPicturesInView(percent: nil)
        XCTAssertEqual(d.revision, rev0, "IMAGESCN when image is already at FromDIP(1.0) == 1.0 must not push redundant undo")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 3C. Scale by 50% (`display_scale = 2.0`), then IMAGESCN resets cleanly to `1.0` in 1 undo step
        d.scaleSelectedPicturesInView(percent: 50.0)
        let scaledIdx = try XCTUnwrap(d.one?.image)
        XCTAssertEqual(d.doc.images[scaledIdx].scale, 2.0, accuracy: 1e-9)

        d.scaleSelectedPicturesInView(percent: nil)
        let resetIdx = try XCTUnwrap(d.one?.image)
        XCTAssertEqual(d.doc.images[resetIdx].scale, 1.0, accuracy: 1e-9, "IMAGESCN must reset display_scale to FromDIP(1.0) == 1.0 on macOS")

        d.undo()
        let undoneIdx = try XCTUnwrap(d.one?.image)
        XCTAssertEqual(d.doc.images[undoneIdx].scale, 2.0, accuracy: 1e-9, "Undoing IMAGESCN must restore prior display_scale")
    }

    // MARK: - 4. A_LASTIMAGE Recursive, Nil-Image & Thin-Selection Hygiene

    func testLastImageRecursiveNilAndThinSelectionCore() throws {
        let png = try makePNG(width: 24, height: 24, r: 200, g: 80, b: 40)
        let pic = Picture(format: .png, scale: 1.0, bytes: png)

        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        var sub = try Grid(cols: 1, rows: 2)
        sub.cells[0].text = "ChildA"
        sub.cells[1].text = "ChildB"
        d.doc.root.grid![0, 0].text = "Parent"
        d.doc.root.grid![0, 0].grid = sub
        d.markWritten(d.saveVersion, recovery: false)
        let baseRev = d.revision

        // 4A. `lastPicture == nil` -> zero-undo, zero-dirty no-op
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.repeatLastPicture(nil)
        XCTAssertEqual(d.revision, baseRev)
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // 4B. Thin selections with valid `pic` -> clean zero-undo, zero-dirty no-op (`loopallcellssel(c, true)` visits 0 cells)
        d.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        d.repeatLastPicture(pic)
        d.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        d.repeatLastPicture(pic)
        XCTAssertEqual(d.revision, baseRev, "LASTIMAGE on thin selection must be a clean zero-undo no-op")
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)
        XCTAssertEqual(d.doc.root.grid![0, 0].image, -1)

        // 4C. Non-thin selection applies `pic` recursively to parent AND nested children in 1 atomic undo step
        d.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        d.repeatLastPicture(pic)
        XCTAssertTrue(d.canUndo)
        XCTAssertTrue(d.dirty)
        let parentImg = d.doc.root.grid![0, 0].image
        XCTAssertGreaterThanOrEqual(parentImg, 0)
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.image, parentImg, "LASTIMAGE must apply recursively to nested subgrid cells")
        XCTAssertEqual(d.doc.cell(at: [0, 1])?.image, parentImg)

        // Single undo clears parent and all children cleanly
        d.undo()
        XCTAssertEqual(d.doc.root.grid![0, 0].image, -1)
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.image, -1)
        XCTAssertEqual(d.doc.cell(at: [0, 1])?.image, -1)
        XCTAssertFalse(d.dirty)
    }

    // MARK: - 5. Headless E2E: IMAGESCW/IMGRESAMPLE/IMAGESCP/IMAGESCF/PRINTSCALE Bounds, Prompts, IMAGESCN, LASTIMAGE & NoSel/NoThin

    func testHeadlessE2EImageScalePrintScaleDialogsAndNoSelNoThinParity() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave36-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir.appendingPathComponent("userdata", isDirectory: true))
        defer { session.stop() }

        // 5A. `PRINTSCALE` exact default `0`, bounds `0...5000`, title `"Set Print Scale"`, localized prompt & label
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let openPrintEN = try session.command("PRINTSCALE")
        let printDlgEN = try XCTUnwrap(openPrintEN["activeDialog"] as? [String: Any])
        XCTAssertEqual(printDlgEN["numberKind"] as? String, "printScaleWidth")
        XCTAssertEqual(printDlgEN["initialValue"] as? Int, 0, "PRINTSCALE default must be 0 (document.h:2764)")
        XCTAssertEqual(printDlgEN["minValue"] as? Int, 0)
        XCTAssertEqual(printDlgEN["maxValue"] as? Int, 5000)
        XCTAssertEqual(printDlgEN["title"] as? String, "Set Print Scale")
        XCTAssertEqual(printDlgEN["prompt"] as? String, "How many pixels wide should a page be? (0 for auto fit)")
        XCTAssertEqual(printDlgEN["fieldLabel"] as? String, "scale:")

        // Out-of-bounds `-1` and `5001` rejected (dialog remains open, scale unchanged)
        let badPrintLow = try session.command("submitPrintScaleDialog", args: ["value": -1])
        XCTAssertFalse(badPrintLow["activeDialog"] is NSNull, "Out-of-bounds -1 must reject and keep dialog open")
        XCTAssertEqual(badPrintLow["printScaleWidthPixels"] as? Double ?? -1, 0.0, accuracy: 1e-6)
        let badPrintHigh = try session.command("submitPrintScaleDialog", args: ["value": 5001])
        XCTAssertFalse(badPrintHigh["activeDialog"] is NSNull, "Out-of-bounds 5001 must reject and keep dialog open")
        XCTAssertEqual(badPrintHigh["printScaleWidthPixels"] as? Double ?? -1, 0.0, accuracy: 1e-6)

        // Valid `1200` and boundary `5000` accepted
        let okPrint = try session.command("submitPrintScaleDialog", args: ["value": 1200])
        XCTAssertTrue(okPrint["activeDialog"] is NSNull)
        XCTAssertEqual(okPrint["printScaleWidthPixels"] as? Double ?? -1, 1200.0, accuracy: 1e-6)

        _ = try session.command("PRINTSCALE")
        let reopenPrint = try session.command("getState")
        let reopenPrintDlg = try XCTUnwrap(reopenPrint["activeDialog"] as? [String: Any])
        XCTAssertEqual(reopenPrintDlg["initialValue"] as? Int, 0, "PRINTSCALE dialog always defaults to 0 matching C++ document.h:2764")
        let okPrint5000 = try session.command("submitPrintScaleDialog", args: ["value": 5000])
        XCTAssertTrue(okPrint5000["activeDialog"] is NSNull)
        XCTAssertEqual(okPrint5000["printScaleWidthPixels"] as? Double ?? -1, 5000.0, accuracy: 1e-6)

        // Verify zh-Hans & zh-Hant localized prompts for PRINTSCALE
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let printCN = try XCTUnwrap((try session.command("PRINTSCALE"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(printCN["title"] as? String, "设置打印缩放")
        XCTAssertEqual(printCN["prompt"] as? String, "页面应为多少像素宽？(0 表示自动适应)")
        XCTAssertEqual(printCN["fieldLabel"] as? String, "缩放：")
        _ = try session.command("cancelActiveDialog")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let printTW = try XCTUnwrap((try session.command("PRINTSCALE"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(printTW["title"] as? String, "設定列印縮放")
        XCTAssertEqual(printTW["prompt"] as? String, "頁面寬度應為多少像素？（輸入 0 表示自動調整）")
        XCTAssertEqual(printTW["fieldLabel"] as? String, "縮放：")
        _ = try session.command("cancelActiveDialog")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 5B. `IMAGESCN` & `LASTIMAGE` on clean document with NO images and NO lastPicture -> zero-undo, zero-dirty no-ops
        _ = try session.command("NEW")
        _ = try session.command("selectCell", args: ["path": "0"])
        let cleanBefore = try session.command("getState")
        XCTAssertEqual(cleanBefore["canUndo"] as? Bool, false)
        let afterNoImgCN = try session.command("IMAGESCN")
        XCTAssertEqual(afterNoImgCN["canUndo"] as? Bool, false, "IMAGESCN with no images must push zero undo")
        let afterNilLastImg = try session.command("LASTIMAGE")
        XCTAssertEqual(afterNilLastImg["canUndo"] as? Bool, false, "LASTIMAGE when lastPicture == nil must push zero undo")

        // Paste a 40x20 PNG into cell [0] (also sets workbench `lastPicture`)
        let png40x20 = try makePNG(width: 40, height: 20)
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalPNGBase64": png40x20.base64EncodedString()
        ])
        let afterPaste = try session.command("PASTE", args: ["path": "0"])
        XCTAssertNotNil(afterPaste["cellImageName"] as? String)

        // 5C. `IMAGESCW` & `IMGRESAMPLE` alias: default 500, bounds 10...4000, title `"Image Resize"`, prompt `"Please enter the new image width:"`, label `"Width"`
        for cmd in ["IMAGESCW", "IMGRESAMPLE"] {
            let opened = try session.command(cmd)
            let dlg = try XCTUnwrap(opened["activeDialog"] as? [String: Any], "\(cmd) must open Image Resize dialog")
            XCTAssertEqual(dlg["mode"] as? String, "resampleWidth")
            XCTAssertEqual(dlg["initialValue"] as? Int, 500, "\(cmd) default must be 500 (document.h:3641)")
            XCTAssertEqual(dlg["minValue"] as? Int, 10)
            XCTAssertEqual(dlg["maxValue"] as? Int, 4000)
            XCTAssertEqual(dlg["title"] as? String, "Image Resize")
            XCTAssertEqual(dlg["prompt"] as? String, "Please enter the new image width:")
            XCTAssertEqual(dlg["fieldLabel"] as? String, "Width")
            _ = try session.command("cancelActiveDialog")
        }

        // Verify zh-Hans & zh-Hant localization for IMAGESCW
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let cwCN = try XCTUnwrap((try session.command("IMAGESCW"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(cwCN["title"] as? String, "调整图像大小")
        XCTAssertEqual(cwCN["prompt"] as? String, "请输入新的图像宽度：")
        XCTAssertEqual(cwCN["fieldLabel"] as? String, "宽度")
        _ = try session.command("cancelActiveDialog")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let cwTW = try XCTUnwrap((try session.command("IMAGESCW"))["activeDialog"] as? [String: Any])
        XCTAssertEqual(cwTW["title"] as? String, "調整圖片大小")
        XCTAssertEqual(cwTW["prompt"] as? String, "請輸入新的圖片寬度：")
        XCTAssertEqual(cwTW["fieldLabel"] as? String, "寬度")
        _ = try session.command("cancelActiveDialog")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // Bounds enforcement on IMAGESCW: 9 and 4001 rejected; 20 succeeds
        _ = try session.command("IMAGESCW")
        let cwLow = try session.command("submitScaleOrResampleImageDialog", args: ["value": 9])
        XCTAssertFalse(cwLow["activeDialog"] is NSNull, "Width 9 (< 10) must be rejected")
        let cwHigh = try session.command("submitScaleOrResampleImageDialog", args: ["value": 4001])
        XCTAssertFalse(cwHigh["activeDialog"] is NSNull, "Width 4001 (> 4000) must be rejected")
        let cwOk = try session.command("submitScaleOrResampleImageDialog", args: ["value": 20])
        XCTAssertTrue(cwOk["activeDialog"] is NSNull)

        // 5D. `IMAGESCP` & `IMAGESCF`: default 50, bounds 5...400, title `"Image Resize"`, prompt `"Please enter the percentage you want the image scaled by:"`, label `"%"`
        for (cmd, expectedMode) in [("IMAGESCP", "resamplePercent"), ("IMAGESCF", "viewScalePercent")] {
            let opened = try session.command(cmd)
            let dlg = try XCTUnwrap(opened["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlg["mode"] as? String, expectedMode)
            XCTAssertEqual(dlg["initialValue"] as? Int, 50, "\(cmd) default must be 50 (document.h:3645)")
            XCTAssertEqual(dlg["minValue"] as? Int, 5)
            XCTAssertEqual(dlg["maxValue"] as? Int, 400)
            XCTAssertEqual(dlg["title"] as? String, "Image Resize")
            XCTAssertEqual(dlg["prompt"] as? String, "Please enter the percentage you want the image scaled by:")
            XCTAssertEqual(dlg["fieldLabel"] as? String, "%")

            let low = try session.command("submitScaleOrResampleImageDialog", args: ["value": 4])
            XCTAssertFalse(low["activeDialog"] is NSNull, "\(cmd) value 4 (< 5) must be rejected")
            let high = try session.command("submitScaleOrResampleImageDialog", args: ["value": 401])
            XCTAssertFalse(high["activeDialog"] is NSNull, "\(cmd) value 401 (> 400) must be rejected")
            let ok = try session.command("submitScaleOrResampleImageDialog", args: ["value": 50])
            XCTAssertTrue(ok["activeDialog"] is NSNull)
        }

        // After IMAGESCF 50%, display scale is 2.0 -> IMAGESCN resets it to 1.0 (`FromDIP(1.0)`)
        let scaledState = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(scaledState["cellImageScale"] as? Double ?? -1, 2.0, accuracy: 1e-6)
        let resetState = try session.command("IMAGESCN", args: ["path": "0"])
        XCTAssertEqual(resetState["cellImageScale"] as? Double ?? -1, 1.0, accuracy: 1e-6)

        // 5E. Thin selection E2E: `TRANSPOSE`/`RESETCOLOR`/`RESETSIZE`/`RESETSTYLE` -> exact `NoThin()`;
        //     `LASTIMAGE` & `TAGADD` on thin selection -> zero-undo no-op!
        _ = try session.command("selectCell", args: ["x": 0, "y": 1, "w": 1, "h": 0])
        for cmd in ["TRANSPOSE", "RESETCOLOR", "RESETSIZE", "RESETSTYLE"] {
            let res = try session.command(cmd)
            XCTAssertEqual(
                res["statusMessage"] as? String,
                "This operation doesn't work on thin selections.",
                "\(cmd) on thin selection must report exact C++ NoThin()"
            )
        }
        let revBeforeThinLastImg = (try session.command("getState"))["revision"] as? Int
        let afterThinLastImg = try session.command("LASTIMAGE")
        XCTAssertEqual(afterThinLastImg["revision"] as? Int, revBeforeThinLastImg, "LASTIMAGE on thin selection must be zero-undo no-op")
        let afterThinTagAdd = try session.command("TAGADD")
        XCTAssertEqual(afterThinTagAdd["revision"] as? Int, revBeforeThinLastImg, "TAGADD on thin selection must be zero-undo no-op")

        // 5F. `TAGADD` E2E on default-colored cell stores `{0xffffff, 0x000000}`
        _ = try session.command("selectCell", args: ["path": "1"])
        _ = try session.command("setCellText", args: ["path": "1", "text": "PlainTag"])
        let afterTagAdd = try session.command("TAGADD")
        XCTAssertTrue((afterTagAdd["tags"] as? [String] ?? []).contains("PlainTag"))
    }
}
