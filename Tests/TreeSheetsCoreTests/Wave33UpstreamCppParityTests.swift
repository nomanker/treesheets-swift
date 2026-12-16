import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 33 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Lobster `ScreenRect()` exact viewport/camera/macOS top-left screen-space coordinates +
///    headless fallback + folded/outside-view zero-rect guard (`upstream/src/treesheets_impl.h:666-678`).
/// 2. Lobster `SetSpanStyle` / `SetSpanTextColor` / `SetLink` / `GetSpan*` UTF-8 byte offsets
///    (ASCII, 3-byte CJK, 4-byte Emoji), bounds/overflow safety, `& 0x1F` style & 24-bit color
///    masking, run coalescing/normalization, empty-target unlink, and `c.edited` updates
///    (`upstream/src/treesheets_impl.h:350-439`).
/// 3. macOS `BypassMacMenuForFunctionKeys` routing unmodified `.function` keys directly to
///    `MetalCanvasView.keyDown(with:)` while preserving `⌘`-shortcuts, custom bindings, and
///    modal/Print-Preview/native-text-field guards (`upstream/src/macos.mm:43-54`, `tscanvas.h:48-55`).
/// 4. macOS single-instance Unix domain socket IPC forwarding (`<userDataDirectory>/treesheets-ipc.sock`)
///    for `"*"` toggle-shown, file-open forwarding + deminiaturize, `-i` isolation, stale socket
///    recovery, and `applicationWillTerminate` cleanup (`upstream/src/tsapp.h:5-15, 74-93`).
final class Wave33UpstreamCppParityTests: XCTestCase {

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

        func evalLobster(code: String) throws -> (ok: Bool, result: String, error: String) {
            let idStr = "\(nextRequestID)"
            nextRequestID += 1
            let reply = try sendRaw([
                "id": idStr,
                "token": token,
                "cmd": "eval",
                "code": code
            ])
            return (
                (reply["ok"] as? Bool) ?? false,
                (reply["result"] as? String) ?? "",
                (reply["error"] as? String) ?? ""
            )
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

    private func launchHeadlessSession(
        userDataDir: URL,
        extraArgs: [String] = [],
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
        launchArgs.append(contentsOf: extraArgs)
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
            throw NSError(domain: "Wave33Tests", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless agent socket"])
        }
        let tokPath = sock + ".token"
        let token = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: tokPath, token: token)
    }

    private func parseRect(_ raw: Any?) -> (x: Int, y: Int, w: Int, h: Int)? {
        guard let arr = raw as? [Any], arr.count == 2,
              let origin = arr[0] as? [Any], origin.count == 2,
              let size = arr[1] as? [Any], size.count == 2,
              let x = (origin[0] as? NSNumber)?.intValue,
              let y = (origin[1] as? NSNumber)?.intValue,
              let w = (size[0] as? NSNumber)?.intValue,
              let h = (size[1] as? NSNumber)?.intValue else {
            return nil
        }
        return (x, y, w, h)
    }

    // MARK: - 1. Lobster ScreenRect() Viewport/Camera/Screen-Space & Headless Fallback

    func testScreenRectLiveCameraZoomScrollCenterFoldedAndHeadlessFallbackE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave33-ScreenRect-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        // Build a 2x2 root grid where cell [0] has a 2x2 subgrid and cell [1] is a sibling.
        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "ParentGroup"])
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("ENTERGRID")
        _ = try session.command("setCellText", args: ["path": [0, 0], "text": "ChildAlpha"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "SiblingBeta"])

        // 1A. Headless fallback: centered vs uncentered, and scaled vs unscaled
        // Default `centered` is true; toggle `CENTERED` off first.
        _ = try session.command("CENTERED")
        let uncenteredEval = try session.evalLobster(code: """
        ts.goto_root()
        let p0, s0 = ts.get_screen_rect()
        ts.agent_result(string(p0.x) + "," + string(p0.y) + "," + string(s0.x) + "," + string(s0.y))
        """)
        XCTAssertTrue(uncenteredEval.ok, uncenteredEval.error)
        let unc = uncenteredEval.result.split(separator: ",").compactMap { Int($0) }
        XCTAssertEqual(unc.count, 4)
        XCTAssertEqual(unc[0], 6, "Uncentered headless root X must equal outer gutter margin (6)")
        XCTAssertEqual(unc[1], 6, "Uncentered headless root Y must equal outer gutter margin (6)")
        XCTAssertGreaterThan(unc[2], 40)
        XCTAssertGreaterThan(unc[3], 20)

        _ = try session.command("CENTERED")
        let centeredEval = try session.evalLobster(code: """
        ts.goto_root()
        let p0, s0 = ts.get_screen_rect()
        ts.agent_result(string(p0.x) + "," + string(p0.y) + "," + string(s0.x) + "," + string(s0.y))
        """)
        XCTAssertTrue(centeredEval.ok, centeredEval.error)
        let cen = centeredEval.result.split(separator: ",").compactMap { Int($0) }
        XCTAssertEqual(cen.count, 4)
        XCTAssertGreaterThan(cen[0], unc[0], "Centered headless root X must shift right into viewport center")
        XCTAssertGreaterThan(cen[1], unc[1], "Centered headless root Y must shift down into viewport center")
        XCTAssertEqual(cen[2], unc[2], "Centering without scaling preserves width")
        XCTAssertEqual(cen[3], unc[3], "Centering without scaling preserves height")

        _ = try session.command("SCALED")
        let scaledEval = try session.evalLobster(code: """
        ts.goto_root()
        let p0, s0 = ts.get_screen_rect()
        ts.agent_result(string(p0.x) + "," + string(p0.y) + "," + string(s0.x) + "," + string(s0.y))
        """)
        XCTAssertTrue(scaledEval.ok, scaledEval.error)
        let sca = scaledEval.result.split(separator: ",").compactMap { Int($0) }
        XCTAssertEqual(sca.count, 4)
        XCTAssertGreaterThan(sca[2], unc[2] * 2, "Scaled presentation view must scale up small sheet width")
        XCTAssertGreaterThan(sca[3], unc[3] * 2, "Scaled presentation view must scale up small sheet height")

        // Reset scaled view option for fold/view checks
        _ = try session.command("SCALED")

        // 1B. Folded ancestor returns [[0, 0], [0, 0]] for descendants, while folded cell itself stays drawn
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("FOLD")
        let foldedEval = try session.evalLobster(code: """
        ts.goto_path([0])
        let fp, fs = ts.get_screen_rect()
        ts.goto_path([0, 0])
        let cp, cs = ts.get_screen_rect()
        ts.agent_result(string(fs.x > 0 and fs.y > 0) + "|" + string(cp.x) + "," + string(cp.y) + "," + string(cs.x) + "," + string(cs.y))
        """)
        XCTAssertTrue(foldedEval.ok, foldedEval.error)
        XCTAssertEqual(foldedEval.result, "true|0,0,0,0", "Folded cell is drawn; descendant inside folded ancestor must return zeroes")

        // 1C. Zoomed into folded cell [0] (doc.view == [0]): [0] and [0,0] are drawn; root [] and sibling [1] return zeroes!
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("ZOOMIN")
        let zoomedViewEval = try session.evalLobster(code: """
        ts.goto_root()
        let rp, rs = ts.get_screen_rect()
        ts.goto_path([1])
        let sp, ss = ts.get_screen_rect()
        ts.goto_path([0])
        let vp, vs = ts.get_screen_rect()
        ts.goto_path([0, 0])
        let cp, cs = ts.get_screen_rect()
        ts.agent_result(
            string(rp.x) + "," + string(rp.y) + "," + string(rs.x) + "," + string(rs.y) + "|" +
            string(sp.x) + "," + string(sp.y) + "," + string(ss.x) + "," + string(ss.y) + "|" +
            string(vs.x > 0 and vs.y > 0) + "|" +
            string(cs.x > 0 and cs.y > 0)
        )
        """)
        XCTAssertTrue(zoomedViewEval.ok, zoomedViewEval.error)
        XCTAssertEqual(zoomedViewEval.result, "0,0,0,0|0,0,0,0|true|true")

        // Zoom back out & unfold [0] for live MetalCanvasView verification
        _ = try session.command("ZOOMOUT")
        _ = try session.command("selectCell", args: ["path": [0]])
        _ = try session.command("FOLD")

        // 1D. Live MetalCanvasView: exact presentedCamera + top-left macOS screen coordinate conversion
        let liveBase = try session.command("testScreenRectLiveCanvas", args: [
            "windowX": 140,
            "windowY": 160,
            "windowWidth": 900,
            "windowHeight": 600,
            "centered": true,
            "scaled": false,
            "paths": [[], [0], [0, 0], [1]],
            "code": """
            ts.goto_path([0, 0])
            let p, s = ts.get_screen_rect()
            ts.agent_result(string(p.x) + "," + string(p.y) + "," + string(s.x) + "," + string(s.y))
            """
        ])
        let baseAudit = try XCTUnwrap(liveBase["screenRectLiveAudit"] as? [String: Any])
        let baseCam = try XCTUnwrap(baseAudit["camera"] as? [String: Any])
        let baseWin = try XCTUnwrap(baseAudit["windowCocoaFrame"] as? [String: Any])
        let baseRects = try XCTUnwrap(baseAudit["rects"] as? [String: Any])
        let baseBoxes = try XCTUnwrap(baseAudit["boxes"] as? [String: Any])
        let baseZoom = (baseCam["zoom"] as? NSNumber)?.doubleValue ?? 0
        let basePanX = (baseCam["panX"] as? NSNumber)?.doubleValue ?? 0
        let basePanY = (baseCam["panY"] as? NSNumber)?.doubleValue ?? 0
        XCTAssertEqual(baseZoom, 1.0, accuracy: 1e-4)
        XCTAssertGreaterThan(basePanX, 0.0)
        XCTAssertGreaterThan(basePanY, 0.0)

        let childRect = try XCTUnwrap(parseRect(baseRects["0.0"]))
        let childBox = try XCTUnwrap(baseBoxes["0.0"] as? [String: Any])
        let boxX = (childBox["x"] as? NSNumber)?.doubleValue ?? 0
        let boxY = (childBox["y"] as? NSNumber)?.doubleValue ?? 0
        let boxW = (childBox["w"] as? NSNumber)?.doubleValue ?? 0
        let boxH = (childBox["h"] as? NSNumber)?.doubleValue ?? 0
        let winMinX = (baseWin["x"] as? NSNumber)?.doubleValue ?? 0
        let winMinY = (baseWin["y"] as? NSNumber)?.doubleValue ?? 0
        let winH = (baseWin["h"] as? NSNumber)?.doubleValue ?? 0
        let expectedX = Int((winMinX + basePanX + boxX * baseZoom).rounded())
        XCTAssertEqual(childRect.x, expectedX, accuracy: 1)
        XCTAssertEqual(childRect.w, Int((boxW * baseZoom).rounded()), accuracy: 1)
        XCTAssertEqual(childRect.h, Int((boxH * baseZoom).rounded()), accuracy: 1)
        if let primaryMaxY = (baseAudit["primaryScreenMaxY"] as? NSNumber)?.doubleValue {
            let winTopInTopLeftScreen = primaryMaxY - (winMinY + winH)
            let expectedY = Int((winTopInTopLeftScreen + basePanY + boxY * baseZoom).rounded())
            XCTAssertEqual(childRect.y, expectedY, accuracy: 1)
        }
        XCTAssertEqual(
            baseAudit["scriptOutput"] as? String,
            "\(childRect.x),\(childRect.y),\(childRect.w),\(childRect.h)",
            "Real Lobster ts.get_screen_rect() must match live MetalCanvasView screen rect identically"
        )

        // 1E. Live MetalCanvasView with scaled presentation zoom: scales (w, h) by zoom
        let liveScaled = try session.command("testScreenRectLiveCanvas", args: [
            "windowX": 140,
            "windowY": 160,
            "windowWidth": 900,
            "windowHeight": 600,
            "centered": true,
            "scaled": true,
            "paths": [[0, 0]]
        ])
        let scaledAudit = try XCTUnwrap(liveScaled["screenRectLiveAudit"] as? [String: Any])
        let scaledCam = try XCTUnwrap(scaledAudit["camera"] as? [String: Any])
        let liveScaleZoom = (scaledCam["zoom"] as? NSNumber)?.doubleValue ?? 1.0
        XCTAssertGreaterThan(liveScaleZoom, 1.5, "Scaled live canvas should zoom in on small sheet")
        let scaledChildRect = try XCTUnwrap(parseRect((scaledAudit["rects"] as? [String: Any])?["0.0"]))
        XCTAssertEqual(scaledChildRect.w, Int((boxW * liveScaleZoom).rounded()), accuracy: 1)
        XCTAssertEqual(scaledChildRect.h, Int((boxH * liveScaleZoom).rounded()), accuracy: 1)

        // 1F. Live MetalCanvasView with scrolled viewport on a large sheet shifts (x, y) cleanly
        _ = try session.command("newDocument", args: ["cols": 8, "rows": 40])
        for row in 0..<40 {
            _ = try session.command("setCellText", args: ["path": [row * 8], "text": "WideRowContent-Item-\(row)-LongEnoughToScrollHorizontally"])
            _ = try session.command("setCellText", args: ["path": [row * 8 + 7], "text": "FarRightColumn-\(row)-WideLabel"])
        }
        let unscrolledLive = try session.command("testScreenRectLiveCanvas", args: [
            "windowX": 100,
            "windowY": 100,
            "windowWidth": 500,
            "windowHeight": 300,
            "centered": false,
            "scaled": false,
            "scrollX": 0,
            "scrollY": 0,
            "paths": [[0]]
        ])
        let scrolledLive = try session.command("testScreenRectLiveCanvas", args: [
            "windowX": 100,
            "windowY": 100,
            "windowWidth": 500,
            "windowHeight": 300,
            "centered": false,
            "scaled": false,
            "scrollX": 50,
            "scrollY": 80,
            "paths": [[0]]
        ])
        let unscrolledAudit = try XCTUnwrap(unscrolledLive["screenRectLiveAudit"] as? [String: Any])
        let scrolledAudit = try XCTUnwrap(scrolledLive["screenRectLiveAudit"] as? [String: Any])
        let r0 = try XCTUnwrap(parseRect((unscrolledAudit["rects"] as? [String: Any])?["0"]))
        let r1 = try XCTUnwrap(parseRect((scrolledAudit["rects"] as? [String: Any])?["0"]))
        let pan0 = try XCTUnwrap(unscrolledAudit["camera"] as? [String: Any])
        let pan1 = try XCTUnwrap(scrolledAudit["camera"] as? [String: Any])
        let dxPan = ((pan1["panX"] as? NSNumber)?.doubleValue ?? 0) - ((pan0["panX"] as? NSNumber)?.doubleValue ?? 0)
        let dyPan = ((pan1["panY"] as? NSNumber)?.doubleValue ?? 0) - ((pan0["panY"] as? NSNumber)?.doubleValue ?? 0)
        XCTAssertLessThan(dxPan, -10.0, "Horizontal scroll must shift camera panX left")
        XCTAssertLessThan(dyPan, -10.0, "Vertical scroll must shift camera panY up")
        XCTAssertEqual(r1.x - r0.x, Int(dxPan.rounded()), accuracy: 1)
        XCTAssertEqual(r1.y - r0.y, Int(dyPan.rounded()), accuracy: 1)
        XCTAssertEqual(r1.w, r0.w)
        XCTAssertEqual(r1.h, r0.h)
    }

    // MARK: - 2. Lobster Span Styles, Colors, Links, UTF-8 Offsets, Masking & Unlink

    func testLobsterSpanStyleColorLinkUTF8OffsetsMaskingBoundsAndUnlinkE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave33-Spans-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("newDocument", args: ["cols": 2, "rows": 2])

        // 2A. Real Lobster script with ASCII (1B) + CJK (3B each) + Emoji (4B) UTF-8 byte offsets:
        // "Hi你好🦊世界!"
        //  Hi = bytes 0..2 (scalars 0..2)
        //  你 = bytes 2..5 (scalar 2)
        //  好 = bytes 5..8 (scalar 3)
        //  🦊 = bytes 8..12 (scalar 4)
        //  世 = bytes 12..15 (scalar 5)
        //  界 = bytes 15..18 (scalar 6)
        //  !  = bytes 18..19 (scalar 7)
        let lobsterEval = try session.evalLobster(code: """
        ts.goto_path([0])
        ts.set_text("Hi你好🦊世界!")
        ts.set_style_bits(2) // base italic
        ts.set_text_color(float4 { 0.0, 0.0, 1.0, 1.0 }) // base blue

        // Set bold+underline (1|8 = 9) on "你好🦊" (bytes 2..12, size 10)
        ts.set_span_style_bits(2, 10, 9)
        // Coalesce adjacent "世界" (bytes 12..18, size 6) with identical style 9
        ts.set_span_style_bits(12, 6, 9)
        // Set red foreground on "🦊" (bytes 8..12, size 4)
        ts.set_span_text_color(8, 4, float4 { 1.0, 0.0, 0.0, 1.0 })

        // External link on "你好" (bytes 2..8) and internal link on "🦊" (bytes 8..12)
        ts.set_link(2, 6, "https://example.org/docs", false)
        ts.set_link(8, 4, "TargetNode", true)

        let s0 = ts.get_span_style_bits(0)
        let s2 = ts.get_span_style_bits(2)
        let s8 = ts.get_span_style_bits(8)
        let s15 = ts.get_span_style_bits(15)
        let s18 = ts.get_span_style_bits(18)

        let c0 = ts.get_span_text_color(0)
        let c8 = ts.get_span_text_color(8)

        let t0, i0 = ts.get_link(0)
        let t2, i2 = ts.get_link(2)
        let t8, i8 = ts.get_link(8)

        // Empty target unlinks "你" (bytes 2..5) while preserving "好" (bytes 5..8)
        ts.set_link(2, 3, "", false)
        let u2, ui2 = ts.get_link(2)
        let u5, ui5 = ts.get_link(5)

        ts.agent_result(
            string(s0) + "," + string(s2) + "," + string(s8) + "," + string(s15) + "," + string(s18) + "|" +
            string(c0.x > 0.5) + "," + string(c0.z > 0.5) + "," + string(c8.x > 0.5) + "," + string(c8.z > 0.5) + "|" +
            t0 + ":" + string(i0) + "|" +
            t2 + ":" + string(i2) + "|" +
            t8 + ":" + string(i8) + "|" +
            u2 + ":" + string(ui2) + "|" +
            u5 + ":" + string(ui5)
        )
        """)
        XCTAssertTrue(lobsterEval.ok, lobsterEval.error)
        XCTAssertEqual(
            lobsterEval.result,
            "2,9,9,9,2|false,true,true,false|:false|https://example.org/docs:false|TargetNode:true|:false|https://example.org/docs:false"
        )

        // Inspect runs & links structure after Lobster mutations
        let stateAfterLobster = try session.command("inspect", args: ["path": [0]])
        let linksAfterLobster = try XCTUnwrap(stateAfterLobster["cellLinks"] as? [[String: Any]])
        XCTAssertEqual(linksAfterLobster.count, 2, "Expected remaining link on '好' (scalar 3) and internal link on '🦊' (scalar 4)")
        XCTAssertEqual(linksAfterLobster[0]["start"] as? Int, 3)
        XCTAssertEqual(linksAfterLobster[0]["length"] as? Int, 1)
        XCTAssertEqual(linksAfterLobster[0]["target"] as? String, "https://example.org/docs")
        XCTAssertEqual(linksAfterLobster[0]["internal"] as? Bool, false)
        XCTAssertEqual(linksAfterLobster[1]["start"] as? Int, 4)
        XCTAssertEqual(linksAfterLobster[1]["length"] as? Int, 1)
        XCTAssertEqual(linksAfterLobster[1]["target"] as? String, "TargetNode")
        XCTAssertEqual(linksAfterLobster[1]["internal"] as? Bool, true)

        // 2B. Direct RPC parity: & 0x1F style masking, 24-bit color masking, c.edited bumps,
        //     normalization/coalescing, and safe negative/out-of-bounds/overflow handling.
        _ = try session.command("setCellText", args: ["path": [1], "text": "A中🦊Z"])
        // UTF-8 bytes: 'A' = 0..1, '中' = 1..4, '🦊' = 4..8, 'Z' = 8..9 (total 9 bytes, 4 scalars)

        let beforeStyleEdit = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetSpanStyle",
            "rpcArgs": [0]
        ])
        let editedBefore = (beforeStyleEdit["edited"] as? NSNumber)?.int64Value ?? 0
        Thread.sleep(forTimeInterval: 0.01)

        // Mask stylebits `0xFF` -> `0x1F` (31) on "中" (bytes 1..4)
        let setStyleHighBits = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetSpanStyle",
            "rpcArgs": [1, 3, 0xFF]
        ])
        XCTAssertEqual(setStyleHighBits["validRuns"] as? Bool, true)
        XCTAssertGreaterThan((setStyleHighBits["edited"] as? NSNumber)?.int64Value ?? 0, editedBefore, "SetSpanStyle must update c.edited")
        let readStyleMid = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetSpanStyle",
            "rpcArgs": [1]
        ])
        XCTAssertEqual((readStyleMid["rpcResult"] as? NSNumber)?.intValue, 0x1F, "Style bits must be masked to 0x1F")

        // Negative stylebits `-1` -> masked `& 0x1F` == `0x1F` on "🦊" (bytes 4..8) -> coalesces with "中"!
        let setStyleNeg = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetSpanStyle",
            "rpcArgs": [4, 4, -1]
        ])
        XCTAssertEqual(setStyleNeg["validRuns"] as? Bool, true)
        let runsCoalesced = try XCTUnwrap(setStyleNeg["cellRuns"] as? [[String: Any]])
        XCTAssertEqual(runsCoalesced.count, 1, "Adjacent runs with identical masked style 0x1F must coalesce")
        XCTAssertEqual(runsCoalesced[0]["start"] as? Int, 1)
        XCTAssertEqual(runsCoalesced[0]["length"] as? Int, 2)
        XCTAssertEqual(runsCoalesced[0]["style"] as? Int, 0x1F)

        // 24-bit color masking (`0xAB123456` -> `0x123456`) + c.edited bump
        let editedBeforeColor = (setStyleNeg["edited"] as? NSNumber)?.int64Value ?? 0
        Thread.sleep(forTimeInterval: 0.01)
        let setSpanColor = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetSpanTextColor",
            "rpcArgs": [4, 4, 0xAB123456]
        ])
        XCTAssertEqual(setSpanColor["validRuns"] as? Bool, true)
        XCTAssertGreaterThan((setSpanColor["edited"] as? NSNumber)?.int64Value ?? 0, editedBeforeColor, "SetSpanTextColor must update c.edited")
        let readSpanColor = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetSpanTextColor",
            "rpcArgs": [4]
        ])
        XCTAssertEqual((readSpanColor["rpcResult"] as? NSNumber)?.uint32Value, 0x123456, "Span text color must be masked to 24-bit BGR (& 0xffffff)")

        // SetLink & empty-target unlink bump c.edited
        let editedBeforeLink = (setSpanColor["edited"] as? NSNumber)?.int64Value ?? 0
        Thread.sleep(forTimeInterval: 0.01)
        let setLinkRes = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetLink",
            "rpcArgs": [1, 7, "https://treesheets.org", false]
        ])
        XCTAssertEqual(setLinkRes["validLinks"] as? Bool, true)
        XCTAssertGreaterThan((setLinkRes["edited"] as? NSNumber)?.int64Value ?? 0, editedBeforeLink, "SetLink must update c.edited")

        let editedBeforeUnlink = (setLinkRes["edited"] as? NSNumber)?.int64Value ?? 0
        Thread.sleep(forTimeInterval: 0.01)
        let unlinkRes = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetLink",
            "rpcArgs": [1, 7, "", false]
        ])
        XCTAssertEqual(unlinkRes["validLinks"] as? Bool, true)
        XCTAssertEqual((unlinkRes["cellLinks"] as? [[String: Any]])?.count, 0, "Empty target must unlink cleanly")
        XCTAssertGreaterThan((unlinkRes["edited"] as? NSNumber)?.int64Value ?? 0, editedBeforeUnlink, "Unlinking via SetLink must update c.edited")

        // Out-of-bounds, negative, and overflow inputs must never crash and must fall back cleanly!
        let negGetStyle = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetSpanStyle",
            "rpcArgs": [-5]
        ])
        XCTAssertEqual((negGetStyle["rpcResult"] as? NSNumber)?.intValue, 0, "Negative pos must fall back to cell base style")

        let oobGetColor = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetSpanTextColor",
            "rpcArgs": [999]
        ])
        XCTAssertEqual((oobGetColor["rpcResult"] as? NSNumber)?.uint32Value, 0, "Out-of-bounds pos must fall back to cell text color")

        let oobGetLink = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "GetLink",
            "rpcArgs": [-1]
        ])
        let oobLinkArr = try XCTUnwrap(oobGetLink["rpcResult"] as? [Any])
        XCTAssertEqual(oobLinkArr.first as? String, "")
        XCTAssertEqual(oobLinkArr.last as? Bool, false)

        let overflowSet = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetSpanStyle",
            "rpcArgs": [Int.max - 2, 100, 1]
        ])
        XCTAssertEqual(overflowSet["validRuns"] as? Bool, true)

        let negSizeSet = try session.command("testLobsterSpanRPC", args: [
            "path": [1],
            "method": "SetSpanStyle",
            "rpcArgs": [1, -10, 4]
        ])
        XCTAssertEqual(negSizeSet["validRuns"] as? Bool, true)
    }

    // MARK: - 3. macOS BypassMacMenuForFunctionKeys Routing & Guards

    func testBypassMacMenuForFunctionKeysRoutingAndGuardsE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Wave33-BypassFnKeys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: tempDir)
        defer { session.stop() }

        _ = try session.command("newDocument", args: ["cols": 3, "rows": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Alpha"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "Beta"])

        let res = try session.command("testBypassMacMenuForFunctionKeys")
        let audit = try XCTUnwrap(res["bypassAudit"] as? [String: Any])

        // Unmodified navigation & function keys bypass NSMenu flash and route directly to MetalCanvasView
        XCTAssertEqual(audit["arrowRightShouldBypass"] as? Bool, true)
        XCTAssertEqual(audit["arrowRightDisposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["arrowRightReturnedNil"] as? Bool, true)
        XCTAssertEqual(audit["afterFirstArrowThinW"] as? Int, 0, "First ArrowRight moves to thin border between [0] and [1]")
        XCTAssertEqual(audit["arrowRight2Disposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["afterArrowRightPath"] as? [Int], [1], "Second ArrowRight must move selection to [1]")

        XCTAssertEqual(audit["homeDisposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["endDisposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["pgUpDisposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["pgDnDisposition"] as? String, "bypassedMacMenuToCanvas")

        XCTAssertEqual(audit["f2Disposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["f2EnteredEdit"] as? Bool, true, "F2 must enter inline editing on MetalCanvasView")

        XCTAssertEqual(audit["f4Disposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["f5Disposition"] as? String, "bypassedMacMenuToCanvas")
        let delegated = (audit["delegatedCommands"] as? [String]) ?? []
        XCTAssertTrue(delegated.contains("BROWSEF"), "F4 must dispatch BROWSEF via canvas delegate")
        XCTAssertTrue(delegated.contains("BROWSE"), "F5 must dispatch BROWSE via canvas delegate")

        XCTAssertEqual(audit["f9Disposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["f9WrappedHasGrid"] as? Bool, true, "F9 must wrap cell in a new subgrid")

        XCTAssertEqual(audit["f10Disposition"] as? String, "bypassedMacMenuToCanvas")
        XCTAssertEqual(audit["f10Folded"] as? Bool, true, "F10 must fold subgrid")

        // Command shortcuts (⌘B, ⌘F12) MUST pass to AppKit NSMenu cleanly
        XCTAssertEqual(audit["cmdBShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["cmdBDisposition"] as? String, "passToAppKit")
        XCTAssertEqual(audit["cmdBReturnedNonNil"] as? Bool, true)
        XCTAssertEqual(audit["cmdF12ShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["cmdF12Disposition"] as? String, "passToAppKit")
        XCTAssertEqual(audit["cmdF12ReturnedNonNil"] as? Bool, true)

        // Custom user shortcut override (`settings.shortcuts["BOLD"] = "F9"`) wins over bypass
        XCTAssertEqual(audit["customF9ShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["customF9Disposition"] as? String, "custom:BOLD")
        XCTAssertEqual(audit["customF9Style"] as? Int, 1, "Custom F9 -> BOLD must apply bold style")
        XCTAssertEqual(audit["customF9Wrapped"] as? Bool, false, "Custom F9 -> BOLD must not fall through to default WRAP")

        // Modal dialog, Print Preview, and native NSTextView firstResponder all disable bypass
        XCTAssertEqual(audit["modalShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["modalDisposition"] as? String, "passToAppKit")
        XCTAssertEqual(audit["previewShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["textFieldShouldBypass"] as? Bool, false)
        XCTAssertEqual(audit["textFieldDisposition"] as? String, "passToAppKit")
    }

    // MARK: - 4. Single-Instance Unix Socket IPC Forwarding, Stale Recovery & Exit Cleanup

    private func createStaleUnixSocket(at path: String) throws {
        _ = Darwin.unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        let cap = MemoryLayout.size(ofValue: addr.sun_path)
        XCTAssertLessThanOrEqual(bytes.count, cap, "Test socket path must fit inside sockaddr_un.sun_path")
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: cap) { dst in
                for (i, b) in bytes.enumerated() {
                    dst[i] = b
                }
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                Darwin.bind(fd, saPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0, "Failed to bind stale socket at \(path) (errno \(errno))")
        // Close without unlinking to leave a real stale socket behind (simulating SIGKILL crash)
        Darwin.close(fd)
    }

    private func runForwardingLaunch(
        appURL: URL,
        userDataDir: URL,
        extraArgs: [String] = []
    ) throws -> Int32 {
        let proc = Process()
        proc.executableURL = appURL
        proc.arguments = [
            "--headless",
            "--single-instance-ipc",
            "--user-data-dir=\(userDataDir.path)"
        ] + extraArgs
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()

        let deadline = Date().addingTimeInterval(8.0)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            proc.terminate()
            XCTFail("Secondary forwarding instance did not exit after forwarding to primary instance")
            return -1
        }
        return proc.terminationStatus
    }

    func testSingleInstanceUnixSocketIPCForwardingToggleOpenStaleRecoveryAndCleanupE2E() throws {
        // Use short `/tmp/ts-w33-ipc-XXXXXXXX` path so `<userDataDir>/treesheets-ipc.sock` fits easily in 104B sun_path
        let shortID = String(UUID().uuidString.prefix(8))
        let ipcUserDataDir = URL(fileURLWithPath: "/tmp/ts-w33-ipc-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: ipcUserDataDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: ipcUserDataDir) }

        let socketPath = ipcUserDataDir.appendingPathComponent("treesheets-ipc.sock").path
        let appURL = try builtAppBinaryURL()

        // 4A. Seed a stale socket left behind by a crashed prior process
        try createStaleUnixSocket(at: socketPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))

        // 4B. Launch primary non-isolated instance with `--single-instance-ipc`: must recover stale socket & listen
        let primary = try launchHeadlessSession(
            userDataDir: ipcUserDataDir,
            extraArgs: ["--single-instance-ipc"],
            isolated: false
        )
        defer { primary.stop() }

        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath), "Primary instance must bind treesheets-ipc.sock")

        let initialState = try primary.command("inspect")
        XCTAssertEqual(initialState["windowMinimized"] as? Bool, false)

        // 4C. Secondary launch with no files forwards `"*"` -> primary toggles window visibility (minimizes)
        let toggle1Status = try runForwardingLaunch(appURL: appURL, userDataDir: ipcUserDataDir)
        XCTAssertEqual(toggle1Status, 0, "Secondary forwarding launch must exit 0 cleanly")

        let toggle1Deadline = Date().addingTimeInterval(5.0)
        var minimizedAfterFirstToggle = false
        while Date() < toggle1Deadline {
            let st = try primary.command("inspect")
            if (st["windowMinimized"] as? Bool) == true {
                minimizedAfterFirstToggle = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(minimizedAfterFirstToggle, "Receiving '*' over IPC must toggle primary window to minimized")

        // 4D. Second `"*"` launch toggles visibility back to shown (`windowMinimized == false`)
        let toggle2Status = try runForwardingLaunch(appURL: appURL, userDataDir: ipcUserDataDir)
        XCTAssertEqual(toggle2Status, 0)

        let toggle2Deadline = Date().addingTimeInterval(5.0)
        var restoredAfterSecondToggle = false
        while Date() < toggle2Deadline {
            let st = try primary.command("inspect")
            if (st["windowMinimized"] as? Bool) == false {
                restoredAfterSecondToggle = true
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(restoredAfterSecondToggle, "Second '*' over IPC must toggle primary window back to visible")

        // 4E. Minimize primary, create a real `.cts` file on disk, and forward it from a secondary instance
        _ = try primary.command("windowMinimize")
        let minState = try primary.command("inspect")
        XCTAssertEqual(minState["windowMinimized"] as? Bool, true)

        let forwardedFile = ipcUserDataDir.appendingPathComponent("forwarded-doc.cts")
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid!.cells[0].text = "ForwardedViaIPC"
        sheet.root.grid!.cells[1].text = "Wave33Socket"
        let ctsData = try TreeSheetsCTS.writeCTS(sheet)
        try ctsData.write(to: forwardedFile)

        let openStatus = try runForwardingLaunch(
            appURL: appURL,
            userDataDir: ipcUserDataDir,
            extraArgs: [forwardedFile.path]
        )
        XCTAssertEqual(openStatus, 0, "File-forwarding launch must exit 0 cleanly")

        let openDeadline = Date().addingTimeInterval(5.0)
        var openedForwardedDoc = false
        var finalMinimized = true
        var cell0Text = ""
        while Date() < openDeadline {
            let st = try primary.command("inspect", args: ["path": [0]])
            let curPath = (st["filePath"] as? String) ?? ""
            if URL(fileURLWithPath: curPath).resolvingSymlinksInPath().path
                == forwardedFile.resolvingSymlinksInPath().path {
                openedForwardedDoc = true
                finalMinimized = (st["windowMinimized"] as? Bool) ?? true
                cell0Text = (st["cellText"] as? String) ?? ""
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertTrue(openedForwardedDoc, "Primary instance must open forwarded .cts file via handleExternalOpenURLs")
        XCTAssertFalse(finalMinimized, "Opening forwarded file must deminiaturize / bring primary window to front")
        XCTAssertEqual(cell0Text, "ForwardedViaIPC")

        // 4F. Isolated (`--isolated`) launch must NOT forward and must NOT interfere with primary socket!
        let isolatedSession = try launchHeadlessSession(
            userDataDir: ipcUserDataDir,
            extraArgs: ["--single-instance-ipc"],
            isolated: true
        )
        let isoPing = try isolatedSession.request(cmd: "ping")
        XCTAssertEqual(isoPing["result"] as? String, "pong")
        isolatedSession.stop()
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath), "Isolated instance must not remove primary IPC socket")

        // 4G. Clean exit via `requestQuit(terminate: true)` triggers `applicationWillTerminate` and cleans up socket!
        _ = try primary.command("requestQuit", args: ["responses": ["discard"], "terminate": true])
        let exitDeadline = Date().addingTimeInterval(5.0)
        while primary.process.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertFalse(primary.process.isRunning, "Primary instance must exit cleanly on requestQuit(terminate: true)")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: socketPath),
            "applicationWillTerminate must unlink <userDataDirectory>/treesheets-ipc.sock cleanly"
        )
    }
}
