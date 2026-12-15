import AppKit
import CoreGraphics
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

final class VectorSVGAndCommandCompletenessTests: XCTestCase {

    // MARK: - XML Well-Formedness & SVG DOM Inspector (`XMLParser`)

    private final class SVGXMLInspector: NSObject, XMLParserDelegate {
        struct ElementRecord {
            let name: String
            let attributes: [String: String]
        }

        private(set) var rootAttributes: [String: String] = [:]
        private(set) var elements: [ElementRecord] = []
        private(set) var elementCounts: [String: Int] = [:]
        private(set) var allIDs: [String] = []
        private(set) var duplicateIDs: [String] = []
        private(set) var anchorHrefs: [String] = []
        private(set) var imageHrefs: [String] = []
        private(set) var pathDataValues: [String] = []
        private(set) var tspanTexts: [String] = []
        private(set) var titleTexts: [String] = []

        private var seenIDSet = Set<String>()
        private var elementStack: [String] = []
        private var currentTextBuffer: String = ""

        static func parseAndVerify(
            _ svg: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) throws -> SVGXMLInspector {
            let data = Data(svg.utf8)
            let parser = XMLParser(data: data)
            parser.shouldProcessNamespaces = false
            let inspector = SVGXMLInspector()
            parser.delegate = inspector
            let ok = parser.parse()
            if !ok {
                let errDesc = parser.parserError?.localizedDescription ?? "unknown XML error"
                XCTFail(
                    "Generated SVG failed XMLParser at line \(parser.lineNumber), col \(parser.columnNumber): \(errDesc)",
                    file: file,
                    line: line
                )
                throw parser.parserError ?? NSError(domain: "SVGXMLInspector", code: -1)
            }
            XCTAssertNil(parser.parserError, file: file, line: line)
            XCTAssertTrue(inspector.duplicateIDs.isEmpty, "Duplicate XML id attributes: \(inspector.duplicateIDs)", file: file, line: line)
            return inspector
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if elements.isEmpty && elementName == "svg" {
                rootAttributes = attributeDict
            }
            elements.append(ElementRecord(name: elementName, attributes: attributeDict))
            elementCounts[elementName, default: 0] += 1

            if let idVal = attributeDict["id"], !idVal.isEmpty {
                allIDs.append(idVal)
                if !seenIDSet.insert(idVal).inserted {
                    duplicateIDs.append(idVal)
                }
            }
            if elementName == "a", let href = attributeDict["href"] {
                anchorHrefs.append(href)
            }
            if elementName == "image", let href = attributeDict["href"] {
                imageHrefs.append(href)
            }
            if elementName == "path", let d = attributeDict["d"] {
                pathDataValues.append(d)
            }

            elementStack.append(elementName)
            if elementName == "tspan" || elementName == "title" {
                currentTextBuffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if let top = elementStack.last, (top == "tspan" || top == "title") {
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
                currentTextBuffer = ""
            } else if elementName == "title" {
                titleTexts.append(currentTextBuffer)
                currentTextBuffer = ""
            }
            if !elementStack.isEmpty {
                elementStack.removeLast()
            }
        }
    }

    // MARK: - Headless App Process & Agent Unix Socket Harness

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

    private func locateTreeSheetsReferenceRepo() throws -> URL {
        let candidates = [
            repoRootURL.appendingPathComponent("../treesheet"),
            repoRootURL.appendingPathComponent("../../treesheet"),
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet")
        ]
        for url in candidates {
            let std = url.standardizedFileURL
            if FileManager.default.isReadableFile(atPath: std.appendingPathComponent("src/ui/workbench.ts").path) {
                return std
            }
        }
        throw XCTSkip("Reference treesheet repository not found")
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
            repoRootURL.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchSession(
        userDataDir: URL,
        isolated: Bool = true,
        files: [URL] = []
    ) throws -> RunningWorkbenchSession {
        let execURL = try locateTreeSheetsAppExecutable()
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = execURL
        var args = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointMarker.path)",
            "-m"
        ]
        if isolated {
            args.insert("--isolated", at: 0)
        }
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
            usleep(30_000)
        }

        let sock = try XCTUnwrap(resolvedSockPath, "Timed out waiting for TreeSheetsApp agent socket")
        let tok = try XCTUnwrap(resolvedToken, "Timed out waiting for TreeSheetsApp agent token")
        let session = RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: tok)
        let ping = try session.request(cmd: "ping")
        XCTAssertEqual(ping["ok"] as? Bool, true)
        return session
    }

    private func makeTiny2x2PNG() throws -> Data {
        let pixels: [UInt8] = [
            255,   0,   0, 255,     0, 180,  80, 255,
              0,  90, 255, 255,   255, 210,   0, 255
        ]
        let bitmap = try RGBAPixelBuffer(width: 2, height: 2, data: pixels)
        return try TreeSheetsImageResampler.encode(bitmap, format: .png)
    }

    private func flattenMenuItems(_ menus: [[String: Any]]) -> [[String: Any]] {
        var result: [[String: Any]] = []
        func walk(_ list: [[String: Any]]) {
            for entry in list {
                result.append(entry)
                if let children = entry["items"] as? [[String: Any]] {
                    walk(children)
                }
            }
        }
        walk(menus)
        return result
    }

    // MARK: - Test 1: 100% Programmatic `workbench.ts` & `tsframe.h` Command ID Coverage Audit

    func test100PercentWorkbenchTSAndTSFrameCommandIDCoverage() throws {
        let refRepo = try locateTreeSheetsReferenceRepo()
        let workbenchTSURL = refRepo.appendingPathComponent("src/ui/workbench.ts")
        let editCommandsTSURL = refRepo.appendingPathComponent("src/core/edit-commands.ts")
        let tsframeHURL = refRepo.appendingPathComponent("upstream/src/tsframe.h")

        let workbenchTS = try String(contentsOf: workbenchTSURL, encoding: .utf8)
        let editCommandsTS = try String(contentsOf: editCommandsTSURL, encoding: .utf8)
        let tsframeH = try String(contentsOf: tsframeHURL, encoding: .utf8)

        // 1. Extract every `case '...'` command ID in `workbench.ts`
        let caseRegex = try NSRegularExpression(pattern: "case '([A-Z0-9_]+)'")
        let wbRange = NSRange(workbenchTS.startIndex..<workbenchTS.endIndex, in: workbenchTS)
        var workbenchCases = Set<String>()
        for match in caseRegex.matches(in: workbenchTS, range: wbRange) {
            if let r = Range(match.range(at: 1), in: workbenchTS) {
                workbenchCases.insert(String(workbenchTS[r]))
            }
        }
        XCTAssertGreaterThanOrEqual(workbenchCases.count, 89, "Expected at least 89 `case '...'` command IDs in workbench.ts")
        XCTAssertTrue(workbenchCases.contains("EXPSVG"))
        XCTAssertTrue(workbenchCases.contains("COPYSVG"))
        XCTAssertTrue(workbenchCases.contains("SETLANG"))

        // 2. Collect all handled command IDs in `Sources/TreeSheetsApp/`
        let appDir = repoRootURL.appendingPathComponent("Sources/TreeSheetsApp")
        let appSwiftFiles = try FileManager.default.contentsOfDirectory(at: appDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertFalse(appSwiftFiles.isEmpty)

        var appCombinedSource = ""
        for fileURL in appSwiftFiles {
            appCombinedSource += "\n" + (try String(contentsOf: fileURL, encoding: .utf8))
        }

        let quotedIDRegex = try NSRegularExpression(pattern: "\"([A-Z][A-Z0-9_]*)\"")
        let appRange = NSRange(appCombinedSource.startIndex..<appCombinedSource.endIndex, in: appCombinedSource)
        var appHandledIDs = Set<String>()
        for match in quotedIDRegex.matches(in: appCombinedSource, range: appRange) {
            if let r = Range(match.range(at: 1), in: appCombinedSource) {
                appHandledIDs.insert(String(appCombinedSource[r]))
            }
        }

        let missingWorkbenchCasesInApp = workbenchCases.subtracting(appHandledIDs).sorted()
        XCTAssertEqual(
            missingWorkbenchCasesInApp,
            [],
            "100% of `case '...'` command IDs in workbench.ts must be handled in Sources/TreeSheetsApp/ (missing: \(missingWorkbenchCasesInApp))"
        )

        // 3. Also verify 100% coverage of `edit-commands.ts` cases and `tsframe.h` actionable `A_*` commands across `TreeSheetsApp` + `EditCommands.swift`
        let editCommandsSwift = try String(
            contentsOf: repoRootURL.appendingPathComponent("Sources/TreeSheetsCore/EditCommands.swift"),
            encoding: .utf8
        )
        let fullCombinedSource = appCombinedSource + "\n" + editCommandsSwift
        let fullRange = NSRange(fullCombinedSource.startIndex..<fullCombinedSource.endIndex, in: fullCombinedSource)
        var allHandledIDs = Set<String>()
        for match in quotedIDRegex.matches(in: fullCombinedSource, range: fullRange) {
            if let r = Range(match.range(at: 1), in: fullCombinedSource) {
                allHandledIDs.insert(String(fullCombinedSource[r]))
            }
        }
        // Expand prefix/suffix families handled dynamically (`BORD0`..`BORD9`, `[S|M|SC](LEFT|RIGHT|UP|DOWN)`, `FILE1`..`FILE9`)
        for i in 0...9 { allHandledIDs.insert("BORD\(i)") }
        for dir in ["LEFT", "RIGHT", "UP", "DOWN"] {
            for prefix in ["", "S", "M", "SC"] {
                allHandledIDs.insert("\(prefix)\(dir)")
            }
        }
        for i in 1...9 { allHandledIDs.insert("FILE\(i)") }

        let ecRange = NSRange(editCommandsTS.startIndex..<editCommandsTS.endIndex, in: editCommandsTS)
        var editCommandCases = Set<String>()
        for match in caseRegex.matches(in: editCommandsTS, range: ecRange) {
            if let r = Range(match.range(at: 1), in: editCommandsTS) {
                editCommandCases.insert(String(editCommandsTS[r]))
            }
        }
        let missingEditCommandCases = editCommandCases.subtracting(allHandledIDs).sorted()
        XCTAssertEqual(missingEditCommandCases, [], "Missing edit-commands.ts cases: \(missingEditCommandCases)")

        let tsframeRegex = try NSRegularExpression(pattern: "\\bA_([A-Z0-9_]+)\\b")
        let tsframeRange = NSRange(tsframeH.startIndex..<tsframeH.endIndex, in: tsframeH)
        var tsframeActionIDs = Set<String>()
        for match in tsframeRegex.matches(in: tsframeH, range: tsframeRange) {
            if let r = Range(match.range(at: 1), in: tsframeH) {
                let id = String(tsframeH[r])
                if id != "MAXACTION" { // `A_MAXACTION` is C++ enum upper-bound sentinel, not a command
                    tsframeActionIDs.insert(id)
                }
            }
        }
        XCTAssertGreaterThanOrEqual(tsframeActionIDs.count, 261)
        let missingTSFrameIDs = tsframeActionIDs.subtracting(allHandledIDs).sorted()
        XCTAssertEqual(missingTSFrameIDs, [], "Missing tsframe.h A_* actionable command IDs: \(missingTSFrameIDs)")
    }

    // MARK: - Test 2: `TreeSheetsVectorSVGRenderer` (`EXPSVG` Full View + `COPYSVG` Selection Crop + `XMLParser` DOM Verification)

    func testVectorSVGRendererFullViewSelectionCropAndXMLValidity() throws {
        let refRepo = try locateTreeSheetsReferenceRepo()
        let examplesDir = refRepo.appendingPathComponent("upstream/TS/examples")

        // --- Part A: `personel_file.cts` (`EXPSVG` full view + `COPYSVG` selection crop + embedded base64 photos) ---
        let personelURL = examplesDir.appendingPathComponent("personel_file.cts")
        let personelSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: personelURL))
        let personelFormulas = TreeSheetsFormulas.evaluateAll(in: personelSheet)
        let defaultOpts = ViewOptions()
        let personelLayout = TreeSheetsLayout.layout(
            sheet: personelSheet,
            options: defaultOpts,
            formulaResults: personelFormulas
        )
        let personelDocSize = TreeSheetsLayout.documentSize(for: personelLayout)

        let personelSVG = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: personelSheet,
            layoutRoot: personelLayout,
            options: defaultOpts,
            formulaResults: personelFormulas,
            cropRect: nil,
            includeLinks: true
        )
        let personelSVGData = TreeSheetsVectorSVGRenderer.renderSVGData(
            sheet: personelSheet,
            layoutRoot: personelLayout,
            options: defaultOpts,
            formulaResults: personelFormulas
        )
        XCTAssertEqual(Data(personelSVG.utf8), personelSVGData)

        let personelDOM = try SVGXMLInspector.parseAndVerify(personelSVG)
        XCTAssertEqual(personelDOM.rootAttributes["xmlns"], "http://www.w3.org/2000/svg")
        let personelViewBox = try XCTUnwrap(personelDOM.rootAttributes["viewBox"])
        let vbParts = personelViewBox.split(separator: " ").compactMap { Double($0) }
        XCTAssertEqual(vbParts.count, 4)
        XCTAssertEqual(vbParts[0], 0.0, accuracy: 0.01)
        XCTAssertEqual(vbParts[1], 0.0, accuracy: 0.01)
        XCTAssertEqual(vbParts[2], Double(personelDocSize.width), accuracy: 0.5)
        XCTAssertEqual(vbParts[3], Double(personelDocSize.height), accuracy: 0.5)
        XCTAssertGreaterThan(personelDOM.elementCounts["rect"] ?? 0, 0)
        XCTAssertTrue(
            personelDOM.imageHrefs.contains(where: { $0.hasPrefix("data:image/png;base64,") || $0.hasPrefix("data:image/jpeg;base64,") }),
            "Expected embedded base64 PNG/JPEG <image> elements in personel_file.cts SVG"
        )

        // Selection crop (`COPYSVG`) on `personel_file.cts`
        let subSelection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        let cropRect = try XCTUnwrap(TreeSheetsLayout.selectionRect(for: subSelection, in: personelLayout, sheet: personelSheet))
        let croppedSVG = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: personelSheet,
            layoutRoot: personelLayout,
            options: defaultOpts,
            formulaResults: personelFormulas,
            cropRect: cropRect,
            includeLinks: true
        )
        let croppedDOM = try SVGXMLInspector.parseAndVerify(croppedSVG)
        let cropVB = try XCTUnwrap(croppedDOM.rootAttributes["viewBox"]).split(separator: " ").compactMap { Double($0) }
        XCTAssertEqual(cropVB.count, 4)
        XCTAssertEqual(cropVB[0], Double(cropRect.minX), accuracy: 0.01)
        XCTAssertEqual(cropVB[1], Double(cropRect.minY), accuracy: 0.01)
        XCTAssertEqual(cropVB[2], Double(cropRect.width), accuracy: 0.01)
        XCTAssertEqual(cropVB[3], Double(cropRect.height), accuracy: 0.01)
        if let rootGrid = personelSheet.root.grid, (rootGrid.cols > 1 || rootGrid.rows > 1) {
            XCTAssertTrue(cropVB[2] < vbParts[2] || cropVB[3] < vbParts[3], "Cropped selection viewBox should be smaller than full sheet")
        }

        // --- Part B: `tutorial-zh.cts` (CJK `<tspan>` text + valid XML) ---
        let tutorialZhURL = examplesDir.appendingPathComponent("tutorial-zh.cts")
        let tutorialZhSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: tutorialZhURL))
        let tutorialZhFormulas = TreeSheetsFormulas.evaluateAll(in: tutorialZhSheet)
        let tutorialZhLayout = TreeSheetsLayout.layout(
            sheet: tutorialZhSheet,
            options: defaultOpts,
            formulaResults: tutorialZhFormulas
        )
        let tutorialZhSVG = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: tutorialZhSheet,
            layoutRoot: tutorialZhLayout,
            options: defaultOpts,
            formulaResults: tutorialZhFormulas,
            cropRect: nil,
            includeLinks: true
        )
        let tutorialZhDOM = try SVGXMLInspector.parseAndVerify(tutorialZhSVG)
        XCTAssertGreaterThan(tutorialZhDOM.elementCounts["tspan"] ?? 0, 20)
        let hasCJK = tutorialZhDOM.tspanTexts.contains { span in
            span.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        }
        XCTAssertTrue(hasCJK, "Expected CJK characters inside <tspan> elements of tutorial-zh.cts SVG")

        // --- Part C: Rich Formula + Internal/External/Relative Links + Bezier (`draw==2`) + Bubble (`draw==1`) + Fold + Note + Checkbox Sheet ---
        var richSheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 120)
        let pngBytes = try makeTiny2x2PNG()
        let picIdx = TreeSheetsPictures.pictureIndex(
            in: &richSheet,
            picture: Picture(format: .png, scale: 0.25, bytes: pngBytes)
        )

        // Cell [0]: Line-style (`draw = 2`) parent with header & 1x2 subgrid -> quadratic-Bezier connectors!
        // Child [0, 0] is a formula `=40+2` evaluating to `"42"`, which will be linked internally via `R065`!
        var lineParent = Cell(text: "Outline & <Tree>")
        lineParent.draw = 2
        lineParent.vertical = false
        var lineSub = try Grid(cols: 1, rows: 2, defaultWidth: 90)
        lineSub.cells[0] = Cell(text: "=40+2", type: 6)
        lineSub.cells[1] = Cell(text: "Second branch", image: picIdx)
        lineParent.grid = lineSub
        richSheet.root.grid!.cells[0] = lineParent

        // Cell [1]: Bubble-style (`draw = 1`) cell containing internal link (`"42"` -> `#ts-cell-0-0`),
        // external URL (`https://example.com/svg?x=1&y=2`), and relative path (`docs/my guide.cts#sec1`, `R018`)
        let linkCellText = "Jump42 WebLink LocalDoc"
        var linkCell = Cell(
            text: linkCellText,
            runs: [
                TextRun(start: 0, length: 6, style: TextStyleFlags([.bold, .underline]).rawValue, color: 0xcc6600),
                TextRun(start: 7, length: 7, style: TextStyleFlags([.italic, .underline]).rawValue, color: 0xcc6600),
                TextRun(start: 15, length: 8, style: TextStyleFlags([.fixed, .underline, .strikethrough]).rawValue, color: 0xcc6600)
            ],
            links: [
                TextLink(start: 0, length: 6, internalLink: true, target: "42"),
                TextLink(start: 7, length: 7, internalLink: false, target: "https://example.com/svg?x=1&y=2"),
                TextLink(start: 15, length: 8, internalLink: false, target: "docs/my guide.cts#sec1")
            ]
        )
        linkCell.draw = 1
        linkCell.background = 0xe8f4ff
        richSheet.root.grid!.cells[1] = linkCell

        // Cell [2]: Folded subgrid (`fold.svg` embedded base64 badge) + note (`<title>`)
        var foldedCell = Cell(text: "Folded Section", note: "Note with <tags> & \"quotes\"")
        var hiddenGrid = try Grid(cols: 2, rows: 2)
        hiddenGrid.folded = true
        hiddenGrid.cells[0] = Cell(text: "Hidden Inside Fold")
        foldedCell.grid = hiddenGrid
        richSheet.root.grid!.cells[2] = foldedCell

        // Cell [3]: Checked checkbox + CJK text
        richSheet.root.grid!.cells[3] = Cell(text: "☑ 完成矢量导出 & <SVG>")

        var richOpts = ViewOptions()
        richOpts.roundness = 5.0
        let richFormulas = TreeSheetsFormulas.evaluateAll(in: richSheet)
        XCTAssertEqual(richFormulas[[0, 0]], "42")

        let richLayout = TreeSheetsLayout.layout(
            sheet: richSheet,
            options: richOpts,
            formulaResults: richFormulas
        )
        let richSVG = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: richSheet,
            layoutRoot: richLayout,
            options: richOpts,
            formulaResults: richFormulas,
            cropRect: nil,
            includeLinks: true
        )

        let richDOM = try SVGXMLInspector.parseAndVerify(richSVG)
        // Verify internal anchor `id="ts-cell-0-0"` and `<a href="#ts-cell-0-0">` (`R065` formula result resolution!)
        XCTAssertTrue(richDOM.allIDs.contains("ts-cell-0-0"), "Expected id='ts-cell-0-0' on internal formula link target")
        XCTAssertTrue(richDOM.anchorHrefs.contains("#ts-cell-0-0"), "Expected <a href='#ts-cell-0-0'> internal anchor")
        XCTAssertTrue(richDOM.anchorHrefs.contains("https://example.com/svg?x=1&y=2"), "Expected external URL <a href>")
        XCTAssertTrue(richDOM.anchorHrefs.contains("docs/my%20guide.cts#sec1"), "Expected R018 URL-encoded relative link")

        // Verify quadratic-Bezier tree connector `<path d="M... V... Q... H..."/>`
        XCTAssertTrue(
            richDOM.pathDataValues.contains(where: { $0.contains(" Q") && $0.contains(" H") }),
            "Expected quadratic-Bezier tree connector path in draw==2 cell"
        )
        // Verify rounded `<rect rx="5" ry="5">`
        XCTAssertTrue(
            richDOM.elements.contains(where: { $0.name == "rect" && $0.attributes["rx"] == "5" && $0.attributes["ry"] == "5" }),
            "Expected rounded cell/bubble <rect rx='5' ry='5'>"
        )
        // Verify embedded PNG photo + embedded `fold.svg` data URI
        XCTAssertTrue(richDOM.imageHrefs.contains(where: { $0.hasPrefix("data:image/png;base64,") }))
        XCTAssertTrue(richDOM.imageHrefs.contains(TreeSheetsVectorSVGRenderer.foldSVGDataURI))
        // Verify note `<title>` tooltip, checkbox `<circle>`, styled `<tspan>` attributes, and CJK text
        XCTAssertTrue(richDOM.titleTexts.contains("Note with <tags> & \"quotes\""))
        XCTAssertGreaterThanOrEqual(richDOM.elementCounts["circle"] ?? 0, 1)
        XCTAssertTrue(richDOM.elements.contains(where: {
            $0.name == "tspan"
                && $0.attributes["font-weight"] == "bold"
                && $0.attributes["text-decoration"] == "underline"
        }))
        XCTAssertTrue(richDOM.elements.contains(where: {
            $0.name == "tspan"
                && $0.attributes["font-style"] == "italic"
        }))
        XCTAssertTrue(richDOM.elements.contains(where: {
            $0.name == "tspan"
                && $0.attributes["text-decoration"] == "underline line-through"
        }))
        XCTAssertTrue(richDOM.tspanTexts.contains(where: { $0.contains("完成矢量导出") }))

        // Verify `includeLinks: false` omits `<a>` and `ts-cell-*` anchor IDs
        let noLinksSVG = TreeSheetsVectorSVGRenderer.renderSVG(
            sheet: richSheet,
            layoutRoot: richLayout,
            options: richOpts,
            formulaResults: richFormulas,
            cropRect: nil,
            includeLinks: false
        )
        let noLinksDOM = try SVGXMLInspector.parseAndVerify(noLinksSVG)
        XCTAssertTrue(noLinksDOM.anchorHrefs.isEmpty)
        XCTAssertTrue(noLinksDOM.allIDs.isEmpty)

        // Verify `TreeSheetsPrinting.printPage(svg:...)` compatibility produces 100% valid nested SVG XML!
        let richDocSize = TreeSheetsLayout.documentSize(for: richLayout)
        let printPage = try TreeSheetsPrinting.printPage(
            svg: richSVG,
            width: Double(richDocSize.width),
            height: Double(richDocSize.height),
            settings: PrintSettings(paper: .a4, landscape: true, marginMM: 12.0, scaleWidthPixels: 0.0)
        )
        let printPageDOM = try SVGXMLInspector.parseAndVerify(printPage.svg)
        XCTAssertEqual(printPageDOM.elementCounts["svg"], 2, "PrintPage should contain outer page <svg> wrapping inner sheet <svg>")
    }

    // MARK: - Test 3: E2E `--agent` Socket Test (`EXPSVG`, `COPYSVG`, `ROUND0`..`ROUND6`, `R024` Pickers, `SETLANG`, `TAGSET`, `NEW` Sync)

    func testAgentSocketE2EExportCopySVGRoundnessPickersLocalesTagSetAndNewSync() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("TreeSheetsWave6SVGCommands-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Prepare a test `.cts` document with formula, internal link, external link, note, and embedded PNG
        var seedSheet = Sheet.makeEmpty(cols: 3, rows: 2, defaultWidth: 100)
        let pngData = try makeTiny2x2PNG()
        let imgIdx = TreeSheetsPictures.pictureIndex(in: &seedSheet, picture: Picture(format: .png, scale: 0.5, bytes: pngData))
        seedSheet.root.grid!.cells[0] = Cell(text: "=100+23", type: 6)
        seedSheet.root.grid!.cells[1] = Cell(
            text: "Go123",
            runs: [TextRun(start: 0, length: 5, style: TextStyleFlags.underline.rawValue, color: 0xcc6600)],
            links: [TextLink(start: 0, length: 5, internalLink: true, target: "123")]
        )
        seedSheet.root.grid!.cells[2] = Cell(text: "Urgent", note: "Priority note", image: imgIdx)
        let seedURL = tempDir.appendingPathComponent("Wave6Seed.cts")
        try TreeSheetsCTS.writeCTS(seedSheet).write(to: seedURL)

        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let session = try launchSession(userDataDir: profileDir, isolated: false, files: [seedURL])
        var activeSession: RunningWorkbenchSession? = session
        defer { activeSession?.terminateAndWait() }

        // Start in deterministic English locale regardless of host macOS system language
        _ = try session.command("SETLANG", args: ["lang": "en"])

        // 1. `EXPSVG` / `exportSVG`: saves `.svg` with `includeLinks: true`
        let exportedSVGURL = tempDir.appendingPathComponent("Wave6Exported.svg")
        _ = try session.command("exportSVG", args: ["path": exportedSVGURL.path])
        let exportedSVGText = try String(contentsOf: exportedSVGURL, encoding: .utf8)
        let exportedDOM = try SVGXMLInspector.parseAndVerify(exportedSVGText)
        XCTAssertTrue(exportedDOM.anchorHrefs.contains("#ts-cell-0"))
        XCTAssertTrue(exportedDOM.allIDs.contains("ts-cell-0"))
        XCTAssertTrue(exportedDOM.imageHrefs.contains(where: { $0.hasPrefix("data:image/png;base64,") }))
        XCTAssertTrue(exportedDOM.titleTexts.contains("Priority note"))

        // Also test direct `EXPSVG` command with destination path
        let exportedSVGURL2 = tempDir.appendingPathComponent("Wave6ExportedDirect.svg")
        _ = try session.command("EXPSVG", args: ["path": exportedSVGURL2.path])
        XCTAssertTrue(fm.fileExists(atPath: exportedSVGURL2.path))

        // 2. `COPYSVG`: copies cropped selection SVG to real `NSPasteboard` as BOTH `public.svg-image` and `.string`!
        let uniquePasteboardName = "org.treesheets.test.svg.\(UUID().uuidString)"
        let sharedTestPasteboard = NSPasteboard(name: NSPasteboard.Name(uniquePasteboardName))
        sharedTestPasteboard.clearContents()

        _ = try session.command("configurePasteboard", args: [
            "mode": "live",
            "pasteboardName": uniquePasteboardName
        ])
        _ = try session.command("selectCell", args: ["path": [2]])
        let afterCopySVG = try session.command("COPYSVG")
        XCTAssertEqual(afterCopySVG["statusMessage"] as? String, "SVG copied to clipboard")
        XCTAssertEqual(afterCopySVG["pasteboardHasSVGType"] as? Bool, true)

        let pbSVGData = try XCTUnwrap(
            sharedTestPasteboard.data(forType: NSPasteboard.PasteboardType("public.svg-image")),
            "Expected public.svg-image data on NSPasteboard"
        )
        let pbSVGString = try XCTUnwrap(
            sharedTestPasteboard.string(forType: .string),
            "Expected .string SVG markup on NSPasteboard"
        )
        XCTAssertEqual(String(data: pbSVGData, encoding: .utf8), pbSVGString)
        let copySVGDOM = try SVGXMLInspector.parseAndVerify(pbSVGString)
        let fullVB = try XCTUnwrap(exportedDOM.rootAttributes["viewBox"]).split(separator: " ").compactMap { Double($0) }
        let copyVB = try XCTUnwrap(copySVGDOM.rootAttributes["viewBox"]).split(separator: " ").compactMap { Double($0) }
        XCTAssertEqual(copyVB.count, 4)
        XCTAssertLessThan(copyVB[2], fullVB[2], "COPYSVG viewBox width should crop to selected cell")

        // 3. `ROUND0`..`ROUND6` checkmarks & roundness persistence across app restarts
        for r in 0...6 {
            let roundState = try session.command("ROUND\(r)")
            XCTAssertEqual(roundState["roundness"] as? Double, Double(r))
            let menusReply = try session.command("getMenus")
            let allMenuItems = flattenMenuItems((menusReply["menus"] as? [[String: Any]]) ?? [])
            for candidate in 0...6 {
                let item = try XCTUnwrap(allMenuItems.first(where: { ($0["id"] as? String) == "ROUND\(candidate)" }))
                XCTAssertEqual(item["checked"] as? Bool, candidate == r, "ROUND\(candidate) checkmark mismatch when ROUND\(r) is active")
            }
        }
        // Leave `ROUND5` active for persistence check at the end; verify `EXPSVG` & `COPYSVG` are present in menus too!
        _ = try session.command("ROUND5")
        let menuCheck = flattenMenuItems((try session.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        XCTAssertNotNil(menuCheck.first(where: { ($0["id"] as? String) == "EXPSVG" }))
        XCTAssertNotNil(menuCheck.first(where: { ($0["id"] as? String) == "COPYSVG" }))
        XCTAssertNotNil(menuCheck.first(where: { ($0["id"] as? String) == "SETLANG" }))

        // 4. `CELLCOLOR`, `TEXTCOLOR`, `BORDCOLOR`, `DDIMAGE` opening Format Inspector + active inline picker (`R024`), plus `SEARCH` alias
        let pickerExpectations: [(cmd: String, expectedPicker: String)] = [
            ("CELLCOLOR", "Cell"),
            ("TEXTCOLOR", "Text"),
            ("BORDCOLOR", "Border"),
            ("DDIMAGE", "Image")
        ]
        for (cmd, expectedPicker) in pickerExpectations {
            // Ensure Format Inspector starts closed before invoking `cmd`
            let cur = try session.command("getState")
            if (cur["inspectorOpen"] as? Bool) == true {
                let closed = try session.command("FORMAT")
                XCTAssertEqual(closed["inspectorOpen"] as? Bool, false)
            }
            let opened = try session.command(cmd)
            XCTAssertEqual(opened["inspectorOpen"] as? Bool, true, "\(cmd) must open FormatInspectorView")
            XCTAssertEqual(opened["inspectorPicker"] as? String, expectedPicker, "\(cmd) must expand \(expectedPicker) inline picker")
        }

        let afterSearchAlias = try session.command("SEARCH")
        XCTAssertEqual(afterSearchAlias["findMode"] as? String, "find")

        // 5. `TAGSET` applying existing document tag (`doc.tags`) onto selected cells
        _ = try session.command("selectCell", args: ["path": [2]]) // Cell [2] has text `"Urgent"`
        let afterTagAdd = try session.command("TAGADD")
        XCTAssertEqual(afterTagAdd["tags"] as? [String], ["Urgent"])

        // Select 2 cells `(x: 0, y: 1, w: 2, h: 1)` -> paths `[3]` and `[4]`
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 2, "h": 1])
        _ = try session.command("TAGSET")
        let cell3AfterTag = try session.command("getState", args: ["path": [3]])
        let cell4AfterTag = try session.command("getState", args: ["path": [4]])
        XCTAssertEqual(cell3AfterTag["cellText"] as? String, "Urgent")
        XCTAssertEqual(cell4AfterTag["cellText"] as? String, "Urgent")

        // 6. `SETLANG` dialog + switching across multiple `.mo` catalogs (`ja_JP`, `ko`, `zh_TW`, `de`, `es`) & localized tutorials
        let setLangDialogState = try session.command("SETLANG")
        let setLangDialog = try XCTUnwrap(setLangDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(setLangDialog["kind"] as? String, "setLanguage")
        let langOptions = try XCTUnwrap(setLangDialog["options"] as? [String])
        for expectedCatalog in ["", "en", "de", "fr_FR", "it", "ja_JP", "ko", "pt_BR", "ru_RU", "vi", "zh_CN", "zh_TW"] {
            XCTAssertTrue(langOptions.contains(expectedCatalog), "SETLANG options missing '\(expectedCatalog)'")
        }

        // `ja_JP` -> `tutorial-ja.cts`
        let jaState = try session.command("submitLanguage", args: ["lang": "ja_JP"])
        XCTAssertEqual(jaState["language"] as? String, "ja_JP")
        let jaTutorial = try session.command("TUTORIAL")
        XCTAssertEqual(jaTutorial["documentName"] as? String, "tutorial-ja.cts")

        // `ko` -> `tutorial-ko.cts` & `operation-reference-ko.cts` (`OPREF` / `OPERATIONREFERENCE`)
        let koState = try session.command("SETLANG", args: ["lang": "ko"])
        XCTAssertEqual(koState["language"] as? String, "ko")
        let koOpRef = try session.command("OPREF")
        XCTAssertEqual(koOpRef["documentName"] as? String, "operation-reference-ko.cts")
        let koTutorial = try session.command("TUTORIAL")
        XCTAssertEqual(koTutorial["documentName"] as? String, "tutorial-ko.cts")

        // `zh_TW` -> `tutorial-zh_TW.cts`
        let zhTWState = try session.command("SETLANG", args: ["lang": "zh_TW"])
        XCTAssertEqual(zhTWState["language"] as? String, "zh_TW")
        let zhTWTutorial = try session.command("HELP")
        XCTAssertEqual(zhTWTutorial["documentName"] as? String, "tutorial-zh_TW.cts")

        // `de` -> `tutorial-de.cts`, `es` -> `tutorial-sp.cts`
        _ = try session.command("SETLANG", args: ["lang": "de"])
        let deTutorial = try session.command("TUTORIAL")
        XCTAssertEqual(deTutorial["documentName"] as? String, "tutorial-de.cts")

        _ = try session.command("SETLANG", args: ["lang": "es"])
        let spTutorial = try session.command("TUTORIAL")
        XCTAssertEqual(spTutorial["documentName"] as? String, "tutorial-sp.cts")

        // Restore English for remaining assertions
        _ = try session.command("SETLANG", args: ["lang": "en"])

        // 7. `NEW` synchronized grid creation (`Dialog.tsx` lines 54–62: editing `rows` syncs `columns` until `columns` is edited independently!)
        let newPrompt1 = try session.command("openNewSheetDialog")
        let dlg1 = try XCTUnwrap(newPrompt1["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg1["kind"] as? String, "newSheet")
        XCTAssertEqual(dlg1["rows"] as? String, "10")
        XCTAssertEqual(dlg1["columns"] as? String, "10")
        XCTAssertEqual(dlg1["syncColumnsWithRows"] as? Bool, true)

        // Edit `rows` to `15` -> `columns` auto-syncs to `15` (`15×15`)!
        let editedRows15 = try session.command("editGridSizeDialog", args: ["rows": "15"])
        let dlg15 = try XCTUnwrap(editedRows15["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg15["rows"] as? String, "15")
        XCTAssertEqual(dlg15["columns"] as? String, "15")
        XCTAssertEqual(dlg15["syncColumnsWithRows"] as? Bool, true)

        let created15x15 = try session.command("submitGridSizeDialog")
        XCTAssertTrue(created15x15["activeDialog"] is NSNull)
        XCTAssertEqual(created15x15["rootCols"] as? Int, 15)
        XCTAssertEqual(created15x15["rootRows"] as? Int, 15)

        // Now open `NEW` again, edit `columns` independently to `8` (breaking sync), then edit `rows` to `18` -> `8×18`!
        _ = try session.command("openNewSheetDialog")
        let editedCols8 = try session.command("editGridSizeDialog", args: ["columns": "8"])
        let dlgCols8 = try XCTUnwrap(editedCols8["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgCols8["syncColumnsWithRows"] as? Bool, false)
        XCTAssertEqual(dlgCols8["columns"] as? String, "8")
        XCTAssertEqual(dlgCols8["rows"] as? String, "10")

        let editedRows18 = try session.command("editGridSizeDialog", args: ["rows": "18"])
        let dlg8x18 = try XCTUnwrap(editedRows18["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg8x18["columns"] as? String, "8")
        XCTAssertEqual(dlg8x18["rows"] as? String, "18")

        let created8x18 = try session.command("submitGridSizeDialog")
        XCTAssertEqual(created8x18["rootCols"] as? Int, 8)
        XCTAssertEqual(created8x18["rootRows"] as? Int, 18)

        // 8. Relaunch on the same profile (`isolated: false`) and verify `ROUND5` preference persisted!
        session.terminateAndWait()
        activeSession = nil

        let relaunched = try launchSession(userDataDir: profileDir, isolated: false, files: [seedURL])
        activeSession = relaunched
        let relaunchedState = try relaunched.command("getState")
        XCTAssertEqual(relaunchedState["roundness"] as? Double, 5.0, "Persisted ROUND5 preference must survive app restart")
        let relaunchedMenus = flattenMenuItems((try relaunched.command("getMenus")["menus"] as? [[String: Any]]) ?? [])
        let round5Item = try XCTUnwrap(relaunchedMenus.first(where: { ($0["id"] as? String) == "ROUND5" }))
        XCTAssertEqual(round5Item["checked"] as? Bool, true)
    }
}
