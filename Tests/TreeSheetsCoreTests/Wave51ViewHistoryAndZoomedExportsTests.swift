import Darwin
import Foundation
import ImageIO
import PDFKit
import XCTest
@testable import TreeSheetsCore

/// Wave 51 Core & Headless E2E verification suite covering:
/// 1. Browser-style per-document hierarchy view history (`VIEWBACK` / `VIEWFORWARD`):
///    - Multi-hop stack (`L0 -> L1 -> L2 -> sibling -> L0`), forward clearing on new branch,
///      folded ancestor unfolding, stale deleted-subgrid skipping, 64-entry bounded cap,
///      zero-mutation no-op when empty/all-stale.
/// 2. Live app E2E view history, `View` menu placement & dynamic `validateMenuItem`,
///    collision-free `CTRL+[` / `CTRL+]` shortcuts, `CUSTKEY` customization, and `zh_CN`/`zh_TW` localization.
/// 3. Full zoomed-view export parity audit across all 15 export formats (`XML`, `HTMLT`, `HTMLTE`,
///    `HTMLTI`, `HTMLB`, `HTMLO`, `SVG`, `PDF`, `PNG`, `WebP`, `CSV`, `TSV`, `Text`, `Markdown`, `JSON`)
///    confirming zero outside-sibling leakage (including sidecar images and PDF link destinations) when zoomed!
final class Wave51ViewHistoryAndZoomedExportsTests: XCTestCase {

    // MARK: - Headless App Session Helper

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "AgentClient")
            defer { Darwin.close(fd) }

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
            let obj = try JSONSerialization.jsonObject(with: responseBytes)
            guard let dict = obj as? [String: Any] else {
                throw NSError(domain: "AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Non-JSON response"])
            }
            return dict
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reqID = "\(nextRequestID)"
            nextRequestID += 1
            let reply = try sendRaw([
                "id": reqID,
                "token": token,
                "cmd": "command",
                "name": name,
                "args": args
            ])
            XCTAssertEqual(reply["ok"] as? Bool, true, "Agent command \(name) failed: \(reply["error"] ?? "unknown")")
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func inspect() throws -> [String: Any] {
            try command("inspect")
        }

        func getMenus() throws -> [[String: Any]] {
            let result = try command("getMenus")
            return (result["menus"] as? [[String: Any]]) ?? []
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
            try? FileManager.default.removeItem(atPath: socketPath)
            try? FileManager.default.removeItem(atPath: tokenPath)
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave51ViewHistoryAndZoomedExportsTests.self).bundleURL
        let productsDir = bundleDir.deletingLastPathComponent()
        let direct = productsDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: direct.path) {
            return direct
        }
        let parent = productsDir.deletingLastPathComponent().appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: parent.path) {
            return parent
        }
        throw XCTSkip("TreeSheetsApp executable not found in \(productsDir.path)")
    }

    private func launchHeadlessSession(configDir: URL) throws -> RunningWorkbenchSession {
        let exe = try appExecutableURL()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let endpointFile = configDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        try proc.run()

        let deadline = Date().addingTimeInterval(10.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave51Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
            }
            if let s = try? String(contentsOf: endpointFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               FileManager.default.fileExists(atPath: s),
               let t = try? String(contentsOfFile: s + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                socketPath = s
                tokenPath = s + ".token"
                token = t
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        guard let sp = socketPath, let tp = tokenPath, let tok = token else {
            proc.terminate()
            throw NSError(domain: "Wave51Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok)
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty, id != "-" {
                    result[id] = item
                }
                if let sub = item["items"] as? [[String: Any]] {
                    walk(sub)
                }
            }
        }
        for top in menus {
            if let sub = top["items"] as? [[String: Any]] {
                walk(sub)
            }
        }
        return result
    }

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    private func makeSolidPNGData(width: Int = 8, height: Int = 8, red: UInt8 = 220, green: UInt8 = 60, blue: UInt8 = 40) throws -> Data {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            rgba[i * 4 + 0] = red
            rgba[i * 4 + 1] = green
            rgba[i * 4 + 2] = blue
            rgba[i * 4 + 3] = 255
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        ),
        let cgImage = ctx.makeImage() else {
            throw NSError(domain: "Wave51Test", code: -20, userInfo: [NSLocalizedDescriptionKey: "Failed to build CGImage"])
        }
        let mutableData = CFDataCreateMutable(kCFAllocatorDefault, 0)!
        guard let dest = CGImageDestinationCreateWithData(mutableData, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "Wave51Test", code: -21, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "Wave51Test", code: -22, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
        return mutableData as Data
    }

    private func imagePixelDimensions(_ data: Data) throws -> (width: Int, height: Int) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            throw NSError(domain: "Wave51Test", code: -23, userInfo: [NSLocalizedDescriptionKey: "Failed to inspect image dimensions"])
        }
        return (w, h)
    }

    private func webpVP8LDimensions(_ data: Data) throws -> (width: Int, height: Int) {
        // RFC 9649 VP8L header: RIFF(4) + size(4) + WEBP(4) + VP8L(4) + chunkSize(4) + 0x2f(1) + 4 packed bytes
        let bytes = [UInt8](data)
        guard bytes.count >= 25,
              String(bytes: bytes[0..<4], encoding: .ascii) == "RIFF",
              String(bytes: bytes[8..<12], encoding: .ascii) == "WEBP",
              String(bytes: bytes[12..<16], encoding: .ascii) == "VP8L",
              bytes[20] == 0x2f else {
            throw NSError(domain: "Wave51Test", code: -24, userInfo: [NSLocalizedDescriptionKey: "Invalid VP8L WebP header"])
        }
        let bits = UInt32(bytes[21])
            | (UInt32(bytes[22]) << 8)
            | (UInt32(bytes[23]) << 16)
            | (UInt32(bytes[24]) << 24)
        let width = Int(bits & 0x3FFF) + 1
        let height = Int((bits >> 14) & 0x3FFF) + 1
        return (width, height)
    }

    // MARK: - 1. Pure Core View History Unit Test (Multi-Hop, Branching, Fold Unfold, Stale Skip, 64-Entry Cap)

    func testCoreViewHistoryMultiHopBranchingStaleSkippingAndCap() throws {
        // Build 3-level hierarchy:
        // L0 (2x1):
        //   [0] "Alpha" -> 2x1:
        //       [0, 0] "SubA" -> 1x1 ["LeafA"]
        //       [0, 1] "SubB" -> 1x1 ["LeafB"]
        //   [1] "Beta" -> 1x1 ["LeafBeta"]
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Alpha"
        var alphaGrid = try Grid(cols: 2, rows: 1)
        alphaGrid.cells[0].text = "SubA"
        alphaGrid.cells[0].grid = try Grid(cols: 1, rows: 1)
        alphaGrid.cells[0].grid?.cells[0].text = "LeafA"
        alphaGrid.cells[1].text = "SubB"
        alphaGrid.cells[1].grid = try Grid(cols: 1, rows: 1)
        alphaGrid.cells[1].grid?.cells[0].text = "LeafB"
        sheet.root.grid?.cells[0].grid = alphaGrid

        sheet.root.grid?.cells[1].text = "Beta"
        sheet.root.grid?.cells[1].grid = try Grid(cols: 1, rows: 1)
        sheet.root.grid?.cells[1].grid?.cells[0].text = "LeafBeta"
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let doc = SheetDocument(doc: sheet)
        doc.markWritten(doc.saveVersion)

        // Initially empty -> zero-mutation no-op
        XCTAssertFalse(doc.canNavigateViewBack)
        XCTAssertFalse(doc.canNavigateViewForward)
        XCTAssertEqual(doc.viewHistoryBack, [])
        XCTAssertEqual(doc.viewHistoryForward, [])
        XCTAssertFalse(doc.navigateViewBack())
        XCTAssertFalse(doc.navigateViewForward())
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertFalse(doc.dirty)

        // Multi-hop: L0 [] -> L1 [0] -> L2 [0, 0] -> L1 [0] -> L2 [0, 1]
        XCTAssertTrue(doc.zoom(1)) // -> [0]
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(doc.viewHistoryBack, [[]])
        XCTAssertTrue(doc.canNavigateViewBack)
        XCTAssertFalse(doc.canNavigateViewForward)

        doc.choose(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [0, 0]
        XCTAssertEqual(doc.doc.view, [0, 0])
        XCTAssertEqual(doc.viewHistoryBack, [[], [0]])

        XCTAssertTrue(doc.zoom(-1)) // -> [0]
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(doc.viewHistoryBack, [[], [0], [0, 0]])

        doc.choose(GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [0, 1]
        XCTAssertEqual(doc.doc.view, [0, 1])
        XCTAssertEqual(doc.viewHistoryBack, [[], [0], [0, 0], [0]])

        // Fold ancestor [0] and navigate back to [0, 0] -> must unfold [0] cleanly without dirtying doc!
        doc.doc.root.modifyCell(at: [0]) { $0.grid?.folded = true }
        XCTAssertTrue(doc.navigateViewBack()) // -> [0]
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(doc.doc.cell(at: [0])?.grid?.folded, false)
        XCTAssertEqual(doc.viewHistoryForward, [[0, 1]])
        XCTAssertTrue(doc.canNavigateViewForward)
        XCTAssertFalse(doc.dirty, "View history navigation must never mark the document dirty")

        XCTAssertTrue(doc.navigateViewBack()) // -> [0, 0]
        XCTAssertEqual(doc.doc.view, [0, 0])
        XCTAssertEqual(doc.viewHistoryForward, [[0, 1], [0]])

        // Navigate forward once -> back to [0]
        XCTAssertTrue(doc.navigateViewForward())
        XCTAssertEqual(doc.doc.view, [0])
        XCTAssertEqual(doc.viewHistoryForward, [[0, 1]])

        // Branching: normal navigation to L0 [] must clear viewHistoryForward!
        XCTAssertTrue(doc.zoom(-1)) // -> []
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertEqual(doc.viewHistoryForward, [], "New navigation branch must clear forward stack")
        XCTAssertFalse(doc.canNavigateViewForward)

        // Stale deleted-subgrid skipping:
        // Push [0, 1] onto history by navigating [] -> [0] -> [0, 1] -> [1], then delete [0, 1]'s grid!
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [0]
        doc.choose(GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [0, 1]
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        doc.showSelection() // zooms out to [] via showSelection() -> records [0, 1] on back stack
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertTrue(doc.zoom(1)) // -> [1], records [] on back stack
        XCTAssertEqual(doc.doc.view, [1])
        XCTAssertTrue(doc.navigateViewBack()) // -> [] (forward has [[1]], back ends with [0, 1])
        XCTAssertEqual(doc.doc.view, [])
        XCTAssertEqual(doc.viewHistoryBack.last, [0, 1])

        // Delete [0, 1]'s subgrid so [0, 1] is now stale!
        doc.doc.root.modifyCell(at: [0, 1]) { $0.grid = nil }
        XCTAssertTrue(doc.canNavigateViewBack, "Must remain true because [0] beneath stale [0, 1] is still valid")
        XCTAssertTrue(doc.navigateViewBack(), "Must automatically skip deleted [0, 1] and land on [0]")
        XCTAssertEqual(doc.doc.view, [0])

        // 64-entry bounded cap check
        for i in 0..<80 {
            if i % 2 == 0 {
                doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
                doc.showSelection() // -> []
                XCTAssertTrue(doc.zoom(1)) // -> [1]
            } else {
                doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
                doc.showSelection() // -> []
                XCTAssertTrue(doc.zoom(1)) // -> [0]
            }
        }
        XCTAssertEqual(doc.viewHistoryBack.count, SheetDocument.maxViewHistoryCount)
        XCTAssertEqual(SheetDocument.maxViewHistoryCount, 64)
        var popped = 0
        while doc.navigateViewBack() {
            popped += 1
        }
        XCTAssertEqual(popped, 64)
        XCTAssertFalse(doc.canNavigateViewBack)
        XCTAssertEqual(doc.viewHistoryForward.count, 64)
    }

    // MARK: - 2. Headless E2E View History, Menu Placement, Collision-Free Shortcuts, CUSTKEY & Localization

    func testE2EViewHistoryMenuShortcutsCustkeyAndLocalization() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave51-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build multi-level hierarchy:
        // L0 (2x1):
        //   [0] "Engineering" -> 2x1:
        //       [0, 0] "Metal" -> 1x1 ["Shaders"]
        //       [0, 1] "Core"  -> 1x1 ["Model"]
        //   [1] "Design" -> 1x1 ["Tokens"]
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Engineering"
        var engGrid = try Grid(cols: 2, rows: 1)
        engGrid.cells[0].text = "Metal"
        engGrid.cells[0].grid = try Grid(cols: 1, rows: 1)
        engGrid.cells[0].grid?.cells[0].text = "Shaders"
        engGrid.cells[1].text = "Core"
        engGrid.cells[1].grid = try Grid(cols: 1, rows: 1)
        engGrid.cells[1].grid?.cells[0].text = "Model"
        sheet.root.grid?.cells[0].grid = engGrid

        sheet.root.grid?.cells[1].text = "Design"
        sheet.root.grid?.cells[1].grid = try Grid(cols: 1, rows: 1)
        sheet.root.grid?.cells[1].grid?.cells[0].text = "Tokens"

        let docURL = tempDir.appendingPathComponent("history-fixture.cts")
        try writeSheet(sheet, to: docURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": docURL.path])

        // Verify SpatialGatherTransitionPlugin remains #1 default plugin
        let initialState = try session.inspect()
        XCTAssertEqual(initialState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((initialState["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")
        XCTAssertEqual(initialState["canNavigateViewBack"] as? Bool, false)
        XCTAssertEqual(initialState["canNavigateViewForward"] as? Bool, false)
        XCTAssertEqual(initialState["viewHistoryBackCount"] as? Int, 0)
        XCTAssertEqual(initialState["viewHistoryForwardCount"] as? Int, 0)

        // Verify View menu placement right under QUICKJUMP, default shortcuts, enabled=false initially, and ZERO shortcut collisions!
        let menus = try session.getMenus()
        let viewMenu = try XCTUnwrap(menus.first { ($0["title"] as? String) == "View" })
        let viewItems = try XCTUnwrap(viewMenu["items"] as? [[String: Any]])
        let viewIDs = viewItems.compactMap { $0["id"] as? String }
        let quickJumpIdx = try XCTUnwrap(viewIDs.firstIndex(of: "QUICKJUMP"))
        let backIdx = try XCTUnwrap(viewIDs.firstIndex(of: "VIEWBACK"))
        let forwardIdx = try XCTUnwrap(viewIDs.firstIndex(of: "VIEWFORWARD"))
        XCTAssertEqual(backIdx, quickJumpIdx + 1, "Back in View History must appear right under Quick Jump to Subgrid…")
        XCTAssertEqual(forwardIdx, backIdx + 1, "Forward in View History must appear right under Back in View History")

        let flat = flattenMenus(menus)
        XCTAssertEqual(flat["VIEWBACK"]?["title"] as? String, "Back in View History")
        XCTAssertEqual(flat["VIEWBACK"]?["shortcut"] as? String, "CTRL+[")
        XCTAssertEqual(flat["VIEWBACK"]?["enabled"] as? Bool, false)
        XCTAssertEqual(flat["VIEWFORWARD"]?["title"] as? String, "Forward in View History")
        XCTAssertEqual(flat["VIEWFORWARD"]?["shortcut"] as? String, "CTRL+]")
        XCTAssertEqual(flat["VIEWFORWARD"]?["enabled"] as? Bool, false)

        // Programmatically assert ZERO shortcut collisions across the entire menu bar!
        var shortcutOwners: [String: [String]] = [:]
        for (cmdID, item) in flat {
            if let sc = item["shortcut"] as? String, !sc.isEmpty {
                shortcutOwners[sc, default: []].append(cmdID)
            }
        }
        let collisions = shortcutOwners.filter { $0.value.count > 1 }
        XCTAssertTrue(collisions.isEmpty, "Shortcut collisions detected across menu bar: \(collisions)")

        // Multi-hop navigation: L0 [] -> L1 [0] -> L2 [0, 0] -> sibling L2 [0, 1] -> L0 []
        _ = try session.command("jumpToOutlinePath", args: ["path": [0]])
        _ = try session.command("jumpToOutlinePath", args: ["path": [0, 0]])
        _ = try session.command("runCommand", args: ["id": "NEXTSIBLING"]) // -> [0, 1]
        let atSibling = try session.inspect()
        XCTAssertEqual(atSibling["view"] as? [Int], [0, 1])
        XCTAssertEqual(atSibling["canNavigateViewBack"] as? Bool, true)
        XCTAssertEqual(atSibling["canNavigateViewForward"] as? Bool, false)
        XCTAssertEqual(atSibling["viewHistoryBackCount"] as? Int, 3)

        _ = try session.command("jumpToOutlinePath", args: ["path": [Int]()]) // -> []
        let atRootAgain = try session.inspect()
        XCTAssertEqual(atRootAgain["view"] as? [Int], [])
        XCTAssertEqual(atRootAgain["viewHistoryBackCount"] as? Int, 4)

        // Menu validation: VIEWBACK enabled, VIEWFORWARD disabled
        let midMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(midMenus["VIEWBACK"]?["enabled"] as? Bool, true)
        XCTAssertEqual(midMenus["VIEWFORWARD"]?["enabled"] as? Bool, false)

        // Walk back 4 hops: [] -> [0, 1] -> [0, 0] -> [0] -> []
        let expectedBackViews: [[Int]] = [[0, 1], [0, 0], [0], []]
        for (idx, expectedView) in expectedBackViews.enumerated() {
            let st = try session.command("VIEWBACK")
            XCTAssertEqual(st["view"] as? [Int], expectedView, "VIEWBACK step \(idx + 1) mismatch")
            XCTAssertEqual(st["canNavigateViewForward"] as? Bool, true)
            XCTAssertEqual(st["viewHistoryForwardCount"] as? Int, idx + 1)
        }
        let afterAllBack = try session.inspect()
        XCTAssertEqual(afterAllBack["canNavigateViewBack"] as? Bool, false)
        XCTAssertEqual(afterAllBack["canNavigateViewForward"] as? Bool, true)

        let backEndMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(backEndMenus["VIEWBACK"]?["enabled"] as? Bool, false)
        XCTAssertEqual(backEndMenus["VIEWFORWARD"]?["enabled"] as? Bool, true)

        // Walk forward 2 hops: [] -> [0] -> [0, 0]
        XCTAssertEqual((try session.command("VIEWFORWARD"))["view"] as? [Int], [0])
        XCTAssertEqual((try session.command("VIEWFORWARD"))["view"] as? [Int], [0, 0])
        let midForwardState = try session.inspect()
        XCTAssertEqual(midForwardState["canNavigateViewBack"] as? Bool, true)
        XCTAssertEqual(midForwardState["canNavigateViewForward"] as? Bool, true)
        XCTAssertEqual(midForwardState["viewHistoryForwardCount"] as? Int, 2)

        // Branch to [1] -> clears forward stack!
        _ = try session.command("jumpToOutlinePath", args: ["path": [1]])
        let branchedState = try session.inspect()
        XCTAssertEqual(branchedState["view"] as? [Int], [1])
        XCTAssertEqual(branchedState["canNavigateViewForward"] as? Bool, false)
        XCTAssertEqual(branchedState["viewHistoryForwardCount"] as? Int, 0)

        // CUSTKEY customization: rebind VIEWBACK to CTRL+ALT+B and VIEWFORWARD to CTRL+ALT+F
        let customBack = try session.command("setShortcut", args: ["id": "VIEWBACK", "shortcut": "CTRL+ALT+B"])
        XCTAssertEqual(customBack["effectiveShortcut"] as? String, "CTRL+ALT+B")
        let customFwd = try session.command("setShortcut", args: ["id": "VIEWFORWARD", "shortcut": "CTRL+ALT+N"])
        XCTAssertEqual(customFwd["effectiveShortcut"] as? String, "CTRL+ALT+N")
        let reboundMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(reboundMenus["VIEWBACK"]?["shortcut"] as? String, "CTRL+ALT+B")
        XCTAssertEqual(reboundMenus["VIEWFORWARD"]?["shortcut"] as? String, "CTRL+ALT+N")

        // Verify zh_CN localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhCNMenus["VIEWBACK"]?["title"] as? String, "返回视图历史")
        XCTAssertEqual(zhCNMenus["VIEWFORWARD"]?["title"] as? String, "前进视图历史")

        // Verify zh_TW localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWMenus = flattenMenus(try session.getMenus())
        XCTAssertEqual(zhTWMenus["VIEWBACK"]?["title"] as? String, "返回檢視歷史")
        XCTAssertEqual(zhTWMenus["VIEWFORWARD"]?["title"] as? String, "前進檢視歷史")
    }

    // MARK: - 3. Full Zoomed-View Export Parity Matrix (All 15 Formats — Zero Outside Sibling Leakage)

    func testE2EZoomedViewExportParityMatrixZeroOutsideLeakage() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave51-zoomed-exports-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let outsideSentinel = "OUTSIDE_SIBLING_SENTINEL_999"
        let outsideExtra = "OUTSIDE_WIDE_BLOCK_LEAK_GUARD"
        let zoomedRootTitle = "ZOOMED_SUBGRID_TITLE"
        let zoomedAlpha = "ZOOMED_SUBGRID_ALPHA"
        let zoomedBeta = "ZOOMED_SUBGRID_BETA"

        // Build a 2-column root sheet:
        // [0] "ZOOMED_SUBGRID_TITLE" -> 2x2 subgrid:
        //     [0, 0] "ZOOMED_SUBGRID_ALPHA" with internal links to "ZOOMED_SUBGRID_BETA" and outsideSentinel
        //     [0, 1] "ZOOMED_SUBGRID_BETA"
        //     [0, 2] "=10+32" (formula, type = 6 -> evaluates to "42")
        //     [0, 3] "ZOOMED_NOTE_CELL" (with note)
        // [1] "OUTSIDE_SIBLING_SENTINEL_999" with a large embedded PNG image + wide multi-row subgrid
        //     so full-root PNG/WebP/SVG/PDF are strictly larger than the zoomed view AND any leaked image/text is caught!
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        let outsidePNG = try makeSolidPNGData(width: 96, height: 96, red: 240, green: 20, blue: 20)
        let outsidePic = Picture(format: .png, scale: 1.0, bytes: outsidePNG)
        sheet.images = [outsidePic]

        sheet.root.grid?.cells[0].text = zoomedRootTitle
        var zoomedGrid = try Grid(cols: 2, rows: 2)
        zoomedGrid.cells[0].text = "\(zoomedAlpha) -> \(zoomedBeta) / \(outsideSentinel.prefix(7))"
        // Attach two internal links on [0, 0]: one targeting in-view ZOOMED_SUBGRID_BETA, one targeting out-of-view outsideSentinel!
        let betaStart = zoomedAlpha.count + 4
        let outStart = betaStart + zoomedBeta.count + 3
        zoomedGrid.cells[0].links = [
            TextLink(start: betaStart, length: zoomedBeta.count, internalLink: true, target: zoomedBeta),
            TextLink(start: outStart, length: 7, internalLink: true, target: outsideSentinel)
        ]
        zoomedGrid.cells[1].text = zoomedBeta
        zoomedGrid.cells[2].type = 6
        zoomedGrid.cells[2].text = "=10+32"
        zoomedGrid.cells[3].text = "ZOOMED_LEAF"
        zoomedGrid.cells[3].note = "Zoomed note text"
        sheet.root.grid?.cells[0].grid = zoomedGrid

        sheet.root.grid?.cells[1].text = outsideSentinel
        sheet.root.grid?.cells[1].image = 0
        var outsideGrid = try Grid(cols: 4, rows: 6)
        for i in 0..<outsideGrid.cells.count {
            outsideGrid.cells[i].text = "\(outsideExtra)_\(i)_\(outsideSentinel)"
        }
        sheet.root.grid?.cells[1].grid = outsideGrid

        let docURL = tempDir.appendingPathComponent("zoomed-export-fixture.cts")
        try writeSheet(sheet, to: docURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        defer { session.stop() }

        _ = try session.command("openFile", args: ["path": docURL.path])

        // First capture full-root PNG & WebP dimensions as baseline before zooming in
        let rootPNGURL = tempDir.appendingPathComponent("root_baseline.png")
        let rootWebPURL = tempDir.appendingPathComponent("root_baseline.webp")
        _ = try session.command("exportFile", args: ["commandID": "EXPIMAGE", "path": rootPNGURL.path])
        _ = try session.command("exportFile", args: ["commandID": "EXPIMAGE", "path": rootWebPURL.path])
        let rootPNGDims = try imagePixelDimensions(try Data(contentsOf: rootPNGURL))
        let rootWebPDims = try webpVP8LDimensions(try Data(contentsOf: rootWebPURL))

        // Now zoom into subgrid [0] (`doc.view = [0]`)!
        let zoomedState = try session.command("jumpToOutlinePath", args: ["path": [0]])
        XCTAssertEqual(zoomedState["view"] as? [Int], [0])

        let exportDir = tempDir.appendingPathComponent("zoomed_exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        func runExport(_ commandID: String, filename: String) throws -> URL {
            let outURL = exportDir.appendingPathComponent(filename)
            _ = try session.command("exportFile", args: ["commandID": commandID, "path": outURL.path])
            XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path), "\(commandID) failed to create \(filename)")
            return outURL
        }

        // 1. EXPXML
        let xmlText = try String(contentsOf: try runExport("EXPXML", filename: "out.xml"), encoding: .utf8)
        XCTAssertTrue(xmlText.contains(zoomedRootTitle))
        XCTAssertTrue(xmlText.contains(zoomedAlpha))
        XCTAssertTrue(xmlText.contains(zoomedBeta))
        XCTAssertFalse(xmlText.contains(outsideSentinel), "EXPXML leaked outside sibling text")
        XCTAssertFalse(xmlText.contains(outsideExtra), "EXPXML leaked outside sibling subgrid")

        // 2. EXPHTMLT
        let htmlT = try String(contentsOf: try runExport("EXPHTMLT", filename: "out_t.html"), encoding: .utf8)
        XCTAssertTrue(htmlT.contains(zoomedAlpha))
        XCTAssertTrue(htmlT.contains(zoomedBeta))
        XCTAssertTrue(htmlT.contains("42"))
        XCTAssertTrue(htmlT.contains("href=\"#cell0\""), "In-view internal link must remain anchored in EXPHTMLT")
        XCTAssertFalse(htmlT.contains("href=\"#cell1\""), "Out-of-view internal link must NOT receive an anchor")
        XCTAssertFalse(htmlT.contains(outsideSentinel), "EXPHTMLT leaked outside sibling text")

        // 3. EXPHTMLTE (separate directory to verify zero outside sidecar PNG images written!)
        let htmlTEDir = exportDir.appendingPathComponent("htmlte", isDirectory: true)
        try FileManager.default.createDirectory(at: htmlTEDir, withIntermediateDirectories: true)
        let htmlTEURL = htmlTEDir.appendingPathComponent("out_te.html")
        _ = try session.command("exportFile", args: ["commandID": "EXPHTMLTE", "path": htmlTEURL.path])
        let htmlTE = try String(contentsOf: htmlTEURL, encoding: .utf8)
        XCTAssertTrue(htmlTE.contains(zoomedAlpha))
        XCTAssertFalse(htmlTE.contains(outsideSentinel), "EXPHTMLTE leaked outside sibling text")
        let htmlTEFiles = try FileManager.default.contentsOfDirectory(atPath: htmlTEDir.path)
        XCTAssertEqual(htmlTEFiles, ["out_te.html"], "EXPHTMLTE must NOT write sidecar images belonging to outside siblings")

        // 4. EXPHTMLTI
        let htmlTI = try String(contentsOf: try runExport("EXPHTMLTI", filename: "out_ti.html"), encoding: .utf8)
        XCTAssertTrue(htmlTI.contains(zoomedAlpha))
        XCTAssertFalse(htmlTI.contains(outsideSentinel), "EXPHTMLTI leaked outside sibling text")
        XCTAssertFalse(htmlTI.contains("data:image/png;base64,"), "EXPHTMLTI must NOT embed outside sibling image")

        // 5. EXPHTMLB
        let htmlB = try String(contentsOf: try runExport("EXPHTMLB", filename: "out_b.html"), encoding: .utf8)
        XCTAssertTrue(htmlB.contains(zoomedAlpha))
        XCTAssertTrue(htmlB.contains("<ul ") && htmlB.contains("<li>"))
        XCTAssertFalse(htmlB.contains(outsideSentinel), "EXPHTMLB leaked outside sibling text")

        // 6. EXPHTMLO
        let htmlO = try String(contentsOf: try runExport("EXPHTMLO", filename: "out_o.html"), encoding: .utf8)
        XCTAssertTrue(htmlO.contains(zoomedRootTitle))
        XCTAssertTrue(htmlO.contains(zoomedAlpha))
        XCTAssertTrue(htmlO.contains("<h1>"))
        XCTAssertFalse(htmlO.contains(outsideSentinel), "EXPHTMLO leaked outside sibling text")

        // 7. EXPSVG
        let svgText = try String(contentsOf: try runExport("EXPSVG", filename: "out.svg"), encoding: .utf8)
        XCTAssertTrue(svgText.contains("<svg"))
        XCTAssertTrue(svgText.contains(zoomedAlpha))
        XCTAssertTrue(svgText.contains(zoomedBeta))
        XCTAssertFalse(svgText.contains(outsideSentinel), "EXPSVG leaked outside sibling text")
        XCTAssertFalse(svgText.contains("data:image/png;base64,"), "EXPSVG must NOT embed outside sibling PNG")
        XCTAssertFalse(svgText.contains("ts-cell-1"), "EXPSVG must NOT anchor outside sibling cell path")

        // 8. EXPPDF
        let pdfURL = try runExport("EXPPDF", filename: "out.pdf")
        let pdfData = try Data(contentsOf: pdfURL)
        XCTAssertTrue(pdfData.starts(with: Data("%PDF-".utf8)), "EXPPDF must emit valid PDF header")
        let pdfDoc = try XCTUnwrap(PDFDocument(data: pdfData))
        let pdfText = pdfDoc.string ?? ""
        XCTAssertTrue(pdfText.contains(zoomedAlpha), "EXPPDF must contain zoomed cell text")
        XCTAssertTrue(pdfText.contains(zoomedBeta), "EXPPDF must contain zoomed sibling text")
        XCTAssertTrue(pdfText.contains("42"), "EXPPDF must contain evaluated zoomed formula")
        XCTAssertFalse(pdfText.contains(outsideSentinel), "EXPPDF leaked outside sibling text")
        XCTAssertFalse(pdfText.contains(outsideExtra), "EXPPDF leaked outside sibling subgrid")
        // Verify raw PDF bytes never emit a dangling destination for outside cell [1] (`ts-cell-1`)
        let pdfASCII = String(decoding: pdfData, as: UTF8.self)
        XCTAssertFalse(pdfASCII.contains("ts-cell-1"), "EXPPDF must NOT emit link destination targeting outside-view cell [1]")

        // 9. EXPIMAGE (PNG)
        let zoomedPNGData = try Data(contentsOf: try runExport("EXPIMAGE", filename: "out.png"))
        XCTAssertTrue(zoomedPNGData.starts(with: Data([0x89, 0x50, 0x4E, 0x47])), "EXPIMAGE .png must emit valid PNG")
        let zoomedPNGDims = try imagePixelDimensions(zoomedPNGData)
        XCTAssertGreaterThan(zoomedPNGDims.width, 0)
        XCTAssertGreaterThan(zoomedPNGDims.height, 0)
        XCTAssertLessThan(
            zoomedPNGDims.width * zoomedPNGDims.height,
            rootPNGDims.width * rootPNGDims.height,
            "Zoomed PNG pixel area must be strictly smaller than full-root PNG containing large outside sibling"
        )

        // 10. EXPIMAGE (WebP)
        let zoomedWebPData = try Data(contentsOf: try runExport("EXPIMAGE", filename: "out.webp"))
        let zoomedWebPDims = try webpVP8LDimensions(zoomedWebPData)
        XCTAssertEqual(zoomedWebPDims.width, zoomedPNGDims.width)
        XCTAssertEqual(zoomedWebPDims.height, zoomedPNGDims.height)
        XCTAssertLessThan(
            zoomedWebPDims.width * zoomedWebPDims.height,
            rootWebPDims.width * rootWebPDims.height,
            "Zoomed WebP pixel area must be strictly smaller than full-root WebP"
        )

        // 11. EXPCSV
        let csvText = try String(contentsOf: try runExport("EXPCSV", filename: "out.csv"), encoding: .utf8)
        XCTAssertTrue(csvText.contains(zoomedAlpha))
        XCTAssertTrue(csvText.contains(zoomedBeta))
        XCTAssertTrue(csvText.contains("\"42\""))
        XCTAssertFalse(csvText.contains(outsideSentinel), "EXPCSV leaked outside sibling text")

        // 12. EXPTSV
        let tsvText = try String(contentsOf: try runExport("EXPTSV", filename: "out.tsv"), encoding: .utf8)
        XCTAssertTrue(tsvText.contains(zoomedAlpha))
        XCTAssertTrue(tsvText.contains(zoomedBeta))
        XCTAssertTrue(tsvText.contains("\t"))
        XCTAssertTrue(tsvText.contains("42"))
        XCTAssertFalse(tsvText.contains(outsideSentinel), "EXPTSV leaked outside sibling text")

        // 13. EXPTEXT
        let plainText = try String(contentsOf: try runExport("EXPTEXT", filename: "out.txt"), encoding: .utf8)
        XCTAssertTrue(plainText.contains(zoomedRootTitle))
        XCTAssertTrue(plainText.contains(zoomedAlpha))
        XCTAssertTrue(plainText.contains("42"))
        XCTAssertFalse(plainText.contains(outsideSentinel), "EXPTEXT leaked outside sibling text")

        // 14. EXPMD
        let mdText = try String(contentsOf: try runExport("EXPMD", filename: "out.md"), encoding: .utf8)
        XCTAssertTrue(mdText.contains(zoomedRootTitle))
        XCTAssertTrue(mdText.contains(zoomedAlpha))
        XCTAssertTrue(mdText.contains("42"))
        XCTAssertFalse(mdText.contains(outsideSentinel), "EXPMD leaked outside sibling text")

        // 15. EXPJSON
        let jsonData = try Data(contentsOf: try runExport("EXPJSON", filename: "out.json"))
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        let parsedJSON = try XCTUnwrap(try JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        XCTAssertEqual(parsedJSON["text"] as? String, zoomedRootTitle)
        XCTAssertTrue(jsonText.contains(zoomedAlpha))
        XCTAssertTrue(jsonText.contains("42"))
        XCTAssertFalse(jsonText.contains(outsideSentinel), "EXPJSON leaked outside sibling text")
    }
}
