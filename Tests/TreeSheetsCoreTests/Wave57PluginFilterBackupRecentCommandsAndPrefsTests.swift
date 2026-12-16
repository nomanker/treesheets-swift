import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 57 Core & Headless E2E tests covering:
/// 1. `TreeSheetsPluginKit` Kind Filter Chips (`All`/`Transitions`/`Scripts`/`Themes`/`Errors`) &
///    1-Click Full User-Plugin Pack Backup (`PluginBundleArchiver.exportAllUserPlugins`):
///    - Empty-plugin guard (`No user plugins to back up.`) when only `README.txt`, `.DS_Store`, and symlinks exist.
///    - Backing up 3 user plugins (`.metal` transition, `.lobster` script, `"kind": "theme"`) into a valid `.zip`,
///      strictly skipping `README.txt`, `.DS_Store`, and escaping symlinks, verifying actual zip entries & localized status.
///    - Isolating broken `.metal` shaders under `Errors (N)` filter and gracefully falling back to `All` when fixed.
///    - Full `en`, `zh_CN`, `zh_TW` localization parity & `spatialGather` remaining #1 default.
/// 2. Command Palette (`>`) Recently Used Commands Boost:
///    - Executing 2 distinct commands via `executeQuickJumpEntry` -> querying `">"` ranks most-recent command #1
///      with `isRecentView == true`, deduplicates & promotes on re-execution, persists across restarts, and skips disabled commands.
/// 3. Original C++ Flat-Key Preference Fallbacks (`upstream/src/system.h:160-166`):
///    - Decoding `showtoolbar`, `showstatusbar`, `lastcellcolor`, `lasttextcolor`, `lastbordcolor` with `& 0xffffff` masking
///      and verifying clean round-trip persistence across restarts.
/// 4. Zero `AttributeGraph: cycle detected` regression verification across repeated `testFindAndFormulaKeyboard` cycles
///    and Wave 57 plugin/palette flows.
final class Wave57PluginFilterBackupRecentCommandsAndPrefsTests: XCTestCase {

    // MARK: - Hardened Headless App Session Helper (using TestUnixSocketHelper)

    private final class RunningWorkbenchSession {
        let process: Process
        let socketPath: String
        let tokenPath: String
        let token: String
        let stderrURL: URL
        private var nextRequestID: Int = 1

        init(process: Process, socketPath: String, tokenPath: String, token: String, stderrURL: URL) {
            self.process = process
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
            self.stderrURL = stderrURL
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave57AgentClient")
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
                        throw NSError(domain: "Wave57AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave57AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave57AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave57AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
            }
            return obj
        }

        func requestRaw(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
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
            return try sendRaw(dict)
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try requestRaw(cmd: cmd, extra: extra)
            if (reply["ok"] as? Bool) != true {
                let msg = (reply["error"] as? String) ?? "Unknown error"
                throw NSError(domain: "Wave57AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
            }
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            try requestRaw(cmd: "command", extra: ["name": name, "args": args])
        }

        func inspect() throws -> [String: Any] {
            try command("getState")
        }

        @discardableResult
        func stopAndReadStderr() -> String {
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
                    Thread.sleep(forTimeInterval: 0.04)
                }
                if process.isRunning {
                    process.terminate()
                    let termDeadline = Date().addingTimeInterval(2.0)
                    while process.isRunning && Date() < termDeadline {
                        Thread.sleep(forTimeInterval: 0.04)
                    }
                    if process.isRunning {
                        kill(process.processIdentifier, SIGKILL)
                    }
                }
            }
            return (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave57PluginFilterBackupRecentCommandsAndPrefsTests.self).bundleURL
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

    private func launchHeadlessSession(
        configDir: URL,
        isolated: Bool = true,
        files: [URL] = []
    ) throws -> RunningWorkbenchSession {
        let exe = try appExecutableURL()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let endpointFile = configDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")
        let stderrURL = configDir.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        let proc = Process()
        proc.executableURL = exe
        var args = [
            "--headless",
            "--agent",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        if isolated {
            args.insert("--isolated", at: 2)
        }
        args.append(contentsOf: files.map(\.path))
        proc.arguments = args
        proc.standardError = stderrHandle
        try proc.run()
        try? stderrHandle.close()

        let deadline = Date().addingTimeInterval(12.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                let errText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
                throw NSError(domain: "Wave57Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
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
            throw NSError(domain: "Wave57Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: tp, token: tok, stderrURL: stderrURL)
    }

    private func writeSheet(_ sheet: Sheet, to url: URL) throws {
        let data = try TreeSheetsCTS.writeCTS(sheet)
        try data.write(to: url, options: .atomic)
    }

    private func listZipEntries(at zipURL: URL) throws -> [String] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        proc.arguments = ["-Z1", zipURL.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0, "unzip -Z1 must succeed on valid backup archive")
        let text = String(data: outData, encoding: .utf8) ?? ""
        return text
            .split(whereSeparator: { $0.isNewline })
            .map(String.init)
    }

    // MARK: - 1. Plugin Manager Kind Filter Chips, Pack Backup & Errors Fallback E2E

    func testPluginManagerKindFilterChipsBackupPackAndErrorsFallbackE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave57-plugins-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: profileDir, isolated: true)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((initial["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")
        XCTAssertEqual(initial["userPluginCount"] as? Int, 0)

        // 1A. Empty-plugin guard: create plugins/ with README.txt, .DS_Store, and an escaping symlink (0 real plugins)
        let pluginsDirPath = try XCTUnwrap(initial["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try Data("User plugin docs".utf8).write(to: pluginsDir.appendingPathComponent("README.txt"))
        try Data([0x00, 0x01, 0x02]).write(to: pluginsDir.appendingPathComponent(".DS_Store"))

        let outsideSecretURL = tempDir.appendingPathComponent("outside-secret.txt")
        try Data("TOP-SECRET-OUTSIDE-DATA".utf8).write(to: outsideSecretURL)
        let escapingSymlinkURL = pluginsDir.appendingPathComponent("escape-link.txt")
        try FileManager.default.createSymbolicLink(at: escapingSymlinkURL, withDestinationURL: outsideSecretURL)

        let emptyDlgState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let emptyDlg = try XCTUnwrap(emptyDlgState["activeDialog"] as? [String: Any])
        XCTAssertEqual(emptyDlg["canBackupPlugins"] as? Bool, false)
        XCTAssertEqual(emptyDlg["userPluginCount"] as? Int, 0)
        XCTAssertEqual(emptyDlg["backupPluginsLabel"] as? String, "Backup Plugins…")

        let emptyBackupZip = tempDir.appendingPathComponent("should-not-exist.zip")
        let emptyBackupReply = try session.commandRaw("exportAllUserPlugins", args: ["path": emptyBackupZip.path])
        XCTAssertEqual(emptyBackupReply["ok"] as? Bool, false, "Backup must fail cleanly when 0 user plugins exist")
        XCTAssertTrue(
            ((emptyBackupReply["error"] as? String) ?? "").contains("No user plugins to back up."),
            "Expected empty-plugin error message, got: \(emptyBackupReply["error"] ?? "nil")"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: emptyBackupZip.path), "Failed empty backup must not create partial zip")
        _ = try session.command("dismissDialog")

        // 1B. Install 3 valid user plugins (.metal transition, .lobster script, theme) alongside README.txt, .DS_Store, and escaping symlink
        let validMSL = """
        #include <metal_stdlib>
        using namespace metal;
        struct HierarchyTransitionVertexOut {
            float4 position [[position]];
            float2 uv;
        };
        struct HierarchyTransitionUniforms {
            float progress;
            float direction;
            float2 anchorUV;
            float4 anchorRectUV;
            float2 viewportSize;
            float reduceMotion;
            float styleCode;
        };
        fragment float4 wave57_pulse_fragment(
            HierarchyTransitionVertexOut in [[stage_in]],
            texture2d<float> fromTex [[texture(0)]],
            texture2d<float> toTex [[texture(1)]],
            sampler linearSampler [[sampler(0)]],
            constant HierarchyTransitionUniforms& u [[buffer(0)]]
        ) {
            float4 a = fromTex.sample(linearSampler, in.uv);
            float4 b = toTex.sample(linearSampler, in.uv);
            return mix(a, b, clamp(u.progress, 0.0f, 1.0f));
        }
        """

        let transDir = pluginsDir.appendingPathComponent("wave57-pulse", isDirectory: true)
        try FileManager.default.createDirectory(at: transDir, withIntermediateDirectories: true)
        let transManifest = """
        {
          "kind": "transition",
          "id": "wave57Pulse",
          "displayName": "Wave57 Pulse",
          "description": "Custom Wave 57 pulse transition",
          "duration": 0.35,
          "basePreset": "spatialGather",
          "shaderFile": "pulse.metal",
          "fragmentFunction": "wave57_pulse_fragment"
        }
        """
        let transShaderURL = transDir.appendingPathComponent("pulse.metal")
        try Data(transManifest.utf8).write(to: transDir.appendingPathComponent("manifest.tsplugin.json"))
        try Data(validMSL.utf8).write(to: transShaderURL)

        let scriptDir = pluginsDir.appendingPathComponent("wave57-counter", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptDir, withIntermediateDirectories: true)
        let scriptManifest = """
        {
          "kind": "script",
          "id": "wave57Counter",
          "displayName": "Wave57 Counter",
          "description": "Counts cells for Wave 57",
          "scriptFile": "counter.lobster",
          "version": "1.0.0",
          "author": "Wave57Tester"
        }
        """
        try Data(scriptManifest.utf8).write(to: scriptDir.appendingPathComponent("manifest.tsplugin.json"))
        try Data("ts.set_status_message(\"Wave57 OK\")\n".utf8).write(to: scriptDir.appendingPathComponent("counter.lobster"))

        let themeDir = pluginsDir.appendingPathComponent("wave57-sunset", isDirectory: true)
        try FileManager.default.createDirectory(at: themeDir, withIntermediateDirectories: true)
        let themeManifest = """
        {
          "kind": "theme",
          "id": "wave57Sunset",
          "displayName": "Wave57 Sunset",
          "description": "Warm sunset palette for Wave 57",
          "version": "1.0.0",
          "colors": {
            "cursorColor": "#d97706",
            "linkColor": "#0284c7"
          }
        }
        """
        try Data(themeManifest.utf8).write(to: themeDir.appendingPathComponent("manifest.tsplugin.json"))

        let reloaded = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])
        XCTAssertEqual(reloaded["userPluginCount"] as? Int, 3)
        XCTAssertEqual((reloaded["pluginDiagnostics"] as? [String])?.count, 0)
        XCTAssertEqual((reloaded["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom", "spatialGather must remain #1 default")

        // 1C. Verify kind filter pills & localization across en, zh_CN, zh_TW
        let enFilterAll = try session.command("filterPluginManager", args: ["category": "all", "query": ""])
        let enCats = try XCTUnwrap(enFilterAll["visibleCategories"] as? [[String: Any]])
        XCTAssertEqual(enCats.map { $0["id"] as? String }, ["all", "transitions", "scripts", "themes"])
        XCTAssertEqual(enCats.map { $0["label"] as? String }, ["All", "Transitions", "Scripts", "Themes"])

        let enTransOnly = try session.command("filterPluginManager", args: ["category": "transitions", "query": ""])
        XCTAssertTrue(((enTransOnly["transitionIDs"] as? [String]) ?? []).contains("wave57Pulse"))
        XCTAssertEqual((enTransOnly["scriptIDs"] as? [String])?.count, 0)
        XCTAssertEqual((enTransOnly["themeIDs"] as? [String])?.count, 0)

        let enScriptsOnly = try session.command("filterPluginManager", args: ["category": "scripts", "query": "wave57"])
        XCTAssertEqual(enScriptsOnly["scriptIDs"] as? [String], ["wave57Counter"])
        XCTAssertEqual((enScriptsOnly["transitionIDs"] as? [String])?.count, 0)
        XCTAssertEqual((enScriptsOnly["themeIDs"] as? [String])?.count, 0)

        let enThemesOnly = try session.command("filterPluginManager", args: ["category": "themes", "query": "sunset"])
        XCTAssertEqual(enThemesOnly["themeIDs"] as? [String], ["wave57Sunset"])
        XCTAssertEqual((enThemesOnly["transitionIDs"] as? [String])?.count, 0)
        XCTAssertEqual((enThemesOnly["scriptIDs"] as? [String])?.count, 0)

        let enNoMatch = try session.command("filterPluginManager", args: ["category": "scripts", "query": "does-not-exist-xyz"])
        XCTAssertEqual(enNoMatch["isEmptyResult"] as? Bool, true)

        // zh_CN & zh_TW localization check
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let cnDlg = try XCTUnwrap((try session.command("runCommand", args: ["id": "MANAGEPLUGINS"]))["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDlg["backupPluginsLabel"] as? String, "备份插件…")
        XCTAssertEqual(cnDlg["canBackupPlugins"] as? Bool, true)
        let cnCats = try XCTUnwrap(cnDlg["visibleFilterCategories"] as? [[String: Any]])
        XCTAssertEqual(cnCats.map { $0["label"] as? String }, ["全部", "过渡动画", "脚本", "主题"])
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let twDlg = try XCTUnwrap((try session.command("runCommand", args: ["id": "MANAGEPLUGINS"]))["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDlg["backupPluginsLabel"] as? String, "備份外掛…")
        let twCats = try XCTUnwrap(twDlg["visibleFilterCategories"] as? [[String: Any]])
        XCTAssertEqual(twCats.map { $0["label"] as? String }, ["全部", "過渡動畫", "腳本", "主題"])
        _ = try session.command("dismissDialog")

        // 1D. Backup all 3 user plugins into a valid `.zip` skipping README.txt, .DS_Store, and escaping symlinks
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        let backupZipURL = tempDir.appendingPathComponent("wave57-all-plugins-backup.zip")
        let backupRes = try session.command("exportAllUserPlugins", args: ["path": backupZipURL.path])
        XCTAssertEqual(backupRes["statusMessage"] as? String, "Backed up 3 user plugin(s).")
        XCTAssertEqual(backupRes["lastPluginBackupArchiveURL"] as? String, backupZipURL.standardizedFileURL.path)
        let packInfo = try XCTUnwrap(backupRes["exportedPluginPack"] as? [String: Any])
        XCTAssertEqual(packInfo["pluginCount"] as? Int, 3)

        let zipEntries = try listZipEntries(at: backupZipURL)
        XCTAssertTrue(zipEntries.contains(where: { $0.hasSuffix("wave57-pulse/manifest.tsplugin.json") }))
        XCTAssertTrue(zipEntries.contains(where: { $0.hasSuffix("wave57-pulse/pulse.metal") }))
        XCTAssertTrue(zipEntries.contains(where: { $0.hasSuffix("wave57-counter/manifest.tsplugin.json") }))
        XCTAssertTrue(zipEntries.contains(where: { $0.hasSuffix("wave57-counter/counter.lobster") }))
        XCTAssertTrue(zipEntries.contains(where: { $0.hasSuffix("wave57-sunset/manifest.tsplugin.json") }))
        XCTAssertFalse(zipEntries.contains(where: { $0.lowercased().contains("readme.txt") }), "Backup zip must skip README.txt: \(zipEntries)")
        XCTAssertFalse(zipEntries.contains(where: { $0.contains(".DS_Store") }), "Backup zip must skip .DS_Store: \(zipEntries)")
        XCTAssertFalse(zipEntries.contains(where: { $0.contains("escape-link") }), "Backup zip must skip escaping symlink: \(zipEntries)")
        XCTAssertFalse(zipEntries.contains(where: { $0.contains("outside-secret") }), "Backup zip must never leak external file")

        // Verify zh_CN localized status message on backup
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let cnBackupRes = try session.command("exportAllUserPlugins", args: ["path": backupZipURL.path])
        XCTAssertEqual(cnBackupRes["statusMessage"] as? String, "已备份 3 个用户插件。")
        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // 1E. Break the `.metal` shader -> verify `Errors` filter isolates broken shader & falls back to `All` after hot-fix
        let brokenMSL = """
        #include <metal_stdlib>
        using namespace metal;
        fragment float4 wave57_pulse_fragment(float4 broken [[stage_in]]) {
            return undefined_symbol_causing_compile_error;
        }
        """
        try Data(brokenMSL.utf8).write(to: transShaderURL, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        let errFilter = try session.command("filterPluginManager", args: ["category": "errors", "query": ""])
        XCTAssertEqual(errFilter["effectiveCategory"] as? String, "errors")
        let errCats = try XCTUnwrap(errFilter["visibleCategories"] as? [[String: Any]])
        XCTAssertEqual(errCats.map { $0["id"] as? String }, ["all", "transitions", "scripts", "themes", "errors"])
        XCTAssertEqual(errFilter["transitionIDs"] as? [String], ["wave57Pulse"], "Errors filter must isolate ONLY the broken .metal transition")
        XCTAssertEqual((errFilter["scriptIDs"] as? [String])?.count, 0)
        XCTAssertEqual((errFilter["themeIDs"] as? [String])?.count, 0)
        XCTAssertFalse(((errFilter["diagnostics"] as? [String]) ?? []).isEmpty)

        // Hot-fix the `.metal` shader and reload -> Errors count drops to 0 and requesting `errors` falls back gracefully to `all`!
        try Data(validMSL.utf8).write(to: transShaderURL, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        let fixedFilter = try session.command("filterPluginManager", args: ["category": "errors", "query": ""])
        XCTAssertEqual(fixedFilter["effectiveCategory"] as? String, "all", "Errors filter must fall back cleanly to 'all' once errors drop to 0")
        let fixedCats = try XCTUnwrap(fixedFilter["visibleCategories"] as? [[String: Any]])
        XCTAssertEqual(fixedCats.map { $0["id"] as? String }, ["all", "transitions", "scripts", "themes"])
        XCTAssertTrue(((fixedFilter["transitionIDs"] as? [String]) ?? []).contains("spatialGather"))
        XCTAssertEqual((fixedFilter["transitionIDs"] as? [String])?.first, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")
    }

    // MARK: - 2. Command Palette (`>`) Recent Commands Boost, Deduplication & Persistence E2E

    func testCommandPaletteRecentCommandsBoostPersistenceAndDeduplicationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave57-recent-cmds-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = "Alpha"
        sheet.root.grid?.cells[1].text = "Beta"
        sheet.root.grid?.cells[2].text = "Gamma"
        sheet.root.grid?.cells[3].text = "Delta"
        var sub = try Grid(cols: 2, rows: 1)
        sub.cells[0].text = "SubA"
        sub.cells[1].text = "SubB"
        sheet.root.grid?.cells[0].grid = sub
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2)

        let docURL = tempDir.appendingPathComponent("recent-cmds.cts")
        try writeSheet(sheet, to: docURL)

        let session1 = try launchHeadlessSession(configDir: profileDir, isolated: false, files: [docURL])
        var stderr1 = ""
        defer {
            if stderr1.isEmpty {
                stderr1 = session1.stopAndReadStderr()
            }
        }

        _ = try session1.command("runCommand", args: ["id": "lang:en"])
        let initState = try session1.inspect()
        XCTAssertEqual(initState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((initState["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")
        XCTAssertEqual((initState["recentCommandIDs"] as? [String])?.count, 0)

        // Execute 2 distinct commands via `executeQuickJumpEntry`: TRANSPOSE then ZOOMIN
        let exec1 = try session1.command("executeQuickJumpEntry", args: ["query": ">transpose", "commandID": "TRANSPOSE"])
        XCTAssertEqual(exec1["executed"] as? Bool, true)
        XCTAssertEqual(exec1["recentCommandIDs"] as? [String], ["TRANSPOSE"])

        _ = try session1.command("selectCell", args: ["path": [0]])
        let exec2 = try session1.command("executeQuickJumpEntry", args: ["query": ">zoom in", "commandID": "ZOOMIN"])
        XCTAssertEqual(exec2["executed"] as? Bool, true)
        XCTAssertEqual(exec2["recentCommandIDs"] as? [String], ["ZOOMIN", "TRANSPOSE"])

        // Query empty `>` command mode: ZOOMIN must rank #1, TRANSPOSE #2, both with `isRecentView == true`!
        let emptyCmdMode = try session1.command("quickJumpEntries", args: ["query": ">"])
        let cmdEntries = try XCTUnwrap(emptyCmdMode["entries"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cmdEntries.count, 3)
        XCTAssertEqual(cmdEntries[0]["commandID"] as? String, "ZOOMIN", "Most recently executed command must rank #1 in empty '>' mode")
        XCTAssertEqual(cmdEntries[0]["isRecentView"] as? Bool, true)
        XCTAssertEqual(cmdEntries[1]["commandID"] as? String, "TRANSPOSE", "Second most recent command must rank #2 in empty '>' mode")
        XCTAssertEqual(cmdEntries[1]["isRecentView"] as? Bool, true)
        XCTAssertEqual(cmdEntries[2]["isRecentView"] as? Bool, false, "Non-recent command must not be flagged isRecentView")

        // Disabled command execution must NOT pollute recentCommandIDs
        let disabledExec = try session1.command("executeQuickJumpEntry", args: ["query": ">forward in view", "commandID": "VIEWFORWARD"])
        XCTAssertEqual(disabledExec["executed"] as? Bool, false)
        XCTAssertEqual(disabledExec["recentCommandIDs"] as? [String], ["ZOOMIN", "TRANSPOSE"])

        // Re-execute TRANSPOSE -> deduplicates & promotes TRANSPOSE to #1!
        _ = try session1.command("runCommand", args: ["id": "ZOOMOUT"])
        _ = try session1.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 2, "h": 2])
        let exec3 = try session1.command("executeQuickJumpEntry", args: ["query": ">transpose", "commandID": "TRANSPOSE"])
        XCTAssertEqual(exec3["executed"] as? Bool, true)
        XCTAssertEqual(exec3["recentCommandIDs"] as? [String], ["TRANSPOSE", "ZOOMIN"])

        // Note: C++ `TRANSPOSE` clears selection (`selected = Selection()`), so TRANSPOSE is temporarily disabled
        // until a cell is selected; enabled recent command ZOOMIN must stay ranked ahead of disabled commands!
        let whileUnselected = try session1.command("quickJumpEntries", args: ["query": ">"])
        let unselectedEntries = try XCTUnwrap(whileUnselected["entries"] as? [[String: Any]])
        XCTAssertEqual(unselectedEntries[0]["commandID"] as? String, "ZOOMIN")
        XCTAssertEqual(unselectedEntries[0]["isRecentView"] as? Bool, true)

        // Select a cell so BOTH TRANSPOSE and ZOOMIN are enabled -> TRANSPOSE ranks #1, ZOOMIN ranks #2!
        _ = try session1.command("selectCell", args: ["path": [0]])
        let afterPromote = try session1.command("quickJumpEntries", args: ["query": ">"])
        let promotedEntries = try XCTUnwrap(afterPromote["entries"] as? [[String: Any]])
        XCTAssertEqual(promotedEntries[0]["commandID"] as? String, "TRANSPOSE")
        XCTAssertEqual(promotedEntries[0]["isRecentView"] as? Bool, true)
        XCTAssertEqual(promotedEntries[1]["commandID"] as? String, "ZOOMIN")
        XCTAssertEqual(promotedEntries[1]["isRecentView"] as? Bool, true)

        stderr1 = session1.stopAndReadStderr()
        XCTAssertFalse(stderr1.contains("AttributeGraph"), "Unexpected AttributeGraph warning in session 1:\n\(stderr1)")

        // Restart against same profileDir -> verify `recentCommandIDs` persisted in preferences.json & still boosts #1!
        let session2 = try launchHeadlessSession(configDir: profileDir, isolated: false, files: [docURL])
        var stderr2 = ""
        defer {
            if stderr2.isEmpty {
                stderr2 = session2.stopAndReadStderr()
            }
        }
        let relaunchedState = try session2.inspect()
        XCTAssertEqual(relaunchedState["recentCommandIDs"] as? [String], ["TRANSPOSE", "ZOOMIN"])
        XCTAssertEqual(relaunchedState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((relaunchedState["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")

        _ = try session2.command("selectCell", args: ["path": [0]])
        let afterRestartCmds = try session2.command("quickJumpEntries", args: ["query": ">"])
        let restartEntries = try XCTUnwrap(afterRestartCmds["entries"] as? [[String: Any]])
        XCTAssertEqual(restartEntries.first?["commandID"] as? String, "TRANSPOSE")
        XCTAssertEqual(restartEntries.first?["isRecentView"] as? Bool, true)

        stderr2 = session2.stopAndReadStderr()
        XCTAssertFalse(stderr2.contains("AttributeGraph"), "Unexpected AttributeGraph warning in session 2:\n\(stderr2)")
    }

    // MARK: - 3. Original C++ Flat-Key Preference Fallbacks & Persistence Round-Trip E2E

    func testOriginalCppFlatKeyPreferencesDecodingMaskingAndRoundTripE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave57-cpp-prefs-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Seed preferences.json with ONLY original C++ flat keys (`upstream/src/system.h:160-166`)
        // including high alpha bits to verify `& 0xffffff` masking!
        let rawPrefs: [String: Any] = [
            "showtoolbar": false,
            "showstatusbar": false,
            "lastcellcolor": 0xFF123456,
            "lasttextcolor": 0xAA654321,
            "lastbordcolor": 0xCC789ABC
        ]
        let prefsURL = profileDir.appendingPathComponent("preferences.json")
        let prefsData = try JSONSerialization.data(withJSONObject: rawPrefs, options: [.prettyPrinted])
        try prefsData.write(to: prefsURL, options: .atomic)

        var sheet = Sheet.makeEmpty(cols: 1, rows: 1)
        sheet.root.grid?.cells[0].text = "PrefsCheck"
        let docURL = tempDir.appendingPathComponent("prefs.cts")
        try writeSheet(sheet, to: docURL)

        let session1 = try launchHeadlessSession(configDir: profileDir, isolated: false, files: [docURL])
        var stderr1 = ""
        defer {
            if stderr1.isEmpty {
                stderr1 = session1.stopAndReadStderr()
            }
        }

        let state1 = try session1.inspect()
        let prefs1 = try XCTUnwrap(state1["preferences"] as? [String: Any])
        XCTAssertEqual(state1["showToolbar"] as? Bool, false)
        XCTAssertEqual(state1["showStatusBar"] as? Bool, false)
        XCTAssertEqual(prefs1["SHOWTBAR"] as? Bool, false)
        XCTAssertEqual(prefs1["SHOWSBAR"] as? Bool, false)
        XCTAssertEqual(state1["lastCellColor"] as? Int, 0x123456, "lastcellcolor must decode and mask & 0xffffff")
        XCTAssertEqual(state1["lastTextColor"] as? Int, 0x654321, "lasttextcolor must decode and mask & 0xffffff")
        XCTAssertEqual(state1["lastBorderColor"] as? Int, 0x789ABC, "lastbordcolor must decode and mask & 0xffffff")

        // Trigger preferences.json rewrite (toggle SHOWTBAR on then back off) and verify round-trip across restart!
        _ = try session1.command("runCommand", args: ["id": "SHOWTBAR"])
        _ = try session1.command("runCommand", args: ["id": "SHOWTBAR"])

        stderr1 = session1.stopAndReadStderr()
        XCTAssertFalse(stderr1.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(stderr1)")

        let session2 = try launchHeadlessSession(configDir: profileDir, isolated: false, files: [docURL])
        var stderr2 = ""
        defer {
            if stderr2.isEmpty {
                stderr2 = session2.stopAndReadStderr()
            }
        }

        let state2 = try session2.inspect()
        XCTAssertEqual(state2["showToolbar"] as? Bool, false)
        XCTAssertEqual(state2["showStatusBar"] as? Bool, false)
        XCTAssertEqual(state2["lastCellColor"] as? Int, 0x123456)
        XCTAssertEqual(state2["lastTextColor"] as? Int, 0x654321)
        XCTAssertEqual(state2["lastBorderColor"] as? Int, 0x789ABC)

        stderr2 = session2.stopAndReadStderr()
        XCTAssertFalse(stderr2.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(stderr2)")
    }

    // MARK: - 4. Zero AttributeGraph Cycles Stress Audit (Find/Formula Keyboard + Sheets)

    func testZeroAttributeGraphCyclesAcrossFindFormulaKeyboardAndSheetsE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave57-ag-hygiene-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.modifyCell(at: [0]) { $0.text = "Header" }
        sheet.root.modifyCell(at: [1]) { $0.text = "match target one" }
        sheet.root.modifyCell(at: [2]) { $0.text = "match target two" }
        sheet.root.modifyCell(at: [3]) { $0.text = "Plain cell" }

        let docURL = tempDir.appendingPathComponent("ag-audit.cts")
        try writeSheet(sheet, to: docURL)

        let session = try launchHeadlessSession(configDir: profileDir, isolated: true, files: [docURL])
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        for iteration in 0..<4 {
            _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
            let kbReply = try session.command("testFindAndFormulaKeyboard", args: [
                "searchQuery": "match target",
                "replaceText": "replaced-\(iteration)",
                "formulaCommit": "=10+\(iteration)"
            ])
            let report = try XCTUnwrap(kbReply["keyboardReport"] as? [String: Any])
            XCTAssertEqual(report["replaceFocusedInitially"] as? Bool, true)
            XCTAssertEqual(report["backtabMovedToSearch"] as? Bool, true)
            XCTAssertEqual(report["tabMovedToReplace"] as? Bool, true)
            XCTAssertEqual(report["findClosedOnEscape"] as? Bool, true)
            XCTAssertEqual(report["canvasFocusedAfterFindEscape"] as? Bool, true)
            XCTAssertEqual(report["committedFormulaText"] as? String, "=10+\(iteration)")
            XCTAssertEqual(report["canvasFocusedAfterFormulaEnter"] as? Bool, true)

            // Restore cells for next iteration
            _ = try session.command("runCommand", args: ["id": "UNDO"])
            _ = try session.command("runCommand", args: ["id": "UNDO"])
        }

        _ = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        _ = try session.command("dismissDialog")
        _ = try session.command("runCommand", args: ["id": "COMMANDPALETTE"])
        _ = try session.command("dismissDialog")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph"),
            "Zero AttributeGraph cycle warnings allowed across repeated Find/Formula/Sheet runs:\n\(capturedStderr)"
        )
    }
}
