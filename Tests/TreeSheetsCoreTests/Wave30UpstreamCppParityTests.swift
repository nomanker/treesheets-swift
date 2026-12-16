import AppKit
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
import TreeSheetsCore

/// Wave 30 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Full `A_RUNSCRIPTCODE` ("Run Lobster code") Editor Dialog (`upstream/src/tsframe.h:1642-1735`):
///    dynamic title (`Run Lobster code` vs `Run Lobster code - <scriptFile>`), `Open…` + `"Cannot open file."`,
///    `Open from Menu…` (disabled when empty), `Save` + `Save and Add to Menu` (auto `.lobster` extension, atomic write,
///    `"Error writing to file!"`, deduplicated canonical `userScripts`, button disabled when already in menu),
///    `Cancel` preserving drafted code in `settings.lastLobsterScript`, `Run` passing `"code"` vs `scriptFile`,
///    multi-process persistence of both `lastLobsterScript` and `lastLobsterScriptFile`, and zh-Hans/zh-Hant localization.
/// 2. `A_EXPIMAGE` Lossless WebP + PNG Export & Unified `ExportFile` Status Messages
///    (`upstream/src/document.h:2103-2144, 2553-2565`):
///    lossless `RIFF....WEBPVP8L` encoding pixel-verified via macOS `CGImageSource`, crisp Retina PNG (`\x89PNG`),
///    unified localized `"File exported successfully."` across all export formats, and exact localized error messages
///    (`"Error exporting to SVG file!"`, `"Error exporting to PDF file!"`, `"Error writing to file."`).
/// 3. `A_SHOWTBAR` / `A_SHOWSBAR` Fullscreen Guard & `A_RESETPERSPECTIVE` (`upstream/src/tsframe.h:1600-1624`):
///    guarding toolbar/statusbar toggles while fullscreen, and `RESETPERSPECTIVE` restoring both + bumping revision.
/// 4. Dirty-vs-Autosaved (`"*"` vs `"+"` vs `""`) Indicator & `.cts` Extension Normalization
///    (`upstream/src/document.h:268-280`, `tsframe.h:2382-2392`):
///    `hasPendingChangesSinceAutoSave` / `modificationIndicator` transitions across edit/autosave/undo/redo/
///    `markModifiedWithoutUndo`/save, and automatic `.cts` appending when saving to an extensionless path.
final class Wave30UpstreamCppParityTests: XCTestCase {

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

        func commandExpectingError(_ name: String, args: [String: Any] = [:]) throws -> String {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            XCTAssertEqual(reply["ok"] as? Bool, false, "Expected '\(name)' to fail, got ok=true")
            return (reply["error"] as? String) ?? ""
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

    private func decodeCGImage(_ data: Data) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            throw NSError(domain: "Wave30ImageDecode", code: -1, userInfo: [NSLocalizedDescriptionKey: "CGImageSource failed to decode image data"])
        }
        return cg
    }

    private func extractStraightRGBA(from cgImage: CGImage) throws -> [UInt8] {
        let w = cgImage.width
        let h = cgImage.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let ok = rgba.withUnsafeMutableBytes { buf -> Bool in
            guard let ptr = buf.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            ctx.setBlendMode(.copy)
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        XCTAssertTrue(ok)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            let a = Int(rgba[i + 3])
            if a == 0 {
                rgba[i] = 0; rgba[i + 1] = 0; rgba[i + 2] = 0
            } else if a < 255 {
                rgba[i] = UInt8(min(255, (Int(rgba[i]) * 255 + (a / 2)) / a))
                rgba[i + 1] = UInt8(min(255, (Int(rgba[i + 1]) * 255 + (a / 2)) / a))
                rgba[i + 2] = UInt8(min(255, (Int(rgba[i + 2]) * 255 + (a / 2)) / a))
            }
        }
        return rgba
    }

    // MARK: - 1. Pure-Swift Lossless VP8L WebP Encoder Pixel-Exact Verification

    func testWave30LosslessWebPEncoderPixelExactRoundTripViaImageIO() throws {
        // Case A: Solid flat image (exercises 1-symbol simple prefix codes + long LZ77 runs)
        let solidW = 32
        let solidH = 16
        var solidRGBA = [UInt8](repeating: 0, count: solidW * solidH * 4)
        for i in stride(from: 0, to: solidRGBA.count, by: 4) {
            solidRGBA[i] = 0x22
            solidRGBA[i + 1] = 0x88
            solidRGBA[i + 2] = 0xEE
            solidRGBA[i + 3] = 0xFF
        }
        let solidWebP = try TreeSheetsWebPEncoder.encodeLosslessWebP(rgba: solidRGBA, width: solidW, height: solidH)
        XCTAssertEqual(Array(solidWebP.prefix(4)), Array("RIFF".utf8))
        XCTAssertEqual(Array(solidWebP[8..<12]), Array("WEBP".utf8))
        XCTAssertEqual(Array(solidWebP[12..<16]), Array("VP8L".utf8))
        let solidDecoded = try decodeCGImage(solidWebP)
        XCTAssertEqual(solidDecoded.width, solidW)
        XCTAssertEqual(solidDecoded.height, solidH)
        XCTAssertEqual(try extractStraightRGBA(from: solidDecoded), solidRGBA)

        // Case B: 2-color banded + checkerboard pattern (exercises 2-symbol simple codes + horizontal & vertical LZ77)
        let bandW = 24
        let bandH = 24
        var bandRGBA = [UInt8](repeating: 0, count: bandW * bandH * 4)
        for y in 0..<bandH {
            for x in 0..<bandW {
                let idx = (y * bandW + x) * 4
                let isDark = (y < 12) ? ((x / 4) % 2 == 0) : ((x + y) % 2 == 0)
                bandRGBA[idx] = isDark ? 0x10 : 0xF5
                bandRGBA[idx + 1] = isDark ? 0x20 : 0xFA
                bandRGBA[idx + 2] = isDark ? 0x30 : 0xFF
                bandRGBA[idx + 3] = 0xFF
            }
        }
        let bandWebP = try TreeSheetsWebPEncoder.encodeLosslessWebP(rgba: bandRGBA, width: bandW, height: bandH)
        let bandDecoded = try decodeCGImage(bandWebP)
        XCTAssertEqual(bandDecoded.width, bandW)
        XCTAssertEqual(bandDecoded.height, bandH)
        XCTAssertEqual(try extractStraightRGBA(from: bandDecoded), bandRGBA)

        // Case C: Full 256-value gradient with varied RGB + opaque/transparent alpha (exercises normal canonical Huffman trees)
        let gradW = 64
        let gradH = 32
        var gradRGBA = [UInt8](repeating: 0, count: gradW * gradH * 4)
        for y in 0..<gradH {
            for x in 0..<gradW {
                let idx = (y * gradW + x) * 4
                let transparent = (y == gradH - 1 && x % 3 == 0)
                gradRGBA[idx] = transparent ? 0 : UInt8((x * 4 + y) & 0xFF)
                gradRGBA[idx + 1] = transparent ? 0 : UInt8((y * 8 + x * 3) & 0xFF)
                gradRGBA[idx + 2] = transparent ? 0 : UInt8(((x ^ y) * 5) & 0xFF)
                gradRGBA[idx + 3] = transparent ? 0 : 255
            }
        }
        let gradWebP = try TreeSheetsWebPEncoder.encodeLosslessWebP(rgba: gradRGBA, width: gradW, height: gradH)
        XCTAssertEqual(Array(gradWebP.prefix(4)), Array("RIFF".utf8))
        XCTAssertEqual(Array(gradWebP[8..<12]), Array("WEBP".utf8))
        let riffDeclared = UInt32(gradWebP[4]) | (UInt32(gradWebP[5]) << 8) | (UInt32(gradWebP[6]) << 16) | (UInt32(gradWebP[7]) << 24)
        XCTAssertEqual(Int(riffDeclared), gradWebP.count - 8, "RIFF chunk size must match total file size - 8")
        let gradDecoded = try decodeCGImage(gradWebP)
        XCTAssertEqual(gradDecoded.width, gradW)
        XCTAssertEqual(gradDecoded.height, gradH)
        XCTAssertEqual(try extractStraightRGBA(from: gradDecoded), gradRGBA)
    }

    // MARK: - 2. SheetDocument Dirty-vs-Autosaved Indicator ("*" vs "+" vs "")

    func testWave30SheetDocumentDirtyAutosaveIndicatorAndUndoRedoTransitions() {
        let doc = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 2))
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.hasPendingChangesSinceAutoSave)
        XCTAssertFalse(doc.modifiedSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "")
        XCTAssertEqual(doc.modifiedMark, "")

        // Edit 1 -> "*"
        doc.change { doc.doc.root.grid![0, 0].text = "v1" }
        XCTAssertTrue(doc.dirty)
        XCTAssertTrue(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "*")
        XCTAssertEqual(doc.modifiedMark, "*")

        // Autosave succeeds -> "+"
        doc.markWritten(doc.saveVersion, recovery: true)
        XCTAssertTrue(doc.dirty)
        XCTAssertFalse(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "+")
        XCTAssertEqual(doc.modifiedMark, "+")

        // Throwing change rolls back cleanly without corrupting "+"
        struct SampleError: Error {}
        XCTAssertThrowsError(try doc.change {
            doc.doc.root.grid![0, 0].text = "broken"
            throw SampleError()
        })
        XCTAssertEqual(doc.doc.root.grid![0, 0].text, "v1")
        XCTAssertFalse(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "+")

        // Edit 2 -> "*", then Undo back to Edit 1 -> STILL "*" (not stale "+")
        doc.change { doc.doc.root.grid![0, 0].text = "v2" }
        XCTAssertTrue(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "*")
        XCTAssertTrue(doc.undo())
        XCTAssertEqual(doc.doc.root.grid![0, 0].text, "v1")
        XCTAssertTrue(doc.dirty)
        XCTAssertTrue(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "*")

        // Autosave again -> "+", then markModifiedWithoutUndo -> "*"
        doc.markWritten(doc.saveVersion, recovery: true)
        XCTAssertEqual(doc.modificationIndicator, "+")
        doc.markModifiedWithoutUndo()
        XCTAssertTrue(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "*")

        // Manual save -> ""
        doc.markWritten(doc.saveVersion, recovery: false)
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "")

        // Edit after manual save -> Undo back to exact saved state -> clean "", Redo -> "*"
        doc.change { doc.doc.root.grid![0, 0].text = "v3" }
        XCTAssertEqual(doc.modificationIndicator, "*")
        XCTAssertTrue(doc.undo())
        XCTAssertFalse(doc.dirty)
        XCTAssertFalse(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "")
        XCTAssertTrue(doc.redo())
        XCTAssertTrue(doc.dirty)
        XCTAssertTrue(doc.hasPendingChangesSinceAutoSave)
        XCTAssertEqual(doc.modificationIndicator, "*")
    }

    // MARK: - 3. Full `A_RUNSCRIPTCODE` Editor E2E + Persistence + Localization

    func testWave30EndToEndRunLobsterCodeEditorOpenMenuSaveCancelRunAndPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave30ScriptEditor-\(UUID().uuidString)", isDirectory: true)
        let userDataDir = tempDir.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session1 = try launchSession(userDataDir: userDataDir)
        defer { session1.terminateAndWait() }

        _ = try session1.command("setLanguage", args: ["lang": "en"])
        _ = try session1.command("NEWQUICK")

        // 1. Open `RUNSCRIPTCODE` with empty scriptFile -> title is `"Run Lobster code"`, `canSaveAndAddToMenu == true`
        _ = try session1.command("setBundledScriptsOverride", args: ["scripts": []])
        let openedEmpty = try session1.command("RUNSCRIPTCODE")
        let dlg1 = try XCTUnwrap(openedEmpty["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg1["kind"] as? String, "lobsterScriptRunner")
        XCTAssertEqual(dlg1["title"] as? String, "Run Lobster code")
        XCTAssertEqual(dlg1["scriptFile"] as? String, "")
        XCTAssertEqual(dlg1["canOpenFromMenu"] as? Bool, false, "Open from Menu must be disabled when menu script list is empty")
        XCTAssertEqual(dlg1["canSaveAndAddToMenu"] as? Bool, true)

        // 2. `Open…` on a missing file reports localized `"Cannot open file."` without altering scriptFile
        let missingPath = tempDir.appendingPathComponent("does_not_exist.lobster").path
        let afterMissingOpen = try session1.command("scriptEditorOpen", args: ["path": missingPath])
        XCTAssertEqual(afterMissingOpen["statusMessage"] as? String, "Cannot open file.")
        let dlgAfterMissing = try XCTUnwrap(afterMissingOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgAfterMissing["scriptFile"] as? String, "")
        XCTAssertEqual(dlgAfterMissing["errorMessage"] as? String, "Cannot open file.")

        // 3. Drafting code + `Cancel` STILL persists edited code in `settings.lastLobsterScript` (`tsframe.h:1728`)
        let draftedSnippet = "import std\nts.goto_root()\nts.goto_child(0)\nts.set_text(\"DraftFromCode\")\nts.set_status_message(\"Ran draft\")\n"
        _ = try session1.command("scriptEditorSetCode", args: ["code": draftedSnippet])
        let afterCancel = try session1.command("scriptEditorCancel", args: ["code": draftedSnippet])
        XCTAssertTrue(afterCancel["activeDialog"] is NSNull)
        XCTAssertEqual(afterCancel["lastLobsterScript"] as? String, draftedSnippet)

        // Reopen `RUNSCRIPTCODE` -> restores drafted code seamlessly!
        let reopened = try session1.command("RUNSCRIPTCODE")
        let dlgReopened = try XCTUnwrap(reopened["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgReopened["code"] as? String, draftedSnippet)
        XCTAssertEqual(dlgReopened["title"] as? String, "Run Lobster code")

        // 4. `Run` when `scriptFile` is empty executes with `file: "code"` (`tsframe.h:1730`)
        let afterRunCode = try session1.command("scriptEditorRun", args: ["code": draftedSnippet])
        XCTAssertTrue(afterRunCode["activeDialog"] is NSNull)
        XCTAssertEqual(afterRunCode["lastExecutedLobsterScriptFile"] as? String, "code")
        let rootChildText = try session1.command("selectCell", args: ["path": [0]])
        XCTAssertEqual(rootChildText["cellText"] as? String, "DraftFromCode")

        // 5. `Save` to an extensionless path appends `.lobster` automatically (`tsframe.h:1679`) & updates dynamic title
        _ = try session1.command("RUNSCRIPTCODE")
        let scriptNoExtURL = tempDir.appendingPathComponent("wave30_helper")
        let expectedScriptURL = tempDir.appendingPathComponent("wave30_helper.lobster").resolvingSymlinksInPath().standardizedFileURL
        let savedScriptBody = "import std\nts.goto_root()\nts.goto_child(0)\nts.set_text(\"SavedHelperRan\")\n"
        let afterSave = try session1.command("scriptEditorSave", args: [
            "code": savedScriptBody,
            "path": scriptNoExtURL.path,
            "addToMenu": false
        ])
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedScriptURL.path), "Save must append .lobster automatically")
        XCTAssertEqual(try String(contentsOf: expectedScriptURL, encoding: .utf8), savedScriptBody)
        let dlgAfterSave = try XCTUnwrap(afterSave["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgAfterSave["scriptFile"] as? String, expectedScriptURL.path)
        XCTAssertEqual(dlgAfterSave["title"] as? String, "Run Lobster code - \(expectedScriptURL.path)")
        XCTAssertEqual(dlgAfterSave["canSaveAndAddToMenu"] as? Bool, true, "Plain Save must not add script to menu")
        XCTAssertEqual((afterSave["userScripts"] as? [String])?.count, 0)

        // 6. `Save` failure onto a blocking directory sets localized `"Error writing to file!"`
        let blockingDir = tempDir.appendingPathComponent("blocked_script.lobster", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        let afterWriteErr = try session1.command("scriptEditorSave", args: [
            "code": savedScriptBody,
            "path": blockingDir.path,
            "addToMenu": true
        ])
        XCTAssertEqual(afterWriteErr["statusMessage"] as? String, "Error writing to file!")
        XCTAssertEqual((afterWriteErr["userScripts"] as? [String])?.count, 0, "Failed write must not pollute userScripts")

        // 7. `Save and Add to Menu` adds canonical path (deduplicated) & disables `Save and Add to Menu` (`tsframe.h:1652`)
        let afterSaveAndAdd = try session1.command("scriptEditorSave", args: [
            "code": savedScriptBody,
            "addToMenu": true
        ])
        let userScripts = (afterSaveAndAdd["userScripts"] as? [String]) ?? []
        XCTAssertEqual(userScripts, [expectedScriptURL.path])
        let dlgAfterAdd = try XCTUnwrap(afterSaveAndAdd["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgAfterAdd["canSaveAndAddToMenu"] as? Bool, false, "Save and Add to Menu must be disabled once scriptFile is in menu")
        XCTAssertEqual(dlgAfterAdd["canOpenFromMenu"] as? Bool, true, "Open from Menu must be enabled once a menu script exists")

        // 8. `Open…` external script + `Open from Menu…` loading saved script + `Run` passing exact `scriptFile`
        let externalScriptURL = tempDir.appendingPathComponent("external_one.lobster").resolvingSymlinksInPath().standardizedFileURL
        try "import std\nts.set_status_message(\"External\")\n".write(to: externalScriptURL, atomically: true, encoding: .utf8)
        let afterOpenExt = try session1.command("scriptEditorOpen", args: ["path": externalScriptURL.path])
        let dlgAfterOpenExt = try XCTUnwrap(afterOpenExt["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgAfterOpenExt["title"] as? String, "Run Lobster code - \(externalScriptURL.path)")
        XCTAssertEqual(dlgAfterOpenExt["canSaveAndAddToMenu"] as? Bool, true)

        // Open back from menu
        let afterOpenMenu = try session1.command("scriptEditorOpenFromMenu", args: ["target": expectedScriptURL.path])
        let dlgAfterOpenMenu = try XCTUnwrap(afterOpenMenu["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgAfterOpenMenu["scriptFile"] as? String, expectedScriptURL.path)
        XCTAssertEqual(dlgAfterOpenMenu["code"] as? String, savedScriptBody)
        XCTAssertEqual(dlgAfterOpenMenu["canSaveAndAddToMenu"] as? Bool, false)

        // Run from associated file -> passes `expectedScriptURL.path` (NOT `"code"`)
        let afterRunFile = try session1.command("scriptEditorRun", args: ["code": savedScriptBody])
        XCTAssertEqual(afterRunFile["lastExecutedLobsterScriptFile"] as? String, expectedScriptURL.path)
        let updatedCell = try session1.command("selectCell", args: ["path": [0]])
        XCTAssertEqual(updatedCell["cellText"] as? String, "SavedHelperRan")

        // 9. Verify Simplified (`zh_CN`) and Traditional (`zh_TW`) Chinese dialog titles & error strings
        _ = try session1.command("setLanguage", args: ["lang": "zh-Hans"])
        let zhCNDialog = try session1.command("RUNSCRIPTCODE")
        let zhCNInfo = try XCTUnwrap(zhCNDialog["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNInfo["title"] as? String, "运行 Lobster 代码 - \(expectedScriptURL.path)")
        let zhCNErr = try session1.command("scriptEditorOpen", args: ["path": missingPath])
        XCTAssertEqual(zhCNErr["statusMessage"] as? String, "无法打开文件。")

        _ = try session1.command("setLanguage", args: ["lang": "zh-Hant"])
        let zhTWDialog = try session1.command("RUNSCRIPTCODE")
        let zhTWInfo = try XCTUnwrap(zhTWDialog["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWInfo["title"] as? String, "執行 Lobster 程式碼 - \(expectedScriptURL.path)")
        let zhTWWriteErr = try session1.command("scriptEditorSave", args: ["code": savedScriptBody, "path": blockingDir.path, "addToMenu": false])
        XCTAssertEqual(zhTWWriteErr["statusMessage"] as? String, "寫入檔案出錯！")

        session1.terminateAndWait()

        // 10. Restart process with same `--user-data-dir` -> persists BOTH `lastLobsterScript` and `lastLobsterScriptFile`!
        let session2 = try launchSession(userDataDir: userDataDir)
        defer { session2.terminateAndWait() }

        let persisted = try session2.command("setLanguage", args: ["lang": "en"])
        XCTAssertEqual(persisted["lastLobsterScript"] as? String, savedScriptBody)
        XCTAssertEqual(persisted["lastLobsterScriptFile"] as? String, expectedScriptURL.path)
        let reopenedAfterRestart = try session2.command("RUNSCRIPTCODE")
        let dlgRestart = try XCTUnwrap(reopenedAfterRestart["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlgRestart["title"] as? String, "Run Lobster code - \(expectedScriptURL.path)")
        XCTAssertEqual(dlgRestart["canSaveAndAddToMenu"] as? Bool, false)
    }

    // MARK: - 4. WebP + PNG Export, Unified Export Messages, Fullscreen Chrome Guard & .cts Normalization

    func testWave30EndToEndWebPAndPNGExportUnifiedMessagesFullscreenChromeGuardAndCtsNormalization() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave30ExportChromeTitle-\(UUID().uuidString)", isDirectory: true)
        let userDataDir = tempDir.appendingPathComponent("userdata", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchSession(userDataDir: userDataDir)
        defer { session.terminateAndWait() }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("NEWQUICK")
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("setCellText", args: ["text": "Wave 30 Export Check"])

        // --- Deliverable 4: Extensionless `.cts` Normalization + "*" -> "+" -> "" Title Transitions ---
        let extensionlessSavePath = tempDir.appendingPathComponent("plain_report").path
        let expectedCTSURL = tempDir.appendingPathComponent("plain_report.cts").standardizedFileURL
        let afterSaveNoExt = try session.command("save", args: ["path": extensionlessSavePath])
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedCTSURL.path), "saveDocument must auto-append .cts when path has no extension")
        XCTAssertEqual((afterSaveNoExt["documentName"] as? String), "plain_report.cts")
        XCTAssertEqual((afterSaveNoExt["filePath"] as? String)?.hasSuffix("/plain_report.cts"), true)
        XCTAssertEqual(afterSaveNoExt["modificationIndicator"] as? String, "")
        XCTAssertEqual(afterSaveNoExt["hasPendingChangesSinceAutoSave"] as? Bool, false)
        XCTAssertEqual(afterSaveNoExt["windowTitle"] as? String, "plain_report.cts — TreeSheets")

        // Edit -> "*"
        _ = try session.command("selectCell", args: ["path": [1]])
        let afterDirtyEdit = try session.command("setCellText", args: ["text": "Pending Autosave"])
        XCTAssertEqual(afterDirtyEdit["modificationIndicator"] as? String, "*")
        XCTAssertEqual(afterDirtyEdit["modifiedMark"] as? String, "*")
        XCTAssertEqual(afterDirtyEdit["hasPendingChangesSinceAutoSave"] as? Bool, true)
        XCTAssertEqual(afterDirtyEdit["windowTitle"] as? String, "plain_report.cts* — TreeSheets")

        // Autosave -> "+"
        let afterAutosave = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertEqual(afterAutosave["modificationIndicator"] as? String, "+")
        XCTAssertEqual(afterAutosave["modifiedMark"] as? String, "+")
        XCTAssertEqual(afterAutosave["hasPendingChangesSinceAutoSave"] as? Bool, false)
        XCTAssertEqual(afterAutosave["windowTitle"] as? String, "plain_report.cts+ — TreeSheets")

        // Manual save -> ""
        let afterManualSave = try session.command("save")
        XCTAssertEqual(afterManualSave["modificationIndicator"] as? String, "")
        XCTAssertEqual(afterManualSave["hasPendingChangesSinceAutoSave"] as? Bool, false)
        XCTAssertEqual(afterManualSave["windowTitle"] as? String, "plain_report.cts — TreeSheets")

        // --- Deliverable 2: Lossless WebP + PNG `EXPIMAGE` & Unified `ExportFile` Status Messages ---
        let pngURL = tempDir.appendingPathComponent("sheet_out.png")
        let webpURL = tempDir.appendingPathComponent("sheet_out.webp")
        let upperWebpURL = tempDir.appendingPathComponent("sheet_out_upper.WEBP")

        let afterPNG = try session.command("exportFile", args: ["format": "EXPIMAGE", "path": pngURL.path])
        XCTAssertEqual(afterPNG["statusMessage"] as? String, "File exported successfully.")
        let pngData = try Data(contentsOf: pngURL)
        XCTAssertGreaterThan(pngData.count, 32)
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "PNG export must start with \\x89PNG signature")
        let decodedPNG = try decodeCGImage(pngData)

        let afterWebP = try session.command("exportFile", args: ["format": "EXPIMAGE", "path": webpURL.path])
        XCTAssertEqual(afterWebP["statusMessage"] as? String, "File exported successfully.")
        let webpData = try Data(contentsOf: webpURL)
        XCTAssertGreaterThan(webpData.count, 20)
        XCTAssertEqual(Array(webpData.prefix(4)), Array("RIFF".utf8), "WebP export must start with RIFF header")
        XCTAssertEqual(Array(webpData[8..<12]), Array("WEBP".utf8), "WebP export must contain WEBP signature")
        let decodedWebP = try decodeCGImage(webpData)
        XCTAssertEqual(decodedWebP.width, decodedPNG.width)
        XCTAssertEqual(decodedWebP.height, decodedPNG.height)
        XCTAssertEqual(
            try extractStraightRGBA(from: decodedWebP),
            try extractStraightRGBA(from: decodedPNG),
            "Lossless WebP export must match PNG export pixel-for-pixel!"
        )

        // Case-insensitive `.WEBP` extension
        let afterUpperWebP = try session.command("exportFile", args: ["format": "EXPIMAGE", "path": upperWebpURL.path])
        XCTAssertEqual(afterUpperWebP["statusMessage"] as? String, "File exported successfully.")
        let upperWebPData = try Data(contentsOf: upperWebpURL)
        XCTAssertEqual(Array(upperWebPData.prefix(4)), Array("RIFF".utf8))
        XCTAssertEqual(Array(upperWebPData[8..<12]), Array("WEBP".utf8))

        // Unified `"File exported successfully."` across all remaining export formats
        let formatChecks: [(String, String)] = [
            ("EXPSVG", "out.svg"),
            ("EXPPDF", "out.pdf"),
            ("EXPHTMLT", "out.html"),
            ("EXPXML", "out.xml"),
            ("EXPCSV", "out.csv"),
            ("EXPTSV", "out.tsv"),
            ("EXPTEXT", "out.txt"),
            ("EXPMD", "out.md"),
            ("EXPJSON", "out.json")
        ]
        for (fmt, filename) in formatChecks {
            let outURL = tempDir.appendingPathComponent(filename)
            let res = try session.command("exportFile", args: ["format": fmt, "path": outURL.path])
            XCTAssertEqual(res["statusMessage"] as? String, "File exported successfully.", "Format \(fmt) must emit unified success message")
            XCTAssertTrue(FileManager.default.fileExists(atPath: outURL.path))
        }

        // Localized error messages on export write failure (blocking directory at destination)
        let blockSVG = tempDir.appendingPathComponent("dir_block.svg", isDirectory: true)
        let blockPDF = tempDir.appendingPathComponent("dir_block.pdf", isDirectory: true)
        let blockIMG = tempDir.appendingPathComponent("dir_block.webp", isDirectory: true)
        let blockTXT = tempDir.appendingPathComponent("dir_block.txt", isDirectory: true)
        for dir in [blockSVG, blockPDF, blockIMG, blockTXT] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let svgErr = try session.commandExpectingError("exportFile", args: ["format": "EXPSVG", "path": blockSVG.path])
        XCTAssertTrue(svgErr.contains("Error exporting to SVG file!"), "Unexpected SVG error: \(svgErr)")
        let pdfErr = try session.commandExpectingError("exportFile", args: ["format": "EXPPDF", "path": blockPDF.path])
        XCTAssertTrue(pdfErr.contains("Error exporting to PDF file!"), "Unexpected PDF error: \(pdfErr)")
        let imgErr = try session.commandExpectingError("exportFile", args: ["format": "EXPIMAGE", "path": blockIMG.path])
        XCTAssertTrue(imgErr.contains("Error writing to file."), "Unexpected image error: \(imgErr)")
        let txtErr = try session.commandExpectingError("exportFile", args: ["format": "EXPTEXT", "path": blockTXT.path])
        XCTAssertTrue(txtErr.contains("Error writing to file."), "Unexpected text error: \(txtErr)")

        // Chinese localization for export success & failure messages
        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let zhSuccess = try session.command("exportFile", args: ["format": "EXPTEXT", "path": tempDir.appendingPathComponent("zh.txt").path])
        XCTAssertEqual(zhSuccess["statusMessage"] as? String, "文件导出成功。")
        let zhSVGErr = try session.commandExpectingError("exportFile", args: ["format": "EXPSVG", "path": blockSVG.path])
        XCTAssertTrue(zhSVGErr.contains("导出 SVG 文件出错！"), "Unexpected zh_CN SVG error: \(zhSVGErr)")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let zhTWSuccess = try session.command("exportFile", args: ["format": "EXPTEXT", "path": tempDir.appendingPathComponent("zhtw.txt").path])
        XCTAssertEqual(zhTWSuccess["statusMessage"] as? String, "檔案輸出成功。")
        let zhTWPDFErr = try session.commandExpectingError("exportFile", args: ["format": "EXPPDF", "path": blockPDF.path])
        XCTAssertTrue(zhTWPDFErr.contains("輸出 PDF 檔案出錯！"), "Unexpected zh_TW PDF error: \(zhTWPDFErr)")

        // --- Deliverable 3: `SHOWTBAR` / `SHOWSBAR` Fullscreen Guard & `RESETPERSPECTIVE` ---
        let normalStart = try session.command("setLanguage", args: ["lang": "en"])
        let prefsStart = try XCTUnwrap(normalStart["preferences"] as? [String: Bool])
        XCTAssertEqual(prefsStart["SHOWTBAR"], true)
        XCTAssertEqual(prefsStart["SHOWSBAR"], true)
        XCTAssertEqual(normalStart["isFullScreen"] as? Bool, false)

        // Enter fullscreen -> `SHOWTBAR` & `SHOWSBAR` must be guarded (no-op!)
        let enteredFS = try session.command("FULLSCREEN")
        XCTAssertEqual(enteredFS["isFullScreen"] as? Bool, true)

        let fsTbar = try session.command("SHOWTBAR")
        XCTAssertEqual((fsTbar["preferences"] as? [String: Bool])?["SHOWTBAR"], true, "SHOWTBAR must be guarded while fullscreen")
        let fsSbar = try session.command("SHOWSBAR")
        XCTAssertEqual((fsSbar["preferences"] as? [String: Bool])?["SHOWSBAR"], true, "SHOWSBAR must be guarded while fullscreen")

        // Exit fullscreen -> toggles work normally
        let exitedFS = try session.command("FULLSCREEN")
        XCTAssertEqual(exitedFS["isFullScreen"] as? Bool, false)

        let offTbar = try session.command("SHOWTBAR")
        XCTAssertEqual((offTbar["preferences"] as? [String: Bool])?["SHOWTBAR"], false)
        let offSbar = try session.command("SHOWSBAR")
        XCTAssertEqual((offSbar["preferences"] as? [String: Bool])?["SHOWSBAR"], false)
        let revBeforeReset = (offSbar["revisionToken"] as? Int) ?? 0

        // `RESETPERSPECTIVE` restores BOTH `showToolbar = true` and `showStatusBar = true` and bumps UI revision!
        let afterReset = try session.command("RESETPERSPECTIVE")
        let prefsAfterReset = try XCTUnwrap(afterReset["preferences"] as? [String: Bool])
        XCTAssertEqual(prefsAfterReset["SHOWTBAR"], true)
        XCTAssertEqual(prefsAfterReset["SHOWSBAR"], true)
        XCTAssertGreaterThan((afterReset["revisionToken"] as? Int) ?? 0, revBeforeReset)
    }
}
