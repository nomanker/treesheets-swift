import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 29 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Full 9-Color `Options > Colors…` (`A_COLORS`, `upstream/src/system.h:87-114`, `wxtools.h:474-505`,
///    `tsframe.h:751-756, 1625-1630`): `ViewOptions` defaults, backward-compatible `Codable`, layout/SVG color wiring,
///    resilient persistence across restarts, `Defaults` reset, and Simplified/Traditional Chinese localization.
/// 2. `Undo` / `Redo` `ScrollOrZoom()` & Empty-Stack Status Messages (`upstream/src/document.h:2495-2510, 4583-4589`):
///    auto zoom-out to deepest shared ancestor, folded view preservation, unfolding ancestors, and localized
///    `"Nothing more to undo."` / `"Nothing more to redo."` messages.
/// 3. `COPYSVG` (`GetSubSVG`) `DS_BLOBLINE` Ancestor Background Walk & RTL `textLength` Guard (`upstream/src/document.h:1947-1989`):
///    walking up `draw == 2` ancestors stopping at `view` root, omitting backdrop rect only when every selected cell
///    is `DS_GRID` with a contrasting background, and emitting valid RTL Hebrew/Arabic SVG without `textLength`.
final class Wave29UpstreamCppParityTests: XCTestCase {

    // MARK: - XML Inspector Helper

    private final class SimpleSVGInspector: NSObject, XMLParserDelegate {
        var parseError: Error?
        var rootAttributes: [String: String] = [:]
        var rectFills: [(x: String?, y: String?, width: String?, height: String?, fill: String?)] = []
        var textElements: [(direction: String?, hasTextLength: Bool)] = []
        var tspanFills: [String] = []
        var tspanTexts: [String] = []
        var currentTextBuffer: String = ""
        var inTspan = false
        var seenRoot = false

        static func inspect(_ svg: String) throws -> SimpleSVGInspector {
            let inspector = SimpleSVGInspector()
            let parser = XMLParser(data: Data(svg.utf8))
            parser.delegate = inspector
            let ok = parser.parse()
            if !ok {
                throw inspector.parseError ?? parser.parserError ?? NSError(domain: "SVGParse", code: -1)
            }
            return inspector
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if !seenRoot {
                seenRoot = true
                rootAttributes = attributeDict
            }
            switch elementName {
            case "rect":
                rectFills.append((
                    x: attributeDict["x"],
                    y: attributeDict["y"],
                    width: attributeDict["width"],
                    height: attributeDict["height"],
                    fill: attributeDict["fill"]
                ))
            case "text":
                textElements.append((
                    direction: attributeDict["direction"],
                    hasTextLength: attributeDict["textLength"] != nil
                ))
            case "tspan":
                inTspan = true
                currentTextBuffer = ""
                if let f = attributeDict["fill"] {
                    tspanFills.append(f)
                }
            default:
                break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inTspan {
                currentTextBuffer += string
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if elementName == "tspan" {
                tspanTexts.append(currentTextBuffer)
                inTspan = false
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            self.parseError = parseError
        }
    }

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
            throw NSError(domain: "Wave29Test", code: -1, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless TreeSheetsApp agent"])
        }

        let session = RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
        let ping = try session.request(cmd: "ping")
        XCTAssertEqual(ping["ok"] as? Bool, true)
        return session
    }

    // MARK: - Deliverable 1: ViewOptions 8-Color Defaults, Backward-Compatible Codable, Layout & SVG Wiring

    func testWave29ViewOptionsColorDefaultsCodableAndLayoutSVGWiring() throws {
        // 1a. Exact C++ defaults (`upstream/src/system.h:104-114`, native `0xBBGGRR`)
        let defaults = ViewOptions()
        XCTAssertEqual(defaults.cursorColor, 0x00ff00)
        XCTAssertEqual(defaults.hoverShadowColor, 0x808080)
        XCTAssertEqual(defaults.searchColor, 0x0000ff)
        XCTAssertEqual(defaults.linkColor, 0xcc6600)
        XCTAssertEqual(defaults.operationColor, 0x8080ff)
        XCTAssertEqual(defaults.varAssignColor, 0xff8080)
        XCTAssertEqual(defaults.varReadColor, 0xffa0a0)
        XCTAssertEqual(defaults.viewColor, 0x80ff80)
        XCTAssertEqual(TreeSheetsConstants.defaultCustomColor, 0xffffff)

        // 1b. Backward-compatible JSON decoding when the 8 new keys are absent
        let legacyJSON = """
        {"pdf":false,"font":"Helvetica","fixedFont":"Menlo","baseSize":14,"shrink":true,"roundness":4,"centered":true,"fast":false,"innerBorder":true,"thin":true,"scaled":false,"darken":false,"caseSensitive":false,"search":"","hoverShadow":true}
        """
        let decodedLegacy = try JSONDecoder().decode(ViewOptions.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.font, "Helvetica")
        XCTAssertEqual(decodedLegacy.baseSize, 14)
        XCTAssertEqual(decodedLegacy.hoverShadow, true)
        XCTAssertEqual(decodedLegacy.cursorColor, 0x00ff00)
        XCTAssertEqual(decodedLegacy.hoverShadowColor, 0x808080)
        XCTAssertEqual(decodedLegacy.searchColor, 0x0000ff)
        XCTAssertEqual(decodedLegacy.linkColor, 0xcc6600)
        XCTAssertEqual(decodedLegacy.operationColor, 0x8080ff)
        XCTAssertEqual(decodedLegacy.varAssignColor, 0xff8080)
        XCTAssertEqual(decodedLegacy.varReadColor, 0xffa0a0)
        XCTAssertEqual(decodedLegacy.viewColor, 0x80ff80)

        // 1c. Custom 8 colors encode/decode round-trip (and mask high alpha byte)
        let customOpts = ViewOptions(
            search: "needle",
            cursorColor: 0xAA112233,
            hoverShadowColor: 0x223344,
            searchColor: 0x118899,
            linkColor: 0x229944,
            operationColor: 0x3344aa,
            varAssignColor: 0x44bb55,
            varReadColor: 0x55cc66,
            viewColor: 0x6677dd
        )
        let encoded = try JSONEncoder().encode(customOpts)
        let roundTripped = try JSONDecoder().decode(ViewOptions.self, from: encoded)
        XCTAssertEqual(roundTripped.cursorColor, 0x112233)
        XCTAssertEqual(roundTripped.hoverShadowColor, 0x223344)
        XCTAssertEqual(roundTripped.searchColor, 0x118899)
        XCTAssertEqual(roundTripped.linkColor, 0x229944)
        XCTAssertEqual(roundTripped.operationColor, 0x3344aa)
        XCTAssertEqual(roundTripped.varAssignColor, 0x44bb55)
        XCTAssertEqual(roundTripped.varReadColor, 0x55cc66)
        XCTAssertEqual(roundTripped.viewColor, 0x6677dd)

        // 1d. Layout & SVG wiring for semantic cell types, links, search text/checkbox/tiny bars
        var sheet = Sheet.makeEmpty(cols: 4, rows: 3)
        sheet.root.modifyCell(at: [0]) { c in c.text = "+"; c.type = 1 }         // CT_CODE -> operationColor
        sheet.root.modifyCell(at: [1]) { c in c.text = "x"; c.type = 2 }         // CT_VARD -> varAssignColor
        sheet.root.modifyCell(at: [2]) { c in c.text = "vh"; c.type = 3 }        // CT_VIEWH -> viewColor
        sheet.root.modifyCell(at: [3]) { c in c.text = "x"; c.type = 4 }         // CT_VARU -> varReadColor
        sheet.root.modifyCell(at: [4]) { c in c.text = "vv"; c.type = 5 }        // CT_VIEWV -> viewColor
        sheet.root.modifyCell(at: [5]) { c in
            // Link 1 inherits options.linkColor; Link 2 has explicit run color overriding linkColor (`text.h:400`)
            c.text = "AutoLink CustomLink"
            c.links = [
                TextLink(start: 0, length: 8, internalLink: false, target: "https://example.com"),
                TextLink(start: 9, length: 10, internalLink: false, target: "https://example.org")
            ]
            c.runs = [
                TextRun(start: 9, length: 10, style: 0, color: 0x00aa00)
            ]
        }
        sheet.root.modifyCell(at: [6]) { c in c.text = "☐ find needle here" }    // Search match + checkbox
        sheet.root.modifyCell(at: [7]) { c in c.text = "tiny needle"; c.size = 16 } // Tiny search match

        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: customOpts)
        XCTAssertEqual(TreeSheetsLayout.box(for: [0], in: layoutRoot)?.bg, customOpts.operationColor)
        XCTAssertEqual(TreeSheetsLayout.box(for: [1], in: layoutRoot)?.bg, customOpts.varAssignColor)
        XCTAssertEqual(TreeSheetsLayout.box(for: [2], in: layoutRoot)?.bg, customOpts.viewColor)
        XCTAssertEqual(TreeSheetsLayout.box(for: [3], in: layoutRoot)?.bg, customOpts.varReadColor)
        XCTAssertEqual(TreeSheetsLayout.box(for: [4], in: layoutRoot)?.bg, customOpts.viewColor)

        let linkBox = try XCTUnwrap(TreeSheetsLayout.box(for: [5], in: layoutRoot))
        let linkPieces = linkBox.lines.flatMap(\.pieces)
        let autoPiece = try XCTUnwrap(linkPieces.first(where: { $0.text == "AutoLink" }))
        let customPiece = try XCTUnwrap(linkPieces.first(where: { $0.text == "CustomLink" }))
        XCTAssertEqual(autoPiece.color, customOpts.linkColor)
        XCTAssertEqual(customPiece.color, 0x00aa00, "Explicit run color must override options.linkColor (`upstream/src/text.h:400`)")

        let checkBox = try XCTUnwrap(TreeSheetsLayout.box(for: [6], in: layoutRoot))
        XCTAssertTrue(checkBox.found)
        XCTAssertEqual(
            TreeSheetsLayout.resolvedCheckboxColor(for: checkBox, searchColor: customOpts.searchColor),
            customOpts.searchColor
        )

        let tinyBox = try XCTUnwrap(TreeSheetsLayout.box(for: [7], in: layoutRoot))
        XCTAssertTrue(tinyBox.tiny)
        XCTAssertTrue(tinyBox.found)
        XCTAssertEqual(
            TreeSheetsLayout.tinyLineColor(for: tinyBox, in: sheet, searchColor: customOpts.searchColor),
            customOpts.searchColor
        )

        let svg = TreeSheetsVectorSVGRenderer.renderSVG(sheet: sheet, layoutRoot: layoutRoot, options: customOpts)
        let dom = try SimpleSVGInspector.inspect(svg)
        let rectFillsSet = Set(dom.rectFills.compactMap(\.fill))
        XCTAssertTrue(rectFillsSet.contains(TreeSheetsColor.cssHex(customOpts.operationColor)))
        XCTAssertTrue(rectFillsSet.contains(TreeSheetsColor.cssHex(customOpts.varAssignColor)))
        XCTAssertTrue(rectFillsSet.contains(TreeSheetsColor.cssHex(customOpts.varReadColor)))
        XCTAssertTrue(rectFillsSet.contains(TreeSheetsColor.cssHex(customOpts.viewColor)))
        XCTAssertTrue(dom.tspanFills.contains(TreeSheetsColor.cssHex(customOpts.linkColor)))
        XCTAssertTrue(dom.tspanFills.contains(TreeSheetsColor.cssHex(customOpts.searchColor)))
        XCTAssertTrue(svg.contains("stroke=\"\(TreeSheetsColor.cssHex(customOpts.searchColor))\""))
    }

    // MARK: - Deliverable 2: Undo / Redo ScrollOrZoom() & Empty-Stack Status Messages

    func testWave29UndoRedoScrollOrZoomAndEmptyStackMessages() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        var messages: [String] = []
        var opts = EditCommandOptions(message: { messages.append($0) })

        // 2a. Empty undo/redo stack status messages (`upstream/src/document.h:2495-2509`)
        XCTAssertFalse(doc.canUndo)
        XCTAssertFalse(doc.canRedo)
        XCTAssertTrue(try TreeSheetsEditCommands.execute("UNDO", on: doc, options: &opts))
        XCTAssertEqual(messages.last, "Nothing more to undo.")
        XCTAssertTrue(try TreeSheetsEditCommands.execute("REDO", on: doc, options: &opts))
        XCTAssertEqual(messages.last, "Nothing more to redo.")

        // Build nested structure:
        // root [0]: "Alpha"
        // root [1]: subgrid (2x1) -> [1, 0] has nested subgrid (1x1) -> [1, 0, 0] = "Deep"; [1, 1] = "Sibling"
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        try doc.enterGrid(cols: 2, rows: 1)
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        try doc.enterGrid(cols: 1, rows: 1)

        // Edit [1, 1] ("Sibling")
        doc.choose(GridSelection(grid: [1], x: 1, y: 0, w: 1, h: 1))
        doc.change {
            doc.doc.root.modifyCell(at: [1, 1]) { $0.text = "EditedSibling" }
        }

        // Now zoom 2 levels deep into [1, 0] (sibling of [1, 1]!)
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [1]
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1)) // -> [1, 0]
        XCTAssertEqual(doc.doc.view, [1, 0])

        // 2b. UNDO of [1, 1] while zoomed into [1, 0] must zoom out ONLY to deepest common ancestor [1]!
        // (`upstream/src/document.h:889-894, 4583-4585`)
        messages.removeAll()
        XCTAssertTrue(try TreeSheetsEditCommands.execute("UNDO", on: doc, options: &opts))
        XCTAssertEqual(doc.doc.view, [1], "ScrollOrZoom() must zoom out only to deepest ancestor [1] containing [1, 1]")
        XCTAssertEqual(doc.onePath, [1, 1])
        XCTAssertEqual(doc.doc.cell(at: [1, 1])?.text, "")
        XCTAssertEqual(messages.last, "", "Successful undo must clear status message")

        // 2c. Zoom back into [1, 0], then REDO -> view zooms out to [1] to reveal restored selection
        doc.choose(GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1, 0])
        // Re-test redo after editing root [0]:
        _ = doc.zoom(-2)
        XCTAssertEqual(doc.doc.view, [])
        doc.choose(GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1))
        doc.change {
            doc.doc.root.modifyCell(at: [0]) { $0.text = "RootEdited" }
        }
        // Fold [1], then zoom directly into folded [1] (`doc.view = [1]`, selection inside [1])
        doc.doc.root.modifyCell(at: [1]) { $0.grid?.folded = true }
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
        XCTAssertTrue(doc.zoom(1))
        XCTAssertEqual(doc.doc.view, [1])
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, true)

        // 2d. UNDO root [0] while zoomed into FOLDED [1]: must zoom out to [] AND preserve selection on [0]!
        XCTAssertTrue(try TreeSheetsEditCommands.execute("UNDO", on: doc, options: &opts))
        XCTAssertEqual(doc.doc.view, [], "ScrollOrZoom() must zoom out to root [] for root cell [0]")
        XCTAssertEqual(doc.onePath, [0], "Zooming out from folded [1] during undo must NOT overwrite restored selection [0]")
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "")

        // 2e. REDO from root while zoomed into [1] must also work and clear message; second REDO reports empty stack
        XCTAssertTrue(try TreeSheetsEditCommands.execute("REDO", on: doc, options: &opts))
        XCTAssertEqual(doc.doc.cell(at: [0])?.text, "RootEdited")
        XCTAssertEqual(messages.last, "")
        XCTAssertTrue(try TreeSheetsEditCommands.execute("REDO", on: doc, options: &opts))
        XCTAssertEqual(messages.last, "Nothing more to redo.")

        // 2f. Edit inside [1, 1], fold [1], edit [0], undo twice -> must unfold [1] to reveal [1, 1]
        doc.doc.root.modifyCell(at: [1]) { $0.grid?.folded = false }
        doc.choose(GridSelection(grid: [1], x: 1, y: 0, w: 1, h: 1))
        doc.change {
            doc.doc.root.modifyCell(at: [1, 1]) { $0.text = "InsideFolded" }
        }
        doc.doc.root.modifyCell(at: [1]) { $0.grid?.folded = true }
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.doc.cell(at: [1])?.grid?.folded, false, "ScrollOrZoom() must unfold folded ancestors of restored selection")
        XCTAssertEqual(doc.onePath, [1, 1])
    }

    // MARK: - Deliverable 3: COPYSVG (GetSubSVG) DS_BLOBLINE Ancestor Backdrop Walk & RTL textLength Guard

    func testWave29CopySVGBloblineAncestorBackdropAndRTLGuard() throws {
        // Hierarchy:
        // root (bg 0xccdce2) -> [0] DS_GRID (bg 0xffeedd -> CSS #ddeeff)
        //   -> [0, 0] DS_BLOBLINE (draw == 2, bg 0x112233 -> CSS #332211)
        //     -> [0, 0, 0] DS_BLOBLINE (draw == 2, bg 0x445566, text "BlobChild")
        //     -> [0, 0, 1] DS_GRID (draw == 0, bg 0x224466, text "GridChildA")
        //     -> [0, 0, 2] DS_GRID (draw == 0, bg 0x335577, text "GridChildB")
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.background = 0xccdce2
        var leafGrid = try Grid(cols: 3, rows: 1)
        leafGrid.cells[0].draw = 2
        leafGrid.cells[0].background = 0x445566
        leafGrid.cells[0].text = "BlobChild"
        leafGrid.cells[1].draw = 0
        leafGrid.cells[1].background = 0x224466
        leafGrid.cells[1].text = "GridChildA"
        leafGrid.cells[2].draw = 0
        leafGrid.cells[2].background = 0x335577
        leafGrid.cells[2].text = "GridChildB"

        var midGrid = try Grid(cols: 1, rows: 1)
        midGrid.cells[0].draw = 2 // DS_BLOBLINE!
        midGrid.cells[0].background = 0x112233
        midGrid.cells[0].text = "BlobParent"
        midGrid.cells[0].grid = leafGrid

        sheet.root.modifyCell(at: [0]) { c in
            c.draw = 0 // DS_GRID
            c.background = 0xffeedd
            c.text = "GridGrandparent"
            c.grid = midGrid
        }

        let opts = ViewOptions()
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: opts)

        // 3a. Walk past DS_BLOBLINE [0, 0] up to DS_GRID [0] (bg 0xffeedd -> #ddeeff)
        let blobSel = GridSelection(grid: [0, 0], x: 0, y: 0, w: 1, h: 1)
        let backdropA = TreeSheetsVectorSVGRenderer.selectionBackdrop(for: blobSel, in: layoutRoot, sheet: sheet)
        XCTAssertEqual(backdropA.color, 0xffeedd, "Must walk up past DS_BLOBLINE [0,0] to DS_GRID [0]")
        XCTAssertFalse(backdropA.covered, "DS_BLOBLINE selected cell does not cover backdrop")

        let subSVGA = try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: opts,
            selection: blobSel
        )
        let domA = try SimpleSVGInspector.inspect(subSVGA)
        XCTAssertEqual(domA.rectFills.first?.fill, TreeSheetsColor.cssHex(0xffeedd))
        XCTAssertFalse(domA.rectFills.contains(where: { $0.fill == TreeSheetsColor.cssHex(0x112233) }))
        XCTAssertFalse(domA.rectFills.contains(where: { $0.fill == TreeSheetsColor.cssHex(0xccdce2) }))
        XCTAssertTrue(domA.tspanTexts.contains("BlobChild"))
        XCTAssertFalse(domA.tspanTexts.contains("GridGrandparent"), "Selection SVG must not include unselected ancestor text")

        // 3b. When zoomed into DS_BLOBLINE [0, 0] (`sheet.view = [0, 0]`), walk stops at `view` root and uses document background!
        var zoomedSheet = sheet
        zoomedSheet.view = [0, 0]
        let zoomedLayout = TreeSheetsLayout.layout(sheet: zoomedSheet, options: opts)
        let backdropB = TreeSheetsVectorSVGRenderer.selectionBackdrop(for: blobSel, in: zoomedLayout, sheet: zoomedSheet)
        XCTAssertEqual(backdropB.color, 0xccdce2, "DS_BLOBLINE walk must stop at view root and fall back to doc background (`document.h:1972-1976`)")
        XCTAssertFalse(backdropB.covered)
        let subSVGB = try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
            sheet: zoomedSheet,
            layoutRoot: zoomedLayout,
            options: opts,
            selection: blobSel
        )
        let domB = try SimpleSVGInspector.inspect(subSVGB)
        XCTAssertEqual(domB.rectFills.first?.fill, TreeSheetsColor.cssHex(0xccdce2))

        // 3c. Every selected cell is DS_GRID with contrasting background -> `covered == true`, omit backdrop rect!
        let coveredSel = GridSelection(grid: [0, 0], x: 1, y: 0, w: 2, h: 1)
        let backdropC = TreeSheetsVectorSVGRenderer.selectionBackdrop(for: coveredSel, in: layoutRoot, sheet: sheet)
        XCTAssertEqual(backdropC.color, 0xffeedd)
        XCTAssertTrue(backdropC.covered, "Two contrasting DS_GRID cells completely cover the backdrop (`document.h:1978-1983`)")
        let subSVGC = try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: opts,
            selection: coveredSel
        )
        let domC = try SimpleSVGInspector.inspect(subSVGC)
        XCTAssertFalse(
            domC.rectFills.contains(where: { $0.fill == TreeSheetsColor.cssHex(0xffeedd) }),
            "Backdrop rect must be skipped when all selected cells are contrasting DS_GRID cells"
        )
        XCTAssertTrue(domC.rectFills.contains(where: { $0.fill == TreeSheetsColor.cssHex(0x224466) }))
        XCTAssertTrue(domC.rectFills.contains(where: { $0.fill == TreeSheetsColor.cssHex(0x335577) }))

        // 3d. If one DS_GRID cell matches ancestor bg, `covered == false` and backdrop rect IS emitted!
        var matchingSheet = sheet
        matchingSheet.root.modifyCell(at: [0, 0, 2]) { $0.background = 0xffeedd }
        let matchingLayout = TreeSheetsLayout.layout(sheet: matchingSheet, options: opts)
        let backdropD = TreeSheetsVectorSVGRenderer.selectionBackdrop(for: coveredSel, in: matchingLayout, sheet: matchingSheet)
        XCTAssertFalse(backdropD.covered)
        let subSVGD = try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
            sheet: matchingSheet,
            layoutRoot: matchingLayout,
            options: opts,
            selection: coveredSel
        )
        let domD = try SimpleSVGInspector.inspect(subSVGD)
        XCTAssertEqual(domD.rectFills.first?.fill, TreeSheetsColor.cssHex(0xffeedd))

        // 3e. RTL Hebrew & Arabic SVG `<text>` elements must NOT emit `textLength` (`upstream/src/document.h:1947-1962`)
        var rtlSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        rtlSheet.root.modifyCell(at: [0]) { $0.text = "שלום עולם" }
        rtlSheet.root.modifyCell(at: [1]) { $0.text = "مرحبا بالعالم" }
        let rtlLayout = TreeSheetsLayout.layout(sheet: rtlSheet, options: opts)
        let fullRTLSVG = TreeSheetsVectorSVGRenderer.renderSVG(sheet: rtlSheet, layoutRoot: rtlLayout, options: opts)
        let selRTLSVG = try TreeSheetsVectorSVGRenderer.renderSelectionSVG(
            sheet: rtlSheet,
            layoutRoot: rtlLayout,
            options: opts,
            selection: GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1)
        )
        for svgDoc in [fullRTLSVG, selRTLSVG] {
            XCTAssertFalse(svgDoc.contains("textLength"), "RTL SVG must never emit textLength attributes (`document.h:1947-1962`)")
            let rtlDOM = try SimpleSVGInspector.inspect(svgDoc)
            XCTAssertEqual(rtlDOM.textElements.count, 2)
            XCTAssertTrue(rtlDOM.textElements.allSatisfy { $0.direction == "rtl" && !$0.hasTextLength })
            XCTAssertTrue(rtlDOM.tspanTexts.contains("שלום עולם"))
            XCTAssertTrue(rtlDOM.tspanTexts.contains("مرحبا بالعالم"))
        }
    }

    // MARK: - E2E Headless App Test: 9-Color Dialog, Persistence, Defaults, Localization, Undo/Redo & COPYSVG

    func testWave29EndToEndColorsDialogPersistenceUndoScrollAndCopySVG() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave29E2E-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let session1 = try launchSession(userDataDir: tmpDir)
        var session1Stopped = false
        defer { if !session1Stopped { session1.terminateAndWait() } }

        // 1. Explicitly set English first (host macOS may default to zh_CN), then open Options > Colors... (`A_COLORS`)
        _ = try session1.command("setLanguage", args: ["lang": "en"])
        let afterColorsCmd = try session1.command("COLORS")
        let dialog1 = try XCTUnwrap(afterColorsCmd["activeDialog"] as? [String: Any])
        XCTAssertEqual(dialog1["kind"] as? String, "colorsPreferences")
        XCTAssertEqual(dialog1["title"] as? String, "Colors")
        XCTAssertEqual(dialog1["defaultsButton"] as? String, "Defaults")
        XCTAssertEqual(
            dialog1["labels"] as? [String],
            [
                "Cursor",
                "Hover shadow",
                "Search results",
                "Links",
                "Operations",
                "Variable assignments",
                "Variable reads",
                "Views",
                "Custom dropdown color"
            ]
        )

        // 2. Apply all 9 custom colors & verify in state + persisted preferences.json
        let customColors: [String: Int] = [
            "cursorColor": 0x112233,
            "hoverShadowColor": 0x223344,
            "searchColor": 0x334455,
            "linkColor": 0x445566,
            "operationColor": 0x556677,
            "varAssignColor": 0x667788,
            "varReadColor": 0x778899,
            "viewColor": 0x8899aa,
            "customColor": 0x99aabb
        ]
        let afterApply = try session1.command("applyColorPreferences", args: customColors)
        let colorsAfterApply = try XCTUnwrap(afterApply["viewColors"] as? [String: Int])
        XCTAssertEqual(colorsAfterApply, customColors)
        XCTAssertEqual(afterApply["customColor"] as? Int, 0x99aabb)

        // 3. Verify empty-stack UNDO / REDO messages in English, zh_CN, and zh_TW
        let undoEmptyEN = try session1.command("UNDO")
        XCTAssertEqual(undoEmptyEN["statusMessage"] as? String, "Nothing more to undo.")
        let redoEmptyEN = try session1.command("REDO")
        XCTAssertEqual(redoEmptyEN["statusMessage"] as? String, "Nothing more to redo.")

        // Switch to Simplified Chinese (`zh_CN`) and verify localized UNDO/REDO + Colors dialog
        _ = try session1.command("setLanguage", args: ["lang": "zh_CN"])
        let undoEmptyZH = try session1.command("UNDO")
        XCTAssertEqual(undoEmptyZH["statusMessage"] as? String, "没有可撤销的操作。")
        let redoEmptyZH = try session1.command("REDO")
        XCTAssertEqual(redoEmptyZH["statusMessage"] as? String, "没有可重做的操作。")
        let colorsZH = try session1.command("COLORS")
        let dialogZH = try XCTUnwrap(colorsZH["activeDialog"] as? [String: Any])
        XCTAssertEqual(dialogZH["title"] as? String, "颜色")
        XCTAssertEqual(dialogZH["defaultsButton"] as? String, "恢复默认")
        XCTAssertEqual((dialogZH["labels"] as? [String])?.first, "光标")
        XCTAssertEqual((dialogZH["labels"] as? [String])?.last, "自定义下拉颜色")

        // Switch to Traditional Chinese (`zh_TW`) and verify localized UNDO/REDO + Colors dialog
        _ = try session1.command("setLanguage", args: ["lang": "zh_TW"])
        let undoEmptyTW = try session1.command("UNDO")
        XCTAssertEqual(undoEmptyTW["statusMessage"] as? String, "沒有可復原的操作。")
        let redoEmptyTW = try session1.command("REDO")
        XCTAssertEqual(redoEmptyTW["statusMessage"] as? String, "沒有可重做的操作。")
        let colorsTW = try session1.command("COLORS")
        let dialogTW = try XCTUnwrap(colorsTW["activeDialog"] as? [String: Any])
        XCTAssertEqual(dialogTW["title"] as? String, "顏色")
        XCTAssertEqual(dialogTW["defaultsButton"] as? String, "恢復預設")
        XCTAssertEqual((dialogTW["labels"] as? [String])?.first, "游標")
        XCTAssertEqual((dialogTW["labels"] as? [String])?.last, "自訂下拉色彩")

        // Back to English for restart persistence check
        _ = try session1.command("setLanguage", args: ["lang": "en"])
        session1.terminateAndWait()
        session1Stopped = true

        // 4. Restart app with same userDataDir -> verify all 9 colors persisted across restart!
        let session2 = try launchSession(userDataDir: tmpDir)
        defer { session2.terminateAndWait() }
        let state2 = try session2.command("getState")
        let persistedColors = try XCTUnwrap(state2["viewColors"] as? [String: Int])
        XCTAssertEqual(persistedColors, customColors, "All 9 color preferences must persist across restarts")

        // 5. Reset to Defaults -> exact C++ defaults restored!
        let afterDefaults = try session2.command("resetColorPreferencesDefaults")
        let resetColors = try XCTUnwrap(afterDefaults["viewColors"] as? [String: Int])
        XCTAssertEqual(resetColors, [
            "cursorColor": 0x00ff00,
            "hoverShadowColor": 0x808080,
            "searchColor": 0x0000ff,
            "linkColor": 0xcc6600,
            "operationColor": 0x8080ff,
            "varAssignColor": 0xff8080,
            "varReadColor": 0xffa0a0,
            "viewColor": 0x80ff80,
            "customColor": 0xffffff
        ])

        // 6. Live Undo ScrollOrZoom(): edit root [0], create subgrid in [1], zoom into [1], then UNDO -> zooms out to []!
        _ = try session2.command("selectCell", args: ["path": [1]])
        _ = try session2.command("ENTERGRID")
        _ = try session2.command("selectCell", args: ["path": [0]])
        _ = try session2.command("setCellText", args: ["path": [0], "text": "RootBeforeZoom"])
        _ = try session2.command("selectCell", args: ["path": [1]])
        let zoomedIn = try session2.command("ZOOMIN")
        XCTAssertEqual(zoomedIn["view"] as? [Int], [1])

        let afterUndoZoom = try session2.command("UNDO")
        XCTAssertEqual(afterUndoZoom["view"] as? [Int], [], "UNDO from zoomed [1] must ScrollOrZoom() out to []")
        XCTAssertEqual(afterUndoZoom["statusMessage"] as? String, "")
        XCTAssertEqual(afterUndoZoom["cellText"] as? String, "")

        // 7. Live COPYSVG with DS_BLOBLINE parent backdrop via real NSPasteboard
        let pbName = "org.treesheets.wave29.svg.\(UUID().uuidString)"
        let sharedPB = NSPasteboard(name: NSPasteboard.Name(pbName))
        sharedPB.clearContents()
        _ = try session2.command("configurePasteboard", args: ["mode": "live", "pasteboardName": pbName])
        _ = try session2.command("selectCell", args: ["path": [0]])
        _ = try session2.command("applyColor", args: ["target": "cell", "color": 0xffeedd])
        _ = try session2.command("ENTERGRID")
        // Insert a sibling column so [0, 0] is NOT `isAll` and `LS` only sets [0, 0].draw = 2, keeping [0] as DS_GRID!
        _ = try session2.command("INSCOL")
        _ = try session2.command("selectCell", args: ["path": [0, 0]])
        _ = try session2.command("applyColor", args: ["target": "cell", "color": 0x112233])
        _ = try session2.command("LS") // draw == 2 (DS_BLOBLINE)
        _ = try session2.command("ENTERGRID")
        _ = try session2.command("selectCell", args: ["path": [0, 0, 0]])
        _ = try session2.command("setCellText", args: ["path": [0, 0, 0], "text": "שלום"])
        _ = try session2.command("LS")
        _ = try session2.command("COPYSVG")

        let copiedSVG = try XCTUnwrap(sharedPB.string(forType: .string))
        let copiedDOM = try SimpleSVGInspector.inspect(copiedSVG)
        XCTAssertEqual(copiedDOM.rectFills.first?.fill, TreeSheetsColor.cssHex(0xffeedd))
        XCTAssertFalse(copiedSVG.contains("textLength"))
        XCTAssertTrue(copiedDOM.textElements.contains(where: { $0.direction == "rtl" && !$0.hasTextLength }))
    }
}
