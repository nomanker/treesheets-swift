import AppKit
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import TreeSheetsCore

/// Wave 31 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `Export()` default directory (`doc.fileURL` parent -> `openPanelInitialDirectoryURL()` fallback),
///    extensionless auto-append (`expfn.SetExt(fmt)`), and localized `"Export cancelled."` (`upstream/src/document.h:1898-1906`).
/// 2. Multi-file `IMP*` import (`importExchangeFiles`), `TreeSheetsExchange.indented` `defaultWidth` plumbing
///    across root & nested subgrids, and localized `"Open file cancelled."` / `"New file cancelled."` statuses
///    (`upstream/src/document.h:2573-2589, 2612`, `system.h:560, 678-680`).
/// 3. Lossless JPEG pass-through (`LoadImageIntoCell`, `upstream/src/document.h:4772-4796`) preserving exact
///    original JPEG bytes when EXIF orientation is absent or `1`, while decoding/re-encoding `2...8` upright
///    for `R072` EXIF parity, plus clean transcoding of WebP/TIFF/GIF/BMP to PNG (or JPEG when `DEFAULTJPEG`).
/// 4. `CloseDocument()` discard `.tmp` & internal recovery `.cts` cleanup across single-tab discard,
///    close-box discard, and multi-tab window-close discard (`upstream/src/document.h:1891-1896`), ensuring
///    reopening later never prompts for discarded changes.
final class Wave31UpstreamCppParityTests: XCTestCase {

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

        func waitForExit(timeout: TimeInterval = 5.0) {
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
            let tokPath = candidateSock + ".token"
            if FileManager.default.fileExists(atPath: candidateSock),
               let tok = try? String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !tok.isEmpty {
                resolvedSockPath = candidateSock
                resolvedToken = tok
                break
            }
            usleep(25_000)
        }

        let sockPath = try XCTUnwrap(resolvedSockPath, "Agent socket did not appear within timeout")
        let token = try XCTUnwrap(resolvedToken, "Agent auth token did not appear within timeout")
        return RunningWorkbenchSession(process: proc, socketPath: sockPath, tokenPath: sockPath + ".token", token: token)
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Creates a synthetic RGB test image (`width x height`) encoded via ImageIO in the given `UTType`
    /// with an optional EXIF orientation (`1...8`).
    private func makeEncodedImage(
        width: Int,
        height: Int,
        utType: UTType,
        jpegQuality: Double = 0.65,
        exifOrientation: Int? = nil
    ) throws -> Data {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                // Asymmetric quadrant colors so any rotation/mirroring is unmistakable
                if x < width / 2 && y < height / 2 {
                    rgba[idx] = 220; rgba[idx + 1] = 40; rgba[idx + 2] = 40 // Red top-left
                } else if x >= width / 2 && y < height / 2 {
                    rgba[idx] = 40; rgba[idx + 1] = 190; rgba[idx + 2] = 60 // Green top-right
                } else if x < width / 2 && y >= height / 2 {
                    rgba[idx] = 40; rgba[idx + 1] = 80; rgba[idx + 2] = 220 // Blue bottom-left
                } else {
                    rgba[idx] = 235; rgba[idx + 1] = 210; rgba[idx + 2] = 40 // Yellow bottom-right
                }
                rgba[idx + 3] = 255
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cgImage: CGImage = try rgba.withUnsafeMutableBytes { rawPtr in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: width * 4,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ),
                  let img = ctx.makeImage() else {
                throw NSError(domain: "Wave31Image", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to build CGImage"])
            }
            return img
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, utType.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Wave31Image", code: -2, userInfo: [NSLocalizedDescriptionKey: "Unsupported UTType \(utType.identifier)"])
        }
        var props: [CFString: Any] = [:]
        if utType == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = jpegQuality
        }
        if let exifOrientation {
            props[kCGImagePropertyOrientation] = exifOrientation
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "Wave31Image", code: -3, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize \(utType.identifier)"])
        }
        return out as Data
    }

    // MARK: - 1. Unit Tests: `indented` `defaultWidth` & `TreeSheetsPictures.jpegExifOrientation`

    func testIndentedOutlineHonorsDefaultWidthAcrossRootAndNestedSubgrids() throws {
        let outline = """
        RootA
          ChildA1
            GrandchildA1a
            GrandchildA1b
          ChildA2
        RootB
          ChildB1
        """

        let gridStr = try TreeSheetsExchange.indented(outline, defaultWidth: 42)
        XCTAssertEqual(gridStr.widths, [42], "Root grid must inherit defaultWidth=42")
        XCTAssertEqual(gridStr.rows, 2)
        let childA = try XCTUnwrap(gridStr.cells[0].grid)
        XCTAssertEqual(childA.widths, [42], "Depth-1 subgrid must inherit defaultWidth=42")
        let grandA = try XCTUnwrap(childA.cells[0].grid)
        XCTAssertEqual(grandA.widths, [42], "Depth-2 subgrid must inherit defaultWidth=42")
        XCTAssertEqual(grandA.cells.map(\.text), ["GrandchildA1a", "GrandchildA1b"])
        let childB = try XCTUnwrap(gridStr.cells[1].grid)
        XCTAssertEqual(childB.widths, [42], "Second branch subgrid must inherit defaultWidth=42")

        // `Data` overload with UTF-8 BOM + custom defaultWidth
        let bomData = Data([0xef, 0xbb, 0xbf]) + Data(outline.utf8)
        let gridData = try TreeSheetsExchange.indented(data: bomData, defaultWidth: 64)
        XCTAssertEqual(gridData.widths, [64])
        XCTAssertEqual(gridData.cells[0].grid?.widths, [64])
        XCTAssertEqual(gridData.cells[0].grid?.cells[0].grid?.widths, [64])

        // Empty input fallback still respects defaultWidth (clamped to min 5)
        let emptyGrid = try TreeSheetsExchange.indented("   \n\t\n", defaultWidth: 37)
        XCTAssertEqual(emptyGrid.widths, [37])
        let clampedGrid = try TreeSheetsExchange.indented("Solo", defaultWidth: 2)
        XCTAssertEqual(clampedGrid.widths, [5])
    }

    func testJpegExifOrientationHelperDetectsNormalRotatedAndAbsent() throws {
        let plainJPEG = try makeEncodedImage(width: 12, height: 8, utType: .jpeg, jpegQuality: 0.7, exifOrientation: nil)
        XCTAssertNil(TreeSheetsPictures.jpegExifOrientation(plainJPEG))
        XCTAssertEqual(TreeSheetsPictures.pixels(Picture(format: .jpeg, scale: 1.0, bytes: plainJPEG)).width, 12)
        XCTAssertEqual(TreeSheetsPictures.pixels(Picture(format: .jpeg, scale: 1.0, bytes: plainJPEG)).height, 8)

        let normalJPEG = try makeEncodedImage(width: 12, height: 8, utType: .jpeg, jpegQuality: 0.7, exifOrientation: 1)
        XCTAssertEqual(TreeSheetsPictures.jpegExifOrientation(normalJPEG), 1)

        for orient in [2, 3, 4, 5, 6, 7, 8] {
            let rotatedJPEG = try makeEncodedImage(width: 12, height: 8, utType: .jpeg, jpegQuality: 0.7, exifOrientation: orient)
            XCTAssertEqual(TreeSheetsPictures.jpegExifOrientation(rotatedJPEG), orient, "Expected EXIF orientation \(orient)")
        }

        let pngBytes = try makeEncodedImage(width: 6, height: 6, utType: .png)
        XCTAssertNil(TreeSheetsPictures.jpegExifOrientation(pngBytes))
    }

    // MARK: - 2. E2E Tests: All 4 Wave 31 Deliverables

    func testWave31ExportDefaultsMultiFileImportLosslessJPEGAndDiscardTmpCleanup() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("treesheets-wave31-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let docDirA = tempDir.appendingPathComponent("dir_alpha", isDirectory: true)
        let docDirB = tempDir.appendingPathComponent("dir_beta", isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        let importDir = tempDir.appendingPathComponent("imports", isDirectory: true)
        let mediaDir = tempDir.appendingPathComponent("media", isDirectory: true)
        for d in [profileDir, docDirA, docDirB, exportDir, importDir, mediaDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        defer { try? fm.removeItem(at: tempDir) }

        // Seed two saved .cts documents in distinct folders
        var sheetA = Sheet.makeEmpty(cols: 2, rows: 2)
        sheetA.root.modifyCell(at: [0]) { $0.text = "Alpha Original" }
        sheetA.root.modifyCell(at: [1]) { $0.text = "42" }
        let alphaURL = docDirA.appendingPathComponent("alpha.cts")
        try TreeSheetsCTS.writeCTS(sheetA).write(to: alphaURL)

        var sheetB = Sheet.makeEmpty(cols: 2, rows: 2)
        sheetB.root.modifyCell(at: [0]) { $0.text = "Beta Original" }
        let betaURL = docDirB.appendingPathComponent("beta.cts")
        try TreeSheetsCTS.writeCTS(sheetB).write(to: betaURL)

        let session = try launchSession(userDataDir: profileDir, files: [alphaURL])
        defer { session.terminateAndWait() }
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // =========================================================================
        // DELIVERABLE 1: Export() Default Directory, Extensionless Auto-Append &
        //                Localized "Export cancelled." (`document.h:1898-1906`)
        // =========================================================================

        // 1A. Open `beta.cts` (updates `lastOpenDirectory` to `docDirB`), then activate `alpha.cts`:
        // `exportPanelInitialDirectory` MUST prefer `alpha.cts`'s own parent directory (`docDirA`),
        // NOT `lastOpenDirectory` (`docDirB`)!
        _ = try session.command("open", args: ["path": betaURL.path])
        let alphaState = try session.command("activateTab", args: ["path": alphaURL.path])
        XCTAssertEqual(alphaState["openPanelInitialDirectory"] as? String, docDirB.standardizedFileURL.path)
        XCTAssertEqual(alphaState["exportPanelInitialDirectory"] as? String, docDirA.standardizedFileURL.path)

        // Untitled document falls back to `openPanelInitialDirectory` (`docDirB`)
        let untitledState = try session.command("NEW")
        XCTAssertEqual(untitledState["exportPanelInitialDirectory"] as? String, docDirB.standardizedFileURL.path)
        _ = try session.command("closeTab", args: ["response": "discard"])

        // 1B. Extensionless auto-append (`expfn.SetExt(fmt)`) across formats
        _ = try session.command("activateTab", args: ["path": alphaURL.path])
        let extChecks: [(format: String, stem: String, expectedExt: String)] = [
            ("EXPSVG", "bare_svg", "svg"),
            ("EXPPDF", "bare_pdf", "pdf"),
            ("EXPIMAGE", "bare_img", "png"),
            ("EXPCSV", "bare_csv", "csv"),
            ("EXPTSV", "bare_tsv", "tsv"),
            ("EXPTEXT", "bare_txt", "txt"),
            ("EXPMD", "bare_md", "md"),
            ("EXPJSON", "bare_json", "json"),
            ("EXPXML", "bare_xml", "xml"),
            ("EXPHTMLT", "bare_html", "html")
        ]
        for check in extChecks {
            let bareURL = exportDir.appendingPathComponent(check.stem)
            let expectedURL = exportDir.appendingPathComponent("\(check.stem).\(check.expectedExt)").standardizedFileURL
            let res = try session.command("exportFile", args: ["format": check.format, "path": bareURL.path])
            XCTAssertEqual(res["exportedPath"] as? String, expectedURL.path, "Format \(check.format) must auto-append .\(check.expectedExt)")
            XCTAssertEqual(res["statusMessage"] as? String, "File exported successfully.")
            XCTAssertTrue(fm.fileExists(atPath: expectedURL.path), "Expected suffixed export file at \(expectedURL.path)")
            XCTAssertFalse(fm.fileExists(atPath: bareURL.path), "Must not create bare extensionless file \(bareURL.path)")
        }

        // 1C. Localized `"Export cancelled."` + revision bump (`en`, `zh-Hans`, `zh-Hant`)
        let revBeforeCancelExport = (try session.command("getState")["revisionToken"] as? Int) ?? 0
        let cancelExportEn = try session.command("cancelExport")
        XCTAssertEqual(cancelExportEn["statusMessage"] as? String, "Export cancelled.")
        XCTAssertGreaterThan((cancelExportEn["revisionToken"] as? Int) ?? 0, revBeforeCancelExport)

        // Headless `EXPSVG` with no destination URL also emits `"Export cancelled."`
        _ = try session.command("setStatusMessage", args: ["message": "Cleared"])
        let headlessNoPathExport = try session.command("EXPSVG")
        XCTAssertEqual(headlessNoPathExport["statusMessage"] as? String, "Export cancelled.")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let cancelExportZhCN = try session.command("cancelExport")
        XCTAssertEqual(cancelExportZhCN["statusMessage"] as? String, "已取消导出。")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let cancelExportZhTW = try session.command("cancelExport")
        XCTAssertEqual(cancelExportZhTW["statusMessage"] as? String, "已取消輸出。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // =========================================================================
        // DELIVERABLE 2: Multi-File `IMP*` Import, `indented` `defaultWidth`
        //                Plumbing & Cancel Statuses (`document.h:2573-2589, 2612`)
        // =========================================================================

        // 2A. Set custom defaultColumnWidth=42, multi-import two indented outlines via `importFiles` (`IMPTXTI`)
        _ = try session.command("setDefaultColumnWidth", args: ["width": 42])
        let indent1URL = importDir.appendingPathComponent("outline_one.txt")
        let indent2URL = importDir.appendingPathComponent("outline_two.txt")
        try "TopOne\n  NestedOne\n    LeafOne\n".write(to: indent1URL, atomically: true, encoding: .utf8)
        try "TopTwo\n  NestedTwo\n".write(to: indent2URL, atomically: true, encoding: .utf8)

        let openBeforeImport = (try session.command("getState")["openCount"] as? Int) ?? 0
        let afterMultiIndent = try session.command("importFiles", args: [
            "paths": [indent1URL.path, indent2URL.path],
            "commandID": "IMPTXTI"
        ])
        XCTAssertEqual(afterMultiIndent["openCount"] as? Int, openBeforeImport + 2, "Multi-file IMPTXTI must open both files")
        XCTAssertEqual(afterMultiIndent["documentName"] as? String, "outline_two.cts")
        XCTAssertEqual(afterMultiIndent["gridColWidths"] as? [Int], [42], "Root grid must inherit defaultColumnWidth=42")

        // Save `outline_one` to `.cts` and verify nested subgrids ALSO have width 42!
        _ = try session.command("activateTab", args: ["id": "outline_one.cts"])
        let savedOutline1 = tempDir.appendingPathComponent("outline_one_saved.cts")
        _ = try session.command("save", args: ["path": savedOutline1.path])
        let loadedOutline1 = try TreeSheetsCTS.readCTS(Data(contentsOf: savedOutline1))
        XCTAssertEqual(loadedOutline1.root.grid?.widths, [42])
        XCTAssertEqual(loadedOutline1.root.grid?.cells[0].grid?.widths, [42])
        XCTAssertEqual(loadedOutline1.root.grid?.cells[0].grid?.cells[0].grid?.widths, [42])

        // Multi-file CSV (`IMPTXTC`) & XML (`IMPXML`)
        let csv1URL = importDir.appendingPathComponent("m1.csv")
        let csv2URL = importDir.appendingPathComponent("m2.csv")
        try "A,B\n1,2\n".write(to: csv1URL, atomically: true, encoding: .utf8)
        try "C,D\n3,4\n".write(to: csv2URL, atomically: true, encoding: .utf8)
        let afterMultiCSV = try session.command("importFiles", args: [
            "paths": [csv1URL.path, csv2URL.path],
            "commandID": "IMPTXTC"
        ])
        XCTAssertEqual(afterMultiCSV["openCount"] as? Int, openBeforeImport + 4)
        XCTAssertEqual(afterMultiCSV["documentName"] as? String, "m2.cts")

        // Close imported tabs cleanly to keep tab strip tidy
        for _ in 0..<4 {
            _ = try session.command("closeTab", args: ["response": "discard"])
        }

        // 2B. `"Open file cancelled."` & `"New file cancelled."` (`en`, `zh-Hans`, `zh-Hant`)
        let revBeforeCancelOpen = (try session.command("getState")["revisionToken"] as? Int) ?? 0
        let cancelOpenEn = try session.command("cancelOpen")
        XCTAssertEqual(cancelOpenEn["statusMessage"] as? String, "Open file cancelled.")
        XCTAssertGreaterThan((cancelOpenEn["revisionToken"] as? Int) ?? 0, revBeforeCancelOpen)

        let countBeforeNewCancel = (try session.command("getState")["openCount"] as? Int) ?? 0
        _ = try session.command("openNewSheetDialog", args: ["isSubgrid": false])
        let cancelNewEn = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelNewEn["statusMessage"] as? String, "New file cancelled.")
        XCTAssertEqual(cancelNewEn["openCount"] as? Int, countBeforeNewCancel, "Cancelling New Sheet must not open a tab")

        // Subgrid cancel still emits `"No subgrid created."`
        _ = try session.command("openNewSheetDialog", args: ["isSubgrid": true])
        let cancelSubEn = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelSubEn["statusMessage"] as? String, "No subgrid created.")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        XCTAssertEqual((try session.command("cancelOpen"))["statusMessage"] as? String, "已取消打开文件。")
        _ = try session.command("openNewSheetDialog", args: ["isSubgrid": false])
        XCTAssertEqual((try session.command("cancelGridSizeDialog"))["statusMessage"] as? String, "已取消新建文件。")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        XCTAssertEqual((try session.command("cancelOpen"))["statusMessage"] as? String, "已取消打開檔案。")
        _ = try session.command("openNewSheetDialog", args: ["isSubgrid": false])
        XCTAssertEqual((try session.command("cancelGridSizeDialog"))["statusMessage"] as? String, "已取消新建檔案。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // =========================================================================
        // DELIVERABLE 3: Lossless JPEG Pass-Through (`LoadImageIntoCell`) &
        //                R072 EXIF Orientation + WebP/TIFF/GIF/BMP Transcoding
        // =========================================================================

        _ = try session.command("NEW")

        // 3A. Plain JPEG (no EXIF) -> EXACT original bytes preserved verbatim!
        let plainJPEGBytes = try makeEncodedImage(width: 14, height: 10, utType: .jpeg, jpegQuality: 0.45, exifOrientation: nil)
        let plainJPEGURL = mediaDir.appendingPathComponent("plain.jpg")
        try plainJPEGBytes.write(to: plainJPEGURL)
        _ = try session.command("selectCell", args: ["path": "0"])
        let afterPlainJPG = try session.command("dropFiles", args: ["paths": [plainJPEGURL.path]])
        XCTAssertEqual(afterPlainJPG["cellImageFormat"] as? String, "J")
        XCTAssertEqual(afterPlainJPG["cellImageByteCount"] as? Int, plainJPEGBytes.count)
        XCTAssertEqual(afterPlainJPG["cellImageSHA256"] as? String, sha256Hex(plainJPEGBytes),
                       "Plain JPEG must be preserved byte-for-byte without generational re-encoding!")

        // 3B. EXIF orientation=1 (normal) JPEG -> EXACT original bytes preserved verbatim!
        let exif1JPEGBytes = try makeEncodedImage(width: 12, height: 8, utType: .jpeg, jpegQuality: 0.50, exifOrientation: 1)
        let exif1JPEGURL = mediaDir.appendingPathComponent("exif1.jpg")
        try exif1JPEGBytes.write(to: exif1JPEGURL)
        _ = try session.command("selectCell", args: ["path": "1"])
        let afterExif1JPG = try session.command("dropFiles", args: ["paths": [exif1JPEGURL.path]])
        XCTAssertEqual(afterExif1JPG["cellImageFormat"] as? String, "J")
        XCTAssertEqual(afterExif1JPG["cellImageByteCount"] as? Int, exif1JPEGBytes.count)
        XCTAssertEqual(afterExif1JPG["cellImageSHA256"] as? String, sha256Hex(exif1JPEGBytes),
                       "EXIF orientation=1 JPEG must be preserved byte-for-byte verbatim!")

        // 3C. EXIF orientation=6 (rotated 90° CW: raw 10x6 -> upright 6x10) -> MUST decode & re-encode upright (`R072`)!
        let exif6JPEGBytes = try makeEncodedImage(width: 10, height: 6, utType: .jpeg, jpegQuality: 0.80, exifOrientation: 6)
        XCTAssertEqual(TreeSheetsPictures.jpegExifOrientation(exif6JPEGBytes), 6)
        let exif6JPEGURL = mediaDir.appendingPathComponent("exif6.jpg")
        try exif6JPEGBytes.write(to: exif6JPEGURL)
        _ = try session.command("selectCell", args: ["path": "2"])
        let afterExif6JPG = try session.command("dropFiles", args: ["paths": [exif6JPEGURL.path]])
        XCTAssertEqual(afterExif6JPG["cellImageFormat"] as? String, "J")
        XCTAssertNotEqual(afterExif6JPG["cellImageSHA256"] as? String, sha256Hex(exif6JPEGBytes),
                          "EXIF orientation=6 JPEG must be decoded upright and re-encoded for R072 parity")
        let photo6 = try XCTUnwrap(afterExif6JPG["photo"] as? [String: Any])
        XCTAssertEqual(photo6["pixelWidth"] as? Int, 6, "Rotated 10x6 EXIF=6 JPEG must display upright as 6x10")
        XCTAssertEqual(photo6["pixelHeight"] as? Int, 10)

        // 3D. Non-PNG/non-JPEG formats (WebP, TIFF, GIF, BMP) transcode cleanly to PNG (`'I'`) on drop
        let webpBytes = try TreeSheetsWebPEncoder.encodeLosslessWebP(
            rgba: [UInt8](repeating: 200, count: 8 * 6 * 4),
            width: 8,
            height: 6
        )
        let tiffBytes = try makeEncodedImage(width: 8, height: 6, utType: .tiff)
        let gifBytes = try makeEncodedImage(width: 8, height: 6, utType: .gif)
        let bmpBytes = try makeEncodedImage(width: 8, height: 6, utType: .bmp)

        let transcodeFixtures: [(name: String, bytes: Data, cellPath: String)] = [
            ("sample.webp", webpBytes, "3"),
            ("sample.tiff", tiffBytes, "4"),
            ("sample.gif", gifBytes, "5"),
            ("sample.bmp", bmpBytes, "6")
        ]
        for fixture in transcodeFixtures {
            let url = mediaDir.appendingPathComponent(fixture.name)
            try fixture.bytes.write(to: url)
            _ = try session.command("selectCell", args: ["path": fixture.cellPath])
            let res = try session.command("dropFiles", args: ["paths": [url.path]])
            XCTAssertEqual(res["cellImageFormat"] as? String, "I", "\(fixture.name) must transcode cleanly to PNG ('I')")
            let pm = try XCTUnwrap(res["photo"] as? [String: Any])
            XCTAssertEqual(pm["pixelWidth"] as? Int, 8, "\(fixture.name) width mismatch")
            XCTAssertEqual(pm["pixelHeight"] as? Int, 6, "\(fixture.name) height mismatch")
        }

        // 3E. Clipboard paste of TIFF honors `DEFAULTJPEG` (`applyDefaultImageFormat: true`)
        _ = try session.command("setPreference", args: ["id": "DEFAULTJPEG", "value": true])
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "externalPNGBase64": tiffBytes.base64EncodedString()
        ])
        _ = try session.command("selectCell", args: ["path": "7"])
        let pastedTIFFAsJPEG = try session.command("PASTE")
        XCTAssertEqual(pastedTIFFAsJPEG["cellImageFormat"] as? String, "J",
                       "Pasted TIFF with DEFAULTJPEG=true must transcode to JPEG ('J')")
        _ = try session.command("setPreference", args: ["id": "DEFAULTJPEG", "value": false])
        _ = try session.command("selectCell", args: ["path": "8"])
        let pastedTIFFAsPNG = try session.command("PASTE")
        XCTAssertEqual(pastedTIFFAsPNG["cellImageFormat"] as? String, "I",
                       "Pasted TIFF with DEFAULTJPEG=false must transcode to PNG ('I')")

        // Save media sheet to `.cts` and verify verbatim JPEG bytes round-trip in CTS storage too!
        let mediaCTS = tempDir.appendingPathComponent("media_verify.cts")
        _ = try session.command("save", args: ["path": mediaCTS.path])
        let mediaSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: mediaCTS))
        let img0Idx = try XCTUnwrap(mediaSheet.cell(at: [0])?.image)
        XCTAssertEqual(mediaSheet.images[img0Idx].bytes, plainJPEGBytes, "Stored CTS image 0 must match original JPEG byte-for-byte")
        let img1Idx = try XCTUnwrap(mediaSheet.cell(at: [1])?.image)
        XCTAssertEqual(mediaSheet.images[img1Idx].bytes, exif1JPEGBytes, "Stored CTS image 1 must match EXIF=1 JPEG byte-for-byte")
        let img2Idx = try XCTUnwrap(mediaSheet.cell(at: [2])?.image)
        XCTAssertEqual(TreeSheetsPictures.pixels(mediaSheet.images[img2Idx]).width, 6)
        XCTAssertEqual(TreeSheetsPictures.pixels(mediaSheet.images[img2Idx]).height, 10)
        XCTAssertNil(TreeSheetsPictures.jpegExifOrientation(mediaSheet.images[img2Idx].bytes),
                     "Re-encoded upright EXIF=6 JPEG must no longer carry rotated orientation metadata")
        _ = try session.command("closeTab", args: ["response": "discard"])

        // =========================================================================
        // DELIVERABLE 4A: `CloseDocument()` Discard `.tmp` & Recovery Cleanup
        //                 (`upstream/src/document.h:1891-1896`)
        // =========================================================================

        let alphaTmpURL = docDirA.appendingPathComponent("alpha.tmp")
        let betaTmpURL = docDirB.appendingPathComponent("beta.tmp")
        let recoveryDir = profileDir.appendingPathComponent("recovery")

        // Dirty `alpha.cts`, trigger autosave recovery -> both `alpha.tmp` and `recovery/*.cts` exist
        _ = try session.command("activateTab", args: ["path": alphaURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha Discarded Draft"])
        _ = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertTrue(fm.fileExists(atPath: alphaTmpURL.path), "Expected alpha.tmp after autosave recovery")
        let recBeforeDiscard = (try? fm.contentsOfDirectory(atPath: recoveryDir.path)) ?? []
        XCTAssertFalse(recBeforeDiscard.isEmpty, "Expected internal recovery .cts after autosave")

        // Cancel closing `alpha.cts` -> tab stays open and `.tmp` stays intact
        let afterCancelClose = try session.command("closeTab", args: ["path": alphaURL.path, "response": "cancel"])
        XCTAssertEqual(afterCancelClose["filePath"] as? String, alphaURL.path)
        XCTAssertTrue(fm.fileExists(atPath: alphaTmpURL.path), "Cancelling close must preserve alpha.tmp")

        // Discard-close `alpha.cts` -> removes BOTH `alpha.tmp` AND internal recovery `.cts`!
        _ = try session.command("closeTab", args: ["path": alphaURL.path, "response": "discard"])
        XCTAssertFalse(fm.fileExists(atPath: alphaTmpURL.path), "Discard-closing tab must remove sibling alpha.tmp!")
        let recAfterAlphaDiscard = (try? fm.contentsOfDirectory(atPath: recoveryDir.path)) ?? []
        XCTAssertTrue(recAfterAlphaDiscard.isEmpty, "Discard-closing tab must remove internal recovery .cts!")

        // Reopen `alpha.cts` with a queued `"yes"` recovery choice:
        // Because `.tmp` and internal recovery `.cts` were purged, it MUST NOT consume the queued recovery choice,
        // MUST open clean (`dirty == false`), and MUST show original disk content `"Alpha Original"`!
        _ = try session.command("queueRecoveryChoice", args: ["choice": "yes"])
        let reopenedAlpha = try session.command("open", args: ["path": alphaURL.path])
        XCTAssertEqual(reopenedAlpha["dirty"] as? Bool, false)
        XCTAssertEqual(reopenedAlpha["cellText"] as? String, "Alpha Original")
        let remainingChoices = (reopenedAlpha["queuedRecoveryChoices"] as? [String]) ?? []
        XCTAssertEqual(remainingChoices, ["yes"], "Reopening after discard-close must NEVER trigger recovery prompt!")
        _ = try session.command("queueRecoveryChoice", args: ["clear": true])

        // Multi-tab window-close discard: dirty BOTH `alpha.cts` and `beta.cts`, autosave recovery -> discard all on quit!
        _ = try session.command("activateTab", args: ["path": alphaURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha Quit Draft"])
        _ = try session.command("activateTab", args: ["path": betaURL.path])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Beta Quit Draft"])
        _ = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertTrue(fm.fileExists(atPath: alphaTmpURL.path))
        XCTAssertTrue(fm.fileExists(atPath: betaTmpURL.path))

        let quitConfirmed = try session.command("requestQuit", args: [
            "responses": ["discard", "discard"],
            "terminate": true
        ])
        XCTAssertEqual(quitConfirmed["quitConfirmed"] as? Bool, true)
        session.waitForExit()

        XCTAssertFalse(fm.fileExists(atPath: alphaTmpURL.path), "Window-close discard must delete alpha.tmp")
        XCTAssertFalse(fm.fileExists(atPath: betaTmpURL.path), "Window-close discard must delete beta.tmp")
        let recAfterQuit = (try? fm.contentsOfDirectory(atPath: recoveryDir.path)) ?? []
        XCTAssertTrue(recAfterQuit.isEmpty, "Window-close discard must delete all internal recovery .cts files")

        // Verify reopening `alpha.cts` and `beta.cts` in a fresh session loads original clean files with zero recovery prompt!
        let session2 = try launchSession(userDataDir: profileDir, files: [alphaURL, betaURL])
        defer { session2.terminateAndWait() }
        let s2Beta = try session2.command("getState")
        XCTAssertEqual(s2Beta["dirty"] as? Bool, false)
        XCTAssertEqual(s2Beta["cellText"] as? String, "Beta Original")
        let s2Alpha = try session2.command("activateTab", args: ["path": alphaURL.path])
        XCTAssertEqual(s2Alpha["dirty"] as? Bool, false)
        XCTAssertEqual(s2Alpha["cellText"] as? String, "Alpha Original")
    }
}
