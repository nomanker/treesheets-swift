import Darwin
import Foundation
import XCTest
@testable import TreeSheetsCore

/// Wave 52 Core & Headless App E2E verification suite covering:
/// 1. Live Metal shader compile validation & hot-fix auto-clearing in `TreeSheetsApp`:
///    - Installing a broken `.metal` drop-in transition plugin -> `RELOADPLUGINS` -> verifying `PluginManager`
///      surfaces the compile error in `pluginDiagnostics` and `pluginShaderErrors`, keeps `spatialGather` default,
///      keeps the plugin registered without crashing even when activated & zoomed -> editing `.metal` on disk to valid MSL ->
///      `PluginDirectoryWatcher` auto-reload clears errors & diagnostics to 0!
/// 2. Spatial Orientation HUD View-History state transitions (including `depth == 0 && canNavigateViewForward`
///    Overview History pill state, `SHOWDEPTHHUD` toggle, headless suppression guard), `en`/`zh_CN`/`zh_TW` localization,
///    and 0 `AttributeGraph` warnings on stderr!
final class Wave52ShaderDiagnosticsAndHUDHistoryE2ETests: XCTestCase {

    // MARK: - Headless App Session Helper (with Stderr Capture for AttributeGraph Audit)

    private final class RunningWorkbenchSession {
        let process: Process
        let stderrPipe: Pipe
        let socketPath: String
        let tokenPath: String
        let token: String
        private var nextRequestID: Int = 1

        init(process: Process, stderrPipe: Pipe, socketPath: String, tokenPath: String, token: String) {
            self.process = process
            self.stderrPipe = stderrPipe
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

        func stopAndReadStderr() -> String {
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
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            try? FileManager.default.removeItem(atPath: socketPath)
            try? FileManager.default.removeItem(atPath: tokenPath)
            return String(data: stderrData, encoding: .utf8) ?? ""
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave52ShaderDiagnosticsAndHUDHistoryE2ETests.self).bundleURL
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

        let stderrPipe = Pipe()
        let proc = Process()
        proc.executableURL = exe
        proc.standardError = stderrPipe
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
                throw NSError(domain: "Wave52Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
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
            throw NSError(domain: "Wave52Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, stderrPipe: stderrPipe, socketPath: sp, tokenPath: tp, token: tok)
    }

    private func writeThreeLevelSheet(to url: URL) throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Overview Root"
        var l1 = try Grid(cols: 2, rows: 1)
        l1.cells[0].text = "Chapter One"
        var l2 = try Grid(cols: 1, rows: 1)
        l2.cells[0].text = "Deep Leaf"
        l1.cells[0].grid = l2
        l1.cells[1].text = "Chapter Two"
        var l2b = try Grid(cols: 1, rows: 1)
        l2b.cells[0].text = "Sibling Leaf"
        l1.cells[1].grid = l2b
        sheet.root.grid?.cells[0].grid = l1
        sheet.root.grid?.cells[1].text = "Appendix"
        sheet.view = []
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    // MARK: - 1. Broken Drop-In `.metal` Shader Diagnostics & Hot-Fix Auto-Clearing E2E

    func testBrokenMetalShaderDiagnosticsAndWatcherHotFixAutoClearE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave52-shader-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sheetURL = tempDir.appendingPathComponent("shader-e2e.cts")
        try writeThreeLevelSheet(to: sheetURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("openFile", args: ["path": sheetURL.path])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        let pluginsDirPath = try XCTUnwrap(initial["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsDirPath, isDirectory: true)

        // Install a broken `.metal` drop-in transition plugin bundle
        let bundleDir = pluginsDir.appendingPathComponent("wave52-broken-metal", isDirectory: true)
        try FileManager.default.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        let manifestURL = bundleDir.appendingPathComponent("manifest.tsplugin.json")
        let shaderURL = bundleDir.appendingPathComponent("broken_wave.metal")
        let manifestJSON = """
        {
          "kind": "transition",
          "id": "wave52BrokenMetal",
          "displayName": "Wave 52 Broken Metal",
          "description": "Intentional MSL syntax error for Wave 52 diagnostics test",
          "duration": 0.30,
          "basePreset": "spatialGather",
          "shaderFile": "broken_wave.metal",
          "fragmentFunction": "ts_wave52_custom_fragment"
        }
        """
        let brokenMSL = """
        fragment float4 ts_wave52_custom_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]]
        ) {
            return nonexistent_metal_symbol_42(in.viewPos)
        }
        """
        try Data(manifestJSON.utf8).write(to: manifestURL, options: .atomic)
        try Data(brokenMSL.utf8).write(to: shaderURL, options: .atomic)

        // Reload plugins and verify diagnostics & shaderErrorsByPluginID surface immediately
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])
        let afterBrokenReload = try session.inspect()

        XCTAssertEqual(
            afterBrokenReload["hierarchyTransitionPluginID"] as? String,
            "smoothCameraZoom",
            "SmoothCameraZoom must remain the #1 default transition plugin"
        )
        let loadedUsers = (afterBrokenReload["loadedUserTransitionPlugins"] as? [String]) ?? []
        XCTAssertTrue(loadedUsers.contains("wave52BrokenMetal"), "Broken shader plugin must remain registered with zero-crash fallback")

        let shaderErrors = (afterBrokenReload["pluginShaderErrors"] as? [String: String]) ?? [:]
        let brokenError = try XCTUnwrap(shaderErrors["wave52BrokenMetal"], "Expected compile error in pluginShaderErrors")
        XCTAssertFalse(brokenError.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        let diagnostics = (afterBrokenReload["pluginDiagnostics"] as? [String]) ?? []
        XCTAssertTrue(
            diagnostics.contains { $0.contains("wave52-broken-metal/broken_wave.metal") && $0.contains("Metal shader compile error") },
            "Expected Metal shader compile diagnostic in pluginDiagnostics, got: \(diagnostics)"
        )

        // Open Manage Plugins sheet and verify dialog exposes shaderError + diagnostics + localized badge
        _ = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let dialogState = try session.inspect()
        let activeDialog = try XCTUnwrap(dialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(activeDialog["kind"] as? String, "pluginManager")
        let dialogShaderErrors = (activeDialog["pluginShaderErrors"] as? [String: String]) ?? [:]
        XCTAssertEqual(dialogShaderErrors["wave52BrokenMetal"], brokenError)
        let dialogPlugins = (activeDialog["transitionPlugins"] as? [[String: Any]]) ?? []
        let brokenDialogEntry = dialogPlugins.first { ($0["id"] as? String) == "wave52BrokenMetal" }
        XCTAssertEqual(brokenDialogEntry?["shaderError"] as? String, brokenError)
        _ = try session.command("dismissDialog")

        // Activate broken plugin & perform zoom in/out -> app must stay alive with zero crash!
        _ = try session.command("runCommand", args: ["id": "transition:wave52BrokenMetal"])
        _ = try session.command("runCommand", args: ["id": "ZOOMIN"])
        let zoomedState = try session.inspect()
        XCTAssertEqual(zoomedState["view"] as? [Int], [0])
        _ = try session.command("runCommand", args: ["id": "ZOOMOUT"])
        _ = try session.command("runCommand", args: ["id": "transition:spatialGather"])

        // Start PluginDirectoryWatcher, fix `.metal` on disk, and verify live hot-fix auto-clears diagnostics!
        _ = try session.command("startPluginWatcher", args: ["debounceMs": 40])
        let beforeReloadCount = (try session.inspect()["pluginWatcherReloadCount"] as? Int) ?? 0

        let fixedMSL = """
        fragment float4 ts_wave52_custom_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            float e = clamp(u.timing.y, 0.0, 1.0);
            return float4(mix(outLayer.rgb, inLayer.rgb, e), 1.0);
        }
        """
        try Data(fixedMSL.utf8).write(to: shaderURL, options: .atomic)

        // Wait for PluginDirectoryWatcher to detect the edit and auto-reload (also trigger deterministic scan if needed)
        let deadline = Date().addingTimeInterval(3.0)
        var fixedInspect: [String: Any] = [:]
        while Date() < deadline {
            fixedInspect = try session.inspect()
            let count = (fixedInspect["pluginWatcherReloadCount"] as? Int) ?? 0
            let errs = (fixedInspect["pluginShaderErrors"] as? [String: String]) ?? [:]
            if count > beforeReloadCount && errs.isEmpty {
                break
            }
            Thread.sleep(forTimeInterval: 0.06)
        }
        if ((fixedInspect["pluginWatcherReloadCount"] as? Int) ?? 0) == beforeReloadCount {
            _ = try session.command("triggerPluginWatcherScan")
            Thread.sleep(forTimeInterval: 0.1)
            fixedInspect = try session.inspect()
        }

        let clearedShaderErrors = (fixedInspect["pluginShaderErrors"] as? [String: String]) ?? ["unexpected": "missing"]
        let clearedDiagnostics = (fixedInspect["pluginDiagnostics"] as? [String]) ?? ["unexpected"]
        XCTAssertTrue(clearedShaderErrors.isEmpty, "Hot-fixing .metal must auto-clear pluginShaderErrors, got: \(clearedShaderErrors)")
        XCTAssertTrue(clearedDiagnostics.isEmpty, "Hot-fixing .metal must auto-clear pluginDiagnostics, got: \(clearedDiagnostics)")
        XCTAssertEqual(fixedInspect["hierarchyTransitionPluginID"] as? String, "spatialGather")

        _ = try session.command("stopPluginWatcher")
        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph"),
            "Expected 0 AttributeGraph warnings on stderr, got:\n\(capturedStderr)"
        )
    }

    // MARK: - 2. View-History HUD States (Including Overview Forward Pill), Localization & 0 AttributeGraph Warnings E2E

    func testViewHistoryHUDStatesLocalizationAndZeroAttributeGraphWarningsE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave52-hud-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sheetURL = tempDir.appendingPathComponent("hud-history-e2e.cts")
        try writeThreeLevelSheet(to: sheetURL)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("openFile", args: ["path": sheetURL.path])

        // Initial L0 Overview with empty view history: no depth pill, no overview forward pill, headless suppressed
        let s0 = try session.inspect()
        XCTAssertEqual(s0["view"] as? [Int], [])
        XCTAssertEqual(s0["showSpatialDepthHUD"] as? Bool, true)
        XCTAssertEqual(s0["hudHeadlessSuppressed"] as? Bool, true)
        XCTAssertEqual(s0["hudShowsZoomedDepthPill"] as? Bool, false)
        XCTAssertEqual(s0["hudShowsOverviewHistoryPill"] as? Bool, false)
        XCTAssertEqual(s0["hudShowsViewHistoryControls"] as? Bool, false)

        // Zoom into L1 [0] -> zoomed pill visible with Back active, Forward disabled
        _ = try session.command("runCommand", args: ["id": "ZOOMIN"])
        let s1 = try session.inspect()
        XCTAssertEqual(s1["view"] as? [Int], [0])
        XCTAssertEqual(s1["canNavigateViewBack"] as? Bool, true)
        XCTAssertEqual(s1["canNavigateViewForward"] as? Bool, false)
        XCTAssertEqual(s1["hudShowsZoomedDepthPill"] as? Bool, true)
        XCTAssertEqual(s1["hudShowsOverviewHistoryPill"] as? Bool, false)
        XCTAssertEqual(s1["hudShowsViewHistoryControls"] as? Bool, true)

        // Select Chapter One ([0, 0]) inside L1 [0] and zoom deeper to L2 [0, 0] -> viewHistoryBackCount == 2
        _ = try session.command("selectCell", args: ["path": [0, 0]])
        _ = try session.command("runCommand", args: ["id": "ZOOMIN"])
        let s2 = try session.inspect()
        XCTAssertEqual(s2["view"] as? [Int], [0, 0])
        XCTAssertEqual(s2["viewHistoryBackCount"] as? Int, 2)
        XCTAssertEqual(s2["canNavigateViewForward"] as? Bool, false)

        // VIEWBACK -> L1 [0] -> both Back and Forward active in zoomed depth pill
        _ = try session.command("runCommand", args: ["id": "VIEWBACK"])
        let sBack1 = try session.inspect()
        XCTAssertEqual(sBack1["view"] as? [Int], [0])
        XCTAssertEqual(sBack1["canNavigateViewBack"] as? Bool, true)
        XCTAssertEqual(sBack1["canNavigateViewForward"] as? Bool, true)
        XCTAssertEqual(sBack1["hudShowsZoomedDepthPill"] as? Bool, true)
        XCTAssertEqual(sBack1["hudShowsOverviewHistoryPill"] as? Bool, false)
        XCTAssertEqual(sBack1["hudShowsViewHistoryControls"] as? Bool, true)

        // VIEWBACK -> L0 [] (Overview) with canNavigateViewForward == true -> Overview History pill active!
        _ = try session.command("runCommand", args: ["id": "VIEWBACK"])
        let sOverviewFwd = try session.inspect()
        XCTAssertEqual(sOverviewFwd["view"] as? [Int], [])
        XCTAssertEqual(sOverviewFwd["canNavigateViewBack"] as? Bool, false)
        XCTAssertEqual(sOverviewFwd["canNavigateViewForward"] as? Bool, true)
        XCTAssertEqual(sOverviewFwd["viewHistoryForwardCount"] as? Int, 2)
        XCTAssertEqual(sOverviewFwd["hudShowsZoomedDepthPill"] as? Bool, false)
        XCTAssertEqual(
            sOverviewFwd["hudShowsOverviewHistoryPill"] as? Bool,
            true,
            "At depth == 0 with canNavigateViewForward == true, Overview History pill must activate"
        )
        XCTAssertEqual(sOverviewFwd["hudShowsViewHistoryControls"] as? Bool, true)

        // Toggling SHOWDEPTHHUD hides Overview History pill cleanly
        _ = try session.command("runCommand", args: ["id": "SHOWDEPTHHUD"])
        let sHudOff = try session.inspect()
        XCTAssertEqual(sHudOff["showSpatialDepthHUD"] as? Bool, false)
        XCTAssertEqual(sHudOff["hudShowsOverviewHistoryPill"] as? Bool, false)
        XCTAssertEqual(sHudOff["hudShowsViewHistoryControls"] as? Bool, false)
        _ = try session.command("runCommand", args: ["id": "SHOWDEPTHHUD"])

        // VIEWFORWARD from Overview -> jumps straight back into [0]
        _ = try session.command("runCommand", args: ["id": "VIEWFORWARD"])
        let sFwd1 = try session.inspect()
        XCTAssertEqual(sFwd1["view"] as? [Int], [0])
        XCTAssertEqual(sFwd1["hudShowsOverviewHistoryPill"] as? Bool, false)
        XCTAssertEqual(sFwd1["hudShowsZoomedDepthPill"] as? Bool, true)

        // Verify en / zh_CN / zh_TW localization of all Wave 52 HUD & shader diagnostic strings
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let enLabels = try XCTUnwrap((try session.inspect())["hudHistoryLabels"] as? [String: String])
        XCTAssertEqual(enLabels["viewHistory"], "View History")
        XCTAssertEqual(enLabels["backTitle"], "Back in View History")
        XCTAssertEqual(enLabels["forwardTitle"], "Forward in View History")
        XCTAssertEqual(enLabels["backHint"], "Return to the previous view in navigation history")
        XCTAssertEqual(enLabels["forwardHint"], "Advance to the next view in navigation history")
        XCTAssertEqual(enLabels["unavailable"], "Unavailable")
        XCTAssertEqual(enLabels["shaderError"], "Shader Error")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let zhCNLabels = try XCTUnwrap((try session.inspect())["hudHistoryLabels"] as? [String: String])
        XCTAssertEqual(zhCNLabels["viewHistory"], "视图历史")
        XCTAssertEqual(zhCNLabels["backTitle"], "返回视图历史")
        XCTAssertEqual(zhCNLabels["forwardTitle"], "前进视图历史")
        XCTAssertEqual(zhCNLabels["backHint"], "返回导航历史中的上一个视图")
        XCTAssertEqual(zhCNLabels["forwardHint"], "前进到导航历史中的下一个视图")
        XCTAssertEqual(zhCNLabels["unavailable"], "不可用")
        XCTAssertEqual(zhCNLabels["shaderError"], "着色器错误")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let zhTWLabels = try XCTUnwrap((try session.inspect())["hudHistoryLabels"] as? [String: String])
        XCTAssertEqual(zhTWLabels["viewHistory"], "檢視歷史")
        XCTAssertEqual(zhTWLabels["backTitle"], "返回檢視歷史")
        XCTAssertEqual(zhTWLabels["forwardTitle"], "前進檢視歷史")
        XCTAssertEqual(zhTWLabels["backHint"], "返回導覽歷史中的上一個檢視")
        XCTAssertEqual(zhTWLabels["forwardHint"], "前進到導覽歷史中的下一個檢視")
        XCTAssertEqual(zhTWLabels["unavailable"], "不可用")
        XCTAssertEqual(zhTWLabels["shaderError"], "著色器錯誤")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph"),
            "Expected 0 AttributeGraph warnings on stderr, got:\n\(capturedStderr)"
        )
    }
}
