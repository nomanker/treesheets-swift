import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import TreeSheetsCore

/// Wave 34 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. `A_INVERTRENDER` (`followdarkmode`) live macOS dark-mode inversion parity (`upstream/src/system.h:66,73,144,174`, `tsframe.h:840-842,1883-1887,2236-2240`).
/// 2. `A_FULLSCREEN` localized `"Press F11 to exit fullscreen mode."` status message & checkmark state (`upstream/src/tsframe.h:1888-1891`).
/// 3. `CUT` / `COPY` / `COPYWI` / `COPYCT` / `COPYBM` / `COPYSVG` thin-selection `NoThin()` & collapsed inline-edit `"No text selected."` guards (`upstream/src/document.h:3105-3156`).
/// 4. `A_IMAGE` exact C++ `OneCell()` multi-cell guard, thin-selection menu enablement, lazy thin-line expansion, and cancel hygiene (`upstream/src/document.h:3450-3467`).
/// 5. `A_MARK*` keyboard shortcuts (`CTRL+ALT+D/O/A/R/./,`), non-Latin physical keyCode normalization, zero shortcut collisions, and live canvas dispatch (`upstream/src/tsframe.h:846-852`).
final class Wave34UpstreamCppParityTests: XCTestCase {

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

        func menuItem(id: String) throws -> [String: Any] {
            let state = try command("getMenus")
            let topMenus = (state["menus"] as? [[String: Any]]) ?? []
            var flat: [String: [String: Any]] = [:]
            func walk(_ items: [[String: Any]]) {
                for item in items {
                    if let cmdID = item["id"] as? String, !cmdID.isEmpty, cmdID != "-" {
                        flat[cmdID] = item
                    }
                    if let children = item["items"] as? [[String: Any]] {
                        walk(children)
                    }
                }
            }
            for top in topMenus {
                if let children = top["items"] as? [[String: Any]] {
                    walk(children)
                }
            }
            guard let hit = flat[id] else {
                throw NSError(domain: "Wave34Tests", code: -4, userInfo: [NSLocalizedDescriptionKey: "Menu item \(id) not found"])
            }
            return hit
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

    private func launchHeadlessSession(
        userDataDir: URL,
        isolated: Bool = true
    ) throws -> RunningWorkbenchSession {
        let appURL = try builtAppBinaryURL()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointFile = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = appURL
        var launchArgs = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        if isolated {
            launchArgs.append("--isolated")
        }
        proc.arguments = launchArgs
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
            throw NSError(domain: "Wave34Tests", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless agent socket"])
        }
        let tokPath = sock + ".token"
        let token = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: tokPath, token: token)
    }

    private func makeTestPNGData(width: Int = 8, height: Int = 8, r: UInt8 = 40, g: UInt8 = 120, b: UInt8 = 220) throws -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = r
            pixels[i + 1] = g
            pixels[i + 2] = b
            pixels[i + 3] = 255
        }
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "Wave34Tests", code: -20, userInfo: [NSLocalizedDescriptionKey: "Failed to build CGImage"])
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Wave34Tests", code: -21, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "Wave34Tests", code: -22, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
        }
        return out as Data
    }

    // MARK: - 1. Core Copy/Cut Thin Selection `NoThin()` & Thin-Line `putPicture` Atomic Undo

    func testCoreCopyCutThinSelectionNoThinAndPutPictureThinExpand() throws {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2), name: "copy-img-core.cts")
        doc.doc.root.modifyCell(at: [0]) { $0.text = "Alpha" }
        doc.doc.root.modifyCell(at: [1]) { $0.text = "Beta" }

        // Horizontal thin selection (w=1, h=0): copySelection & cutSelection throw exact C++ NoThin()
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        for mode in [CopyMode.normal, .withImages, .continuousText] {
            XCTAssertThrowsError(try doc.copySelection(mode: mode)) { err in
                XCTAssertEqual(err.localizedDescription, "This operation doesn't work on thin selections.")
            }
        }
        XCTAssertThrowsError(try doc.cutSelection()) { err in
            XCTAssertEqual(err.localizedDescription, "This operation doesn't work on thin selections.")
        }

        // Vertical thin selection (w=0, h=1): renderSelectionSVG also throws exact C++ NoThin()
        doc.choose(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
        let layout = TreeSheetsLayout.layout(sheet: doc.doc)
        XCTAssertThrowsError(
            try TreeSheetsVectorSVGRenderer.renderSelectionSVG(sheet: doc.doc, layoutRoot: layout)
        ) { err in
            XCTAssertEqual(err.localizedDescription, "This operation doesn't work on thin selections.")
        }

        // putPicture on horizontal thin selection expands grid and inserts image in ONE atomic undo step
        let png = try makeTestPNGData()
        let pic = Picture(format: .png, scale: 1.0, bytes: png)
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)
        doc.putPicture(pic)
        XCTAssertEqual(doc.doc.root.grid?.rows, 3, "putPicture on horizontal thin selection must insert a row")
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
        XCTAssertGreaterThanOrEqual(doc.one?.image ?? -1, 0, "Newly expanded cell must contain inserted image")

        // Single undo restores pre-expansion row count and thin selection
        doc.undo()
        XCTAssertEqual(doc.doc.root.grid?.rows, 2)
        XCTAssertEqual(doc.doc.selection, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0))

        // putPicture on multi-span thin selection (w=2, h=0) expands cleanly and places image in top-left expanded cell
        doc.choose(GridSelection(grid: [], x: 0, y: 1, w: 2, h: 0))
        doc.putPicture(pic)
        XCTAssertEqual(doc.doc.root.grid?.rows, 3)
        XCTAssertGreaterThanOrEqual(doc.doc.cell(at: [2])?.image ?? -1, 0)
    }

    // MARK: - 2. `A_INVERTRENDER` (`followdarkmode`) Live macOS Dark-Mode Matrix & Persistence E2E

    func testInvertRenderFollowDarkModeLiveMatrixAndPersistenceE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave34-DarkMode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            let session = try launchHeadlessSession(userDataDir: tempDir, isolated: false)
            defer { session.stop() }

            _ = try session.command("setLanguage", args: ["lang": "en"])
            _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

            // Default: followdarkmode = false -> NEVER inverted in either Light or Dark mode (`system.h:66, 174`)
            let lightOff = try session.command("setDarkMode", args: ["enabled": false])
            XCTAssertEqual(lightOff["followDarkMode"] as? Bool, false)
            XCTAssertEqual(lightOff["isDarkMode"] as? Bool, false)
            XCTAssertEqual(lightOff["effectiveInvertRender"] as? Bool, false)
            XCTAssertEqual(lightOff["colorMask"] as? Int, 0)
            XCTAssertEqual(lightOff["canvasInverted"] as? Bool, false)
            XCTAssertEqual((try session.menuItem(id: "INVERTRENDER"))["checked"] as? Bool, false)

            let darkOff = try session.command("setDarkMode", args: ["enabled": true])
            XCTAssertEqual(darkOff["followDarkMode"] as? Bool, false)
            XCTAssertEqual(darkOff["isDarkMode"] as? Bool, true)
            XCTAssertEqual(darkOff["effectiveInvertRender"] as? Bool, false)
            XCTAssertEqual(darkOff["colorMask"] as? Int, 0)
            XCTAssertEqual(darkOff["canvasInverted"] as? Bool, false)

            // Toggle A_INVERTRENDER on while in Dark Mode -> immediately inverts (`colormask = 0x00FFFFFF`)
            let revBeforeToggle = (darkOff["revisionToken"] as? Int) ?? 0
            let darkOn = try session.command("INVERTRENDER")
            XCTAssertEqual(darkOn["followDarkMode"] as? Bool, true)
            XCTAssertEqual(darkOn["isDarkMode"] as? Bool, true)
            XCTAssertEqual(darkOn["effectiveInvertRender"] as? Bool, true)
            XCTAssertEqual(darkOn["colorMask"] as? Int, 0x00FFFFFF)
            XCTAssertEqual(darkOn["canvasInverted"] as? Bool, true)
            XCTAssertGreaterThan((darkOn["revisionToken"] as? Int) ?? 0, revBeforeToggle)
            XCTAssertEqual((try session.menuItem(id: "INVERTRENDER"))["checked"] as? Bool, true)

            // Switch OS appearance live to Light Mode while followdarkmode == true -> un-inverts (`colormask = 0`)
            let revBeforeLight = (darkOn["revisionToken"] as? Int) ?? 0
            let lightOn = try session.command("setDarkMode", args: ["enabled": false])
            XCTAssertEqual(lightOn["followDarkMode"] as? Bool, true)
            XCTAssertEqual(lightOn["isDarkMode"] as? Bool, false)
            XCTAssertEqual(lightOn["effectiveInvertRender"] as? Bool, false)
            XCTAssertEqual(lightOn["colorMask"] as? Int, 0)
            XCTAssertEqual(lightOn["canvasInverted"] as? Bool, false)
            XCTAssertGreaterThan((lightOn["revisionToken"] as? Int) ?? 0, revBeforeLight)
            XCTAssertEqual((try session.menuItem(id: "INVERTRENDER"))["checked"] as? Bool, true)

            // Switch OS appearance live back to Dark Mode -> re-inverts (`colormask = 0x00FFFFFF`)
            let revBeforeDarkAgain = (lightOn["revisionToken"] as? Int) ?? 0
            let darkOnAgain = try session.command("setDarkMode", args: ["enabled": true])
            XCTAssertEqual(darkOnAgain["effectiveInvertRender"] as? Bool, true)
            XCTAssertEqual(darkOnAgain["colorMask"] as? Int, 0x00FFFFFF)
            XCTAssertEqual(darkOnAgain["canvasInverted"] as? Bool, true)
            XCTAssertGreaterThan((darkOnAgain["revisionToken"] as? Int) ?? 0, revBeforeDarkAgain)
        }

        // Persistence across app restart: followdarkmode remains true in preferences.json
        do {
            let session2 = try launchHeadlessSession(userDataDir: tempDir, isolated: false)
            defer { session2.stop() }

            let darkRestored = try session2.command("setDarkMode", args: ["enabled": true])
            XCTAssertEqual(darkRestored["followDarkMode"] as? Bool, true)
            XCTAssertEqual(darkRestored["effectiveInvertRender"] as? Bool, true)
            XCTAssertEqual(darkRestored["colorMask"] as? Int, 0x00FFFFFF)
            XCTAssertEqual((try session2.menuItem(id: "INVERTRENDER"))["checked"] as? Bool, true)

            // Toggle back off while in Dark Mode -> colormask returns to 0
            let darkToggledOff = try session2.command("INVERTRENDER")
            XCTAssertEqual(darkToggledOff["followDarkMode"] as? Bool, false)
            XCTAssertEqual(darkToggledOff["effectiveInvertRender"] as? Bool, false)
            XCTAssertEqual(darkToggledOff["colorMask"] as? Int, 0)
            XCTAssertEqual((try session2.menuItem(id: "INVERTRENDER"))["checked"] as? Bool, false)
        }
    }

    // MARK: - 3. `A_FULLSCREEN` Localized Status Message & Menu Checkmark E2E

    func testFullscreenLocalizedStatusMessageAndCheckmarkE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave34-Fullscreen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        XCTAssertEqual((try session.menuItem(id: "FULLSCREEN"))["checked"] as? Bool, false)

        // Enter fullscreen in English -> exact C++ status message (`upstream/src/tsframe.h:1890`)
        let enteredEN = try session.command("FULLSCREEN")
        XCTAssertEqual(enteredEN["isFullScreen"] as? Bool, true)
        XCTAssertEqual(enteredEN["statusMessage"] as? String, "Press F11 to exit fullscreen mode.")
        XCTAssertEqual((try session.menuItem(id: "FULLSCREEN"))["checked"] as? Bool, true)

        // Exit fullscreen -> checkmark clears and does not re-emit entering prompt
        _ = try session.command("setStatusMessage", args: ["text": "Ready"])
        let exitedEN = try session.command("FULLSCREEN")
        XCTAssertEqual(exitedEN["isFullScreen"] as? Bool, false)
        XCTAssertEqual(exitedEN["statusMessage"] as? String, "Ready")
        XCTAssertEqual((try session.menuItem(id: "FULLSCREEN"))["checked"] as? Bool, false)

        // Simplified Chinese (`zh-Hans`)
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let enteredZH = try session.command("FULLSCREEN")
        XCTAssertEqual(enteredZH["isFullScreen"] as? Bool, true)
        XCTAssertEqual(enteredZH["statusMessage"] as? String, "按 F11 退出全屏模式。")
        _ = try session.command("FULLSCREEN")

        // Traditional Chinese (`zh-Hant`)
        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let enteredZHTW = try session.command("FULLSCREEN")
        XCTAssertEqual(enteredZHTW["isFullScreen"] as? Bool, true)
        XCTAssertEqual(enteredZHTW["statusMessage"] as? String, "按 F11 離開全螢幕模式。")
        _ = try session.command("FULLSCREEN")

        // German (`.mo` catalog localization)
        _ = try session.command("setLanguage", args: ["lang": "de"])
        let enteredDE = try session.command("FULLSCREEN")
        XCTAssertEqual(enteredDE["isFullScreen"] as? Bool, true)
        let deStatus = (enteredDE["statusMessage"] as? String) ?? ""
        XCTAssertFalse(deStatus.isEmpty)
        XCTAssertNotEqual(deStatus, "Press F11 to exit fullscreen mode.", "German .mo catalog must localize A_FULLSCREEN status message")
        XCTAssertTrue(deStatus.contains("F11"), "Localized German status should reference F11: \(deStatus)")
    }

    // MARK: - 4. `CUT`/`COPY`/`COPYWI`/`COPYCT`/`COPYBM`/`COPYSVG` Guards E2E

    func testCopyCutCollapsedCaretAndThinSelectionGuardsE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave34-CopyGuards-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Hello World"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "Second Cell"])

        // 4A. Thin selection -> ALL SIX (CUT, COPY, COPYWI, COPYCT, COPYBM, COPYSVG) emit exact C++ NoThin()
        _ = try session.command("configurePasteboard", args: [
            "mode": "simulated",
            "behavior": "normal",
            "externalText": "SentinelClipboard"
        ])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 0])
        for cmd in ["CUT", "COPY", "COPYWI", "COPYCT", "COPYBM", "COPYSVG"] {
            _ = try session.command("setStatusMessage", args: ["text": ""])
            let res = try session.command(cmd)
            XCTAssertEqual(
                res["statusMessage"] as? String,
                "This operation doesn't work on thin selections.",
                "\(cmd) on thin selection must emit exact C++ NoThin()"
            )
            XCTAssertEqual(
                res["pasteboardText"] as? String,
                "SentinelClipboard",
                "\(cmd) on thin selection must not overwrite clipboard"
            )
        }

        // Localized zh-Hans NoThin() check
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let zhThin = try session.command("COPY")
        XCTAssertEqual(zhThin["statusMessage"] as? String, "此操作不适用于细长选择区。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 4B. Collapsed inline-edit caret -> CUT, COPY, COPYWI, COPYCT emit exact C++ "No text selected."
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "Hello World",
            "caretStart": 5,
            "caretEnd": 5
        ])
        for cmd in ["CUT", "COPY", "COPYWI", "COPYCT"] {
            _ = try session.command("setStatusMessage", args: ["text": ""])
            let res = try session.command(cmd)
            XCTAssertEqual(
                res["statusMessage"] as? String,
                "No text selected.",
                "\(cmd) with collapsed inline caret must emit exact C++ 'No text selected.'"
            )
            XCTAssertEqual(
                res["pasteboardText"] as? String,
                "SentinelClipboard",
                "\(cmd) with collapsed inline caret must not mutate clipboard"
            )
            XCTAssertEqual(res["isEditing"] as? Bool, true)
            XCTAssertEqual(res["editingText"] as? String, "Hello World")
        }

        // Localized zh-Hans & zh-Hant "No text selected." check
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        XCTAssertEqual((try session.command("COPY"))["statusMessage"] as? String, "未选择文本。")
        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        XCTAssertEqual((try session.command("CUT"))["statusMessage"] as? String, "未選取文字。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 4C. Collapsed inline-edit caret -> COPYBM and COPYSVG SUCCEED (upstream/src/document.h:3130-3156 only guards Thin())
        let copyBMCollapsed = try session.command("COPYBM")
        XCTAssertEqual(copyBMCollapsed["statusMessage"] as? String, "Bitmap copied to clipboard")
        let copySVGCollapsed = try session.command("COPYSVG")
        XCTAssertEqual(copySVGCollapsed["statusMessage"] as? String, "SVG copied to clipboard")

        // 4D. Non-collapsed inline-edit selection -> COPY & CUT work cleanly on selected substring
        _ = try session.command("setInlineEdit", args: [
            "path": "0",
            "text": "Hello World",
            "caretStart": 6,
            "caretEnd": 11
        ])
        let copiedRange = try session.command("COPY")
        XCTAssertEqual(copiedRange["pasteboardText"] as? String, "World")
        let cutRange = try session.command("CUT")
        XCTAssertEqual(cutRange["pasteboardText"] as? String, "World")
        XCTAssertEqual(cutRange["editingText"] as? String, "Hello ")
    }

    // MARK: - 5. `A_IMAGE` Exact C++ `OneCell()`, Thin-Selection Enablement & Insertion E2E

    func testImageOneCellAndThinSelectionMenuAndInsertionE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave34-Image-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngURL = tempDir.appendingPathComponent("sample.png")
        try makeTestPNGData(width: 12, height: 10).write(to: pngURL)

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        // 5A. Multi-cell non-thin selection (2x1 and 2x2): menu disabled + exact C++ OneCell() error
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 1])
        XCTAssertEqual((try session.menuItem(id: "IMAGE"))["enabled"] as? Bool, false)

        let imgCmdMulti = try session.command("IMAGE")
        XCTAssertEqual(
            imgCmdMulti["statusMessage"] as? String,
            "This operation works on a single selected cell only."
        )

        let imgFileMulti = try session.command("insertImageFile", args: ["path": pngURL.path])
        XCTAssertEqual(
            imgFileMulti["statusMessage"] as? String,
            "This operation works on a single selected cell only."
        )
        XCTAssertEqual(imgFileMulti["imageCount"] as? Int, 0)
        XCTAssertEqual(imgFileMulti["dirty"] as? Bool, false)

        // Localized zh-Hans OneCell() on multi-cell IMAGE
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let zhOneCell = try session.command("IMAGE")
        XCTAssertEqual(zhOneCell["statusMessage"] as? String, "此操作仅适用于单个选中的单元格。")
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 5B. Single cell (1x1): menu enabled, cancel is no-op, choosing file embeds image
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        XCTAssertEqual((try session.menuItem(id: "IMAGE"))["enabled"] as? Bool, true)

        let afterSingleCancel = try session.command("insertImageFile", args: [:])
        XCTAssertEqual(afterSingleCancel["imageCount"] as? Int, 0)
        XCTAssertEqual(afterSingleCancel["dirty"] as? Bool, false)

        let afterSingleInsert = try session.command("insertImageFile", args: ["path": pngURL.path])
        XCTAssertEqual(afterSingleInsert["imageCount"] as? Int, 1)
        XCTAssertEqual(afterSingleInsert["cellImage"] as? Int, 0)

        // 5C. Horizontal thin selection (w=1, h=0): menu enabled, cancel leaves grid unexpanded, OK expands + inserts in 1 undo step
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 0])
        XCTAssertEqual((try session.menuItem(id: "IMAGE"))["enabled"] as? Bool, true)

        let afterThinCancel = try session.command("insertImageFile", args: [:])
        XCTAssertEqual(afterThinCancel["rootRows"] as? Int, 2, "Cancelling A_IMAGE on thin selection must not expand grid")

        let afterThinInsert = try session.command("insertImageFile", args: ["path": pngURL.path])
        XCTAssertEqual(afterThinInsert["rootRows"] as? Int, 3, "Choosing image on horizontal thin selection must expand a new row")
        XCTAssertGreaterThanOrEqual(afterThinInsert["cellImage"] as? Int ?? -1, 0)

        // Undo reverses BOTH image insertion and thin-line row expansion atomically
        let afterThinUndo = try session.command("UNDO")
        XCTAssertEqual(afterThinUndo["rootRows"] as? Int, 2)

        // 5D. Vertical thin selection (w=0, h=1): menu enabled, expands column + embeds image cleanly
        _ = try session.command("select", args: ["grid": [], "x": 1, "y": 0, "w": 0, "h": 1])
        XCTAssertEqual((try session.menuItem(id: "IMAGE"))["enabled"] as? Bool, true)
        let afterVertThin = try session.command("insertImageFile", args: ["path": pngURL.path])
        XCTAssertEqual(afterVertThin["rootCols"] as? Int, 3)
        XCTAssertGreaterThanOrEqual(afterVertThin["cellImage"] as? Int ?? -1, 0)
    }

    // MARK: - 6. `A_MARK*` Keyboard Shortcuts, Non-Latin KeyCodes, Zero Collisions & Live Dispatch E2E

    func testMarkShortcutsRegistryNonLatinResolutionZeroCollisionsAndLiveDispatchE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave34-MarkShortcuts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "sum"])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])

        // 6A. Audit defaultShortcuts: exact 1:1 C++ A_MARK* bindings & zero collisions across entire table
        let audit = try session.command("testShortcutEngine")
        let defaults = try XCTUnwrap(audit["defaultShortcuts"] as? [String: String])
        XCTAssertEqual(defaults["MARKDATA"], "CTRL+ALT+D")
        XCTAssertEqual(defaults["MARKCODE"], "CTRL+ALT+O")
        XCTAssertEqual(defaults["MARKVARD"], "CTRL+ALT+A")
        XCTAssertEqual(defaults["MARKVARU"], "CTRL+ALT+R")
        XCTAssertEqual(defaults["MARKVIEWH"], "CTRL+ALT+.")
        XCTAssertEqual(defaults["MARKVIEWV"], "CTRL+ALT+,")
        XCTAssertNil(defaults["MARKFORMULA"], "A_MARKFORMULA has no default shortcut in C++ tsframe.h:852")

        var seenCombos: [String: String] = [:]
        for (cmd, combo) in defaults {
            if let existing = seenCombos[combo] {
                XCTFail("Duplicate default shortcut collision on \(combo): \(existing) vs \(cmd)")
            }
            seenCombos[combo] = cmd
        }

        // 6B. Non-Latin & Option-shifted physical keyCode resolution via ShortcutManager
        let resolutionCases: [(key: String, keyCode: Int, expectedCombo: String, expectedCmd: String)] = [
            ("∂", 2, "CTRL+ALT+D", "MARKDATA"),     // kVK_ANSI_D with Option dead/symbol char
            ("ø", 31, "CTRL+ALT+O", "MARKCODE"),    // kVK_ANSI_O
            ("å", 0, "CTRL+ALT+A", "MARKVARD"),     // kVK_ANSI_A
            ("®", 15, "CTRL+ALT+R", "MARKVARU"),    // kVK_ANSI_R
            ("。", 47, "CTRL+ALT+.", "MARKVIEWH"),  // kVK_ANSI_Period on Chinese keyboard
            ("≥", 47, "CTRL+ALT+.", "MARKVIEWH"),   // kVK_ANSI_Period with Option on US keyboard
            ("，", 43, "CTRL+ALT+,", "MARKVIEWV"),  // kVK_ANSI_Comma on Chinese keyboard
            ("≤", 43, "CTRL+ALT+,", "MARKVIEWV")    // kVK_ANSI_Comma with Option on US keyboard
        ]
        for tc in resolutionCases {
            let res = try session.command("testShortcutEngine", args: [
                "key": tc.key,
                "keyCode": tc.keyCode,
                "cmd": true,
                "opt": true,
                "shift": false
            ])
            XCTAssertEqual(res["computedShortcut"] as? String, tc.expectedCombo, "key=\(tc.key) keyCode=\(tc.keyCode)")
            XCTAssertEqual(res["resolvedCommand"] as? String, tc.expectedCmd, "key=\(tc.key) keyCode=\(tc.keyCode)")
        }

        // 6C. Live canvas keyboard dispatch (`sendCanvasKeyDown`) for all 6 A_MARK* shortcuts
        // Cell types (`EditCommands.cellTypeCommands`): CT_DATA=0, CT_CODE=1, CT_VARD=2, CT_VIEWH=3, CT_VARU=4, CT_VIEWV=5
        let liveKeyCases: [(chars: String, raw: String, keyCode: Int, expectedType: Int, expectedMenuID: String)] = [
            ("ø", "o", 31, 1, "MARKCODE"),
            ("å", "a", 0, 2, "MARKVARD"),
            ("®", "r", 15, 4, "MARKVARU"),
            ("≥", ".", 47, 3, "MARKVIEWH"),
            ("≤", ",", 43, 5, "MARKVIEWV"),
            ("∂", "d", 2, 0, "MARKDATA")
        ]
        for kc in liveKeyCases {
            let state = try session.command("sendCanvasKeyDown", args: [
                "characters": kc.chars,
                "charactersIgnoringModifiers": kc.raw,
                "keyCode": kc.keyCode,
                "cmd": true,
                "opt": true
            ])
            XCTAssertEqual(state["cellType"] as? Int, kc.expectedType, "⌘⌥\(kc.raw) must set cellType=\(kc.expectedType) (\(kc.expectedMenuID))")
            XCTAssertEqual((try session.menuItem(id: kc.expectedMenuID))["checked"] as? Bool, true)
        }
    }
}
