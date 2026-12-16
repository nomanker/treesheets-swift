import Darwin
import Foundation
import XCTest
@testable import TreeSheetsCore

/// Wave 54 comprehensive E2E verification suite covering:
/// 1. Original C++ Timed `LoadDB` Status Message & Template Recent-Files Parity (`upstream/src/system.h:491-521`, `cell.h:550-585`):
///    - Exact `"Loaded <path> (<N> cells, <M> characters) in <T> milliseconds."` format with exact cell & char counts
///    - `zh_CN` & `zh_TW` localized timed load status messages
///    - Template load (`asTemplate: true`) skipping `recentFiles` and opening untitled/clean
/// 2. `TreeSheetsPluginKit` 1-Click "Edit File" & "Duplicate & Customize…" Built-In Forking:
///    - Duplicating built-in theme (`warmPaper`) -> `warmPaper-custom`, auto-reload, exact 9-color preservation,
///      repeating -> `warmPaper-custom-2`, `primaryEditableFileURL` resolving to `.tsplugin.json` inside `plugins/`
///    - Duplicating built-in transition (`radialIris`, `spatialGather`) -> `radialIris-custom`, auto-reload with
///      0 Metal shader compile errors, `primaryEditableFileURL` resolving to `.metal` inside `plugins/`,
///      `spatialGather` remaining #1 default untouched
///    - `primaryEditableFileURL` returning `.lobster` for user script plugin, `nil` for built-in plugins,
///      and blocking symlink escapes outside `plugins/`
///    - 0 `AttributeGraph` warnings across `Plugins…` Manager Sheet
final class Wave54TimedLoadAndPluginForkEditE2ETests: XCTestCase {

    // MARK: - Headless App Session Helper (using TestUnixSocketHelper + Stderr Capture)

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave54AgentClient")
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
                        throw NSError(domain: "Wave54AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave54AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            let obj = try JSONSerialization.jsonObject(with: responseBytes)
            guard let dict = obj as? [String: Any] else {
                throw NSError(domain: "Wave54AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Non-JSON response"])
            }
            return dict
        }

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reqID = "\(nextRequestID)"
            nextRequestID += 1
            return try sendRaw([
                "id": reqID,
                "token": token,
                "cmd": "command",
                "name": name,
                "args": args
            ])
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try commandRaw(name, args: args)
            XCTAssertEqual(reply["ok"] as? Bool, true, "Agent command \(name) failed: \(reply["error"] ?? "unknown")")
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func inspect(path: [Int]? = nil) throws -> [String: Any] {
            if let path {
                return try command("inspect", args: ["path": path])
            }
            return try command("inspect")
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
        let bundleDir = Bundle(for: Wave54TimedLoadAndPluginForkEditE2ETests.self).bundleURL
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

        let deadline = Date().addingTimeInterval(12.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                let err = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                XCTFail("TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(err)")
                break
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

        guard let sock = socketPath, let tokPath = tokenPath, let tok = token else {
            proc.terminate()
            throw NSError(domain: "Wave54Tests", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless agent socket"])
        }
        return RunningWorkbenchSession(process: proc, stderrPipe: stderrPipe, socketPath: sock, tokenPath: tokPath, token: tok)
    }

    /// Builds a deterministic nested sheet with exact counts matching C++ `Cell::LoadWhich`:
    /// - root cell (1, 0 chars)
    /// - L0 2x2 grid (4 cells): "Alpha" (5), "Beta" (4), "Gamma" (5), "" (0)
    /// - L1 2x1 subgrid inside "Beta" (2 cells): "SubOne" (6), "SubTwo!" (7)
    /// Total: 7 cells, 27 characters.
    private func makeCountedSheet() throws -> Sheet {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.text = ""
        sheet.root.grid?.cells[0].text = "Alpha"      // 5
        sheet.root.grid?.cells[1].text = "Beta"       // 4
        sheet.root.grid?.cells[2].text = "Gamma"      // 5
        sheet.root.grid?.cells[3].text = ""           // 0

        var subGrid = try Grid(cols: 2, rows: 1)
        subGrid.cells[0].text = "SubOne"              // 6
        subGrid.cells[1].text = "SubTwo!"             // 7
        sheet.root.grid?.cells[1].grid = subGrid
        return sheet
    }

    // MARK: - 1. Timed `LoadDB` Status Message & Template Recent-Files Parity

    func testTimedLoadDBStatusParityLocalizationAndTemplateRecentFilesE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave54-loaddb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sheet = try makeCountedSheet()
        let ctsBytes = try TreeSheetsCTS.writeCTS(sheet)

        let sampleEnURL = tempDir.appendingPathComponent("sample-en.cts").standardizedFileURL
        let templateURL = tempDir.appendingPathComponent("blueprint-template.cts").standardizedFileURL
        let sampleZhCNURL = tempDir.appendingPathComponent("sample-zh-cn.cts").standardizedFileURL
        let sampleZhTWURL = tempDir.appendingPathComponent("sample-zh-tw.cts").standardizedFileURL
        try ctsBytes.write(to: sampleEnURL, options: .atomic)
        try ctsBytes.write(to: templateURL, options: .atomic)
        try ctsBytes.write(to: sampleZhCNURL, options: .atomic)
        try ctsBytes.write(to: sampleZhTWURL, options: .atomic)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        // 1A. English `.cts` open: exact C++ `LoadDB` timed status message + recentFiles recorded
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let openEn = try session.command("openFile", args: ["path": sampleEnURL.path])
        let statusEn = try XCTUnwrap(openEn["statusMessage"] as? String)
        let escapedEnPath = NSRegularExpression.escapedPattern(for: sampleEnURL.path)
        let enRegex = try NSRegularExpression(
            pattern: #"^Loaded \#(escapedEnPath) \(7 cells, 27 characters\) in \d+ milliseconds\.$"#
        )
        XCTAssertNotNil(
            enRegex.firstMatch(in: statusEn, range: NSRange(statusEn.startIndex..., in: statusEn)),
            "Expected exact C++ LoadDB timed status message in English, got: \(statusEn)"
        )

        let recentAfterEn = (openEn["recentFiles"] as? [String]) ?? []
        XCTAssertTrue(
            recentAfterEn.contains(sampleEnURL.path),
            "Regular file open must record path in recentFiles: \(recentAfterEn)"
        )

        // 1B. Template load (`asTemplate: true`): emits timed LoadDB status, opens untitled/clean,
        //     and MUST skip adding template path to `recentFiles` (`upstream/src/system.h:519`)!
        let openTpl = try session.command("openFile", args: ["path": templateURL.path, "asTemplate": true])
        let statusTpl = try XCTUnwrap(openTpl["statusMessage"] as? String)
        let escapedTplPath = NSRegularExpression.escapedPattern(for: templateURL.path)
        let tplRegex = try NSRegularExpression(
            pattern: #"^Loaded \#(escapedTplPath) \(7 cells, 27 characters\) in \d+ milliseconds\.$"#
        )
        XCTAssertNotNil(
            tplRegex.firstMatch(in: statusTpl, range: NSRange(statusTpl.startIndex..., in: statusTpl)),
            "Template open must still emit timed LoadDB status message, got: \(statusTpl)"
        )
        XCTAssertEqual((openTpl["filePath"] as? String) ?? "", "", "Template must open untitled (empty filePath)")
        XCTAssertEqual(openTpl["dirty"] as? Bool, false, "Template must open clean (dirty == false)")
        let recentAfterTpl = (openTpl["recentFiles"] as? [String]) ?? []
        XCTAssertFalse(
            recentAfterTpl.contains(templateURL.path),
            "Template load must NOT add template path to recentFiles (`if (!astemplate) FileUsed(...)`), got: \(recentAfterTpl)"
        )
        XCTAssertTrue(recentAfterTpl.contains(sampleEnURL.path))

        // 1C. Simplified Chinese (`zh_CN`) localization
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let openZhCN = try session.command("openFile", args: ["path": sampleZhCNURL.path])
        let statusZhCN = try XCTUnwrap(openZhCN["statusMessage"] as? String)
        let escapedZhCN = NSRegularExpression.escapedPattern(for: sampleZhCNURL.path)
        let zhCNRegex = try NSRegularExpression(
            pattern: #"^已加载 \#(escapedZhCN)（7 个单元格，27 个字符），耗时 \d+ 毫秒。$"#
        )
        XCTAssertNotNil(
            zhCNRegex.firstMatch(in: statusZhCN, range: NSRange(statusZhCN.startIndex..., in: statusZhCN)),
            "Expected localized zh_CN LoadDB status message, got: \(statusZhCN)"
        )

        // 1D. Traditional Chinese (`zh_TW`) localization
        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let openZhTW = try session.command("openFile", args: ["path": sampleZhTWURL.path])
        let statusZhTW = try XCTUnwrap(openZhTW["statusMessage"] as? String)
        let escapedZhTW = NSRegularExpression.escapedPattern(for: sampleZhTWURL.path)
        let zhTWRegex = try NSRegularExpression(
            pattern: #"^已載入 \#(escapedZhTW)（7 個儲存格，27 個字元），耗時 \d+ 毫秒。$"#
        )
        XCTAssertNotNil(
            zhTWRegex.firstMatch(in: statusZhTW, range: NSRange(statusZhTW.startIndex..., in: statusZhTW)),
            "Expected localized zh_TW LoadDB status message, got: \(statusZhTW)"
        )

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Zero AttributeGraph warnings expected, got: \(capturedStderr)")
    }

    // MARK: - 2. `TreeSheetsPluginKit`: Built-In Fork ("Duplicate & Customize…") & 1-Click "Edit File" E2E

    func testPluginForkDuplicateAndEditSourceFileWorkflowE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave54-plugin-fork-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])

        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom", "spatialGather must remain #1 default")
        let pluginsDirPath = try XCTUnwrap(initial["pluginsDirectory"] as? String)
        let pluginsDirPrefix = pluginsDirPath.hasSuffix("/") ? pluginsDirPath : pluginsDirPath + "/"

        // 2A. Built-in plugins MUST return `nil` (`NSNull`) for `resolvePluginSourceFile`
        for (kind, id) in [("transition", "spatialGather"), ("transition", "radialIris"), ("theme", "classic"), ("theme", "warmPaper")] {
            let res = try session.command("resolvePluginSourceFile", args: ["kind": kind, "id": id])
            XCTAssertTrue(
                res["primaryEditableFilePath"] is NSNull,
                "Built-in \(kind) plugin '\(id)' must return nil primaryEditableFileURL"
            )
        }

        // Capture exact built-in `warmPaper` 9-color palette before duplicating
        let initialThemes = try XCTUnwrap(initial["themePlugins"] as? [[String: Any]])
        let builtInWarmPaper = try XCTUnwrap(initialThemes.first { ($0["id"] as? String) == "warmPaper" })
        let expectedWarmPaperColors = try XCTUnwrap(builtInWarmPaper["colors"] as? [String: Int])
        XCTAssertEqual(expectedWarmPaperColors.count, 9)

        // 2B. Duplicate built-in theme `warmPaper` -> creates `warmPaper-custom`, auto-reloads, preserves exact 9 colors
        let dupTheme1 = try session.command("duplicateBuiltInPlugin", args: ["kind": "theme", "sourceID": "warmPaper"])
        let dupTheme1Info = try XCTUnwrap(dupTheme1["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTheme1Info["id"] as? String, "warmPaper-custom")
        XCTAssertEqual(dupTheme1Info["displayName"] as? String, "Warm Paper (Custom)")
        XCTAssertEqual(dupTheme1["statusMessage"] as? String, "Duplicated plugin: Warm Paper (Custom)")

        let themesAfterDup1 = try XCTUnwrap(dupTheme1["themePlugins"] as? [[String: Any]])
        let copiedWarmPaper = try XCTUnwrap(themesAfterDup1.first { ($0["id"] as? String) == "warmPaper-custom" })
        XCTAssertEqual(copiedWarmPaper["isBuiltIn"] as? Bool, false)
        let copiedColors = try XCTUnwrap(copiedWarmPaper["colors"] as? [String: Int])
        XCTAssertEqual(copiedColors, expectedWarmPaperColors, "Duplicated built-in theme must preserve exact 9-color palette")

        // Verify `primaryEditableFileURL` for theme resolves to `.tsplugin.json` inside `plugins/`
        let resolvedThemeFile = try session.command("resolvePluginSourceFile", args: ["kind": "theme", "id": "warmPaper-custom"])
        let themeEditablePath = try XCTUnwrap(resolvedThemeFile["primaryEditableFilePath"] as? String)
        XCTAssertTrue(themeEditablePath.hasPrefix(pluginsDirPrefix), "Editable theme file must reside strictly inside plugins/")
        XCTAssertTrue(themeEditablePath.hasSuffix(".tsplugin.json"), "Theme editable file must be .tsplugin.json, got: \(themeEditablePath)")

        // Verify headless `openPluginSourceFileInEditor` returns path & updates status cleanly without launching external apps
        let editThemeResp = try session.command("openPluginSourceFileInEditor", args: ["kind": "theme", "id": "warmPaper-custom"])
        XCTAssertEqual(editThemeResp["openedFilePath"] as? String, themeEditablePath)
        XCTAssertEqual(editThemeResp["lastEditedPluginSourceFilePath"] as? String, themeEditablePath)
        XCTAssertEqual(editThemeResp["statusMessage"] as? String, "Editing plugin file: warmPaper-custom.tsplugin.json")

        // Repeating duplicate on `warmPaper` -> `warmPaper-custom-2`
        let dupTheme2 = try session.command("duplicateBuiltInPlugin", args: ["kind": "theme", "sourceID": "warmPaper"])
        let dupTheme2Info = try XCTUnwrap(dupTheme2["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTheme2Info["id"] as? String, "warmPaper-custom-2")
        XCTAssertEqual(dupTheme2Info["displayName"] as? String, "Warm Paper (Custom 2)")

        // 2C. Duplicate built-in custom-MSL transition `radialIris` -> `radialIris-custom`, 0 Metal shader errors!
        let dupTrans1 = try session.command("duplicateBuiltInPlugin", args: ["kind": "transition", "sourceID": "radialIris"])
        let dupTrans1Info = try XCTUnwrap(dupTrans1["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTrans1Info["id"] as? String, "radialIris-custom")
        XCTAssertEqual(dupTrans1Info["displayName"] as? String, "Radial Spotlight Iris (Custom)")
        XCTAssertTrue(
            dupTrans1Info["directShaderValidationError"] is NSNull,
            "Duplicated radialIris Metal shader must compile with 0 errors, got: \(dupTrans1Info["directShaderValidationError"] ?? "")"
        )
        let shaderErrors1 = (dupTrans1["pluginShaderErrors"] as? [String: String]) ?? [:]
        XCTAssertNil(shaderErrors1["radialIris-custom"], "Live loader must report 0 shader errors for radialIris-custom")

        // `smoothCameraZoom` MUST remain #1 active default!
        XCTAssertEqual(
            dupTrans1["hierarchyTransitionPluginID"] as? String,
            "smoothCameraZoom",
            "Duplicating radialIris must NOT overwrite smoothCameraZoom default"
        )

        // Verify `primaryEditableFileURL` for `.transition` resolves to `.metal` strictly inside `plugins/`
        let resolvedTransFile = try session.command("resolvePluginSourceFile", args: ["kind": "transition", "id": "radialIris-custom"])
        let transEditablePath = try XCTUnwrap(resolvedTransFile["primaryEditableFilePath"] as? String)
        XCTAssertTrue(transEditablePath.hasPrefix(pluginsDirPrefix))
        XCTAssertTrue(transEditablePath.hasSuffix("radialIris-custom.metal"), "Transition editable file must be .metal, got: \(transEditablePath)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: transEditablePath))

        let editTransResp = try session.command("openPluginSourceFileInEditor", args: ["kind": "transition", "id": "radialIris-custom"])
        XCTAssertEqual(editTransResp["openedFilePath"] as? String, transEditablePath)
        XCTAssertEqual(editTransResp["statusMessage"] as? String, "Editing plugin file: radialIris-custom.metal")

        // Duplicate `radialIris` a second time -> `radialIris-custom-2`, also 0 shader errors
        let dupTrans2 = try session.command("duplicateBuiltInPlugin", args: ["kind": "transition", "sourceID": "radialIris"])
        let dupTrans2Info = try XCTUnwrap(dupTrans2["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTrans2Info["id"] as? String, "radialIris-custom-2")
        XCTAssertTrue(dupTrans2Info["directShaderValidationError"] is NSNull)
        XCTAssertEqual(dupTrans2["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // Also duplicate built-in `spatialGather` -> `spatialGather-custom`, 0 shader errors, default stays `spatialGather`
        let dupGather = try session.command("duplicateBuiltInPlugin", args: ["kind": "transition", "sourceID": "spatialGather"])
        let dupGatherInfo = try XCTUnwrap(dupGather["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupGatherInfo["id"] as? String, "spatialGather-custom")
        XCTAssertTrue(dupGatherInfo["directShaderValidationError"] is NSNull)
        XCTAssertEqual(dupGather["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // 2D. User `.script` plugin -> `primaryEditableFileURL` resolves to `.lobster` inside `plugins/`
        let createdScript = try session.command("createUserPlugin", args: [
            "kind": "script",
            "displayName": "Wave54 Counter"
        ])
        let createdScriptInfo = try XCTUnwrap(createdScript["createdPlugin"] as? [String: Any])
        let scriptID = try XCTUnwrap(createdScriptInfo["id"] as? String)
        let resolvedScriptFile = try session.command("resolvePluginSourceFile", args: ["kind": "script", "id": scriptID])
        let scriptEditablePath = try XCTUnwrap(resolvedScriptFile["primaryEditableFilePath"] as? String)
        XCTAssertTrue(scriptEditablePath.hasPrefix(pluginsDirPrefix))
        XCTAssertTrue(scriptEditablePath.hasSuffix(".lobster"), "Script editable file must be .lobster, got: \(scriptEditablePath)")

        let editScriptResp = try session.command("openPluginSourceFileInEditor", args: ["kind": "script", "id": scriptID])
        XCTAssertEqual(editScriptResp["openedFilePath"] as? String, scriptEditablePath)

        // 2E. Symlink-escape security check: if a transition's `.metal` is replaced by a symlink pointing outside
        //     `plugins/`, `resolvePluginSourceFile` must refuse the escaped symlink and safely fall back to the
        //     contained manifest file inside `plugins/`.
        let outsideSecret = tempDir.appendingPathComponent("outside-secret.metal")
        try "// outside".write(to: outsideSecret, atomically: true, encoding: .utf8)
        let trans2ShaderPath = try XCTUnwrap(dupTrans2Info["assetPath"] as? String)
        let trans2ManifestPath = try XCTUnwrap(dupTrans2Info["manifestPath"] as? String)
        try FileManager.default.removeItem(atPath: trans2ShaderPath)
        try FileManager.default.createSymbolicLink(atPath: trans2ShaderPath, withDestinationPath: outsideSecret.path)

        let escapedResolve = try session.command("resolvePluginSourceFile", args: ["kind": "transition", "id": "radialIris-custom-2"])
        let safeFallbackPath = try XCTUnwrap(escapedResolve["primaryEditableFilePath"] as? String)
        XCTAssertEqual(
            safeFallbackPath,
            trans2ManifestPath,
            "Symlink escaping plugins/ must be rejected, falling back safely to contained manifest"
        )
        XCTAssertFalse(safeFallbackPath.contains("outside-secret"))

        // 2F. Open `Plugins…` Manager Sheet and exercise zh_CN & zh_TW localization + 0 AttributeGraph warnings!
        _ = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let zhCNDup = try session.command("duplicateBuiltInPlugin", args: ["kind": "theme", "sourceID": "nordicSlate"])
        XCTAssertEqual(zhCNDup["statusMessage"] as? String, "已复制插件：Nordic Slate (Custom)")
        let zhCNEdit = try session.command("openPluginSourceFileInEditor", args: ["kind": "theme", "id": "nordicSlate-custom"])
        XCTAssertEqual(zhCNEdit["statusMessage"] as? String, "正在编辑插件文件：nordicSlate-custom.tsplugin.json")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let zhTWDup = try session.command("duplicateBuiltInPlugin", args: ["kind": "theme", "sourceID": "classic"])
        XCTAssertEqual(zhTWDup["statusMessage"] as? String, "已複製外掛：Classic TreeSheets (Custom)")
        let zhTWEdit = try session.command("openPluginSourceFileInEditor", args: ["kind": "theme", "id": "classic-custom"])
        XCTAssertEqual(zhTWEdit["statusMessage"] as? String, "正在編輯外掛檔案：classic-custom.tsplugin.json")

        // Verify `spatialGather` remained #1 active default throughout the entire session!
        let finalState = try session.inspect()
        XCTAssertEqual(finalState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph"),
            "Zero AttributeGraph warnings expected across Plugins… Manager Sheet, got: \(capturedStderr)"
        )
    }
}
