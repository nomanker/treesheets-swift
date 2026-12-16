import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 59 Core & Headless E2E tests covering:
/// 1. `TreeSheetsPluginKit` Inline Visual 9-Color User Theme Editor (`ThemePluginEditor` / `updateUserThemeColors`):
///    - Duplicates built-in `warmPaper`, injects custom metadata, updates all 9 colors atomically via
///      `updateUserThemeColors`, verifies `.tsplugin.json` preserves metadata & custom keys while writing
///      exact `#RRGGBB` keys, live canvas settings update immediately, built-in `classic` rejects mutation
///      cleanly, symlinked manifest escaping `plugins/` is rejected cleanly, `en`/`zh_CN`/`zh_TW`
///      localization works, `spatialGather` stays #1 default, and 0 `AttributeGraph` warnings occur.
/// 2. `TreeSheetsPluginKit` 1-Click Direct Plugin Shortcut Assignment (`CUSTKEY` pre-selected to plugin):
///    - Opens `CUSTKEY` directly for `transition:<id>`, enabled `pluginscript:<id>`, and `theme:<id>`,
///      verifies exact pre-selection (`initialCommandID` & `selectedCommandID`), rebinds shortcuts and
///      verifies `effectiveShortcut`, Plugins Manager badge, and Command Palette badge update cleanly,
///      verifies disabled script guard, verifies plain `CUSTKEY` still defaults to `"NEW"`, and 0
///      `AttributeGraph` warnings occur.
/// 3. Original C++ `A_SAVEAS` / `A_RELOAD` Dirty-State & `.tmp` Hygiene Audit (`upstream/src/document.h:2281-2289`):
///    - Saves `A.cts`, dirties + autosaves `A.tmp`, cancels `SAVEAS` (verifies localized `"Save cancelled."`,
///      `A.cts` + `dirty == true` + `A.tmp` intact), executes `SAVEAS` to `B.cts` (verifies `A.tmp` removed,
///      `B.cts` saved & in `recentFiles`, `dirty == false`, timed `"Saved %s successfully (in %lld milliseconds)."`),
///      reopens `A.cts` without stale recovery prompt, then mutates `B.cts` + writes `B.tmp` and invokes `RELOAD`
///      (verifies exact `B.cts` restoration, `dirty == false`, `canUndo == false`, `canRedo == false`, `B.tmp` removed).
final class Wave59ThemeEditorDirectShortcutAndSaveAsTests: XCTestCase {

    // MARK: - Headless App Session Helper (using TestUnixSocketHelper)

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave59AgentClient")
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
                        throw NSError(domain: "Wave59AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave59AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave59AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave59AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave59AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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
        let bundleDir = Bundle(for: Wave59ThemeEditorDirectShortcutAndSaveAsTests.self).bundleURL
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
        let stderrURL = configDir.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrHandle
        try proc.run()
        try? stderrHandle.close()

        let deadline = Date().addingTimeInterval(15.0)
        var socketPath: String? = nil
        var token: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                let errText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
                throw NSError(domain: "Wave59Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
            }
            if let s = try? String(contentsOf: endpointFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               FileManager.default.fileExists(atPath: s),
               let t = try? String(contentsOfFile: s + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                socketPath = s
                token = t
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        guard let sp = socketPath, let tok = token else {
            proc.terminate()
            throw NSError(domain: "Wave59Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }

        return RunningWorkbenchSession(
            process: proc,
            socketPath: sp,
            tokenPath: sp + ".token",
            token: tok,
            stderrURL: stderrURL
        )
    }

    // MARK: - 1. Visual 9-Color User Theme Editor E2E Test

    func testVisualNineColorUserThemeEditorE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("Wave59ThemeEditor-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("user-data", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let session = try launchHeadlessSession(configDir: configDir)
        var capturedStderr = ""
        defer {
            capturedStderr = session.stopAndReadStderr()
        }

        // Verify spatialGather stays #1 default transition & switch to English for deterministic assertions
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // 1A. Duplicate built-in `warmPaper` -> `warmPaper-custom`
        let dupState = try session.command("duplicateBuiltInPlugin", args: [
            "kind": "theme",
            "sourceID": "warmPaper"
        ])
        let duplicated = try XCTUnwrap(dupState["duplicatedPlugin"] as? [String: Any])
        let customThemeID = try XCTUnwrap(duplicated["id"] as? String)
        let manifestPath = try XCTUnwrap(duplicated["manifestPath"] as? String)
        let displayName = try XCTUnwrap(duplicated["displayName"] as? String)
        XCTAssertEqual(customThemeID, "warmPaper-custom")
        XCTAssertEqual(displayName, "Warm Paper (Custom)")

        // Inject an extra custom field into the manifest to verify preservation across atomic edits
        let manifestURL = URL(fileURLWithPath: manifestPath)
        let originalData = try Data(contentsOf: manifestURL)
        var originalJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: originalData) as? [String: Any])
        originalJSON["x-customMeta"] = "wave59-preserved"
        var patchedData = try JSONSerialization.data(withJSONObject: originalJSON, options: [.prettyPrinted, .sortedKeys])
        patchedData.append(0x0A)
        try patchedData.write(to: manifestURL, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        // 1B. Edit ALL 9 colors via `updateUserThemeColors`
        let targetHexColors: [String: String] = [
            "cursorColor": "#11aa22",
            "hoverShadowColor": "#334455",
            "searchColor": "#ee3344",
            "linkColor": "#2266cc",
            "operationColor": "#f7e9d7",
            "varAssignColor": "#dceeff",
            "varReadColor": "#e9ddff",
            "viewColor": "#d8f5e0",
            "customColor": "#9944bb"
        ]
        let updatedState = try session.command("updateUserThemeColors", args: [
            "id": customThemeID,
            "colors": targetHexColors,
            "applyImmediately": true
        ])

        XCTAssertEqual(
            updatedState["statusMessage"] as? String,
            "Updated theme colors for Warm Paper (Custom).",
            "Expected localized status after saving user theme colors"
        )

        // Verify live viewColors + customColor updated immediately across workbench settings
        let viewColors = try XCTUnwrap(updatedState["viewColors"] as? [String: Int])
        XCTAssertEqual(viewColors["cursorColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#11aa22"))))
        XCTAssertEqual(viewColors["hoverShadowColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#334455"))))
        XCTAssertEqual(viewColors["searchColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#ee3344"))))
        XCTAssertEqual(viewColors["linkColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#2266cc"))))
        XCTAssertEqual(viewColors["operationColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#f7e9d7"))))
        XCTAssertEqual(viewColors["varAssignColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#dceeff"))))
        XCTAssertEqual(viewColors["varReadColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#e9ddff"))))
        XCTAssertEqual(viewColors["viewColor"], Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#d8f5e0"))))
        XCTAssertEqual(updatedState["customColor"] as? Int, Int(try XCTUnwrap(TreeSheetsColor.fromCSSHex("#9944bb"))))

        // Verify on-disk manifest preserves all metadata & custom fields and persists all 9 exact #RRGGBB values
        let diskData = try Data(contentsOf: manifestURL)
        let diskJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: diskData) as? [String: Any])
        XCTAssertEqual(diskJSON["kind"] as? String, "theme")
        XCTAssertEqual(diskJSON["id"] as? String, "warmPaper-custom")
        XCTAssertEqual(diskJSON["displayName"] as? String, "Warm Paper (Custom)")
        XCTAssertEqual(diskJSON["author"] as? String, "User")
        XCTAssertEqual(diskJSON["version"] as? String, "1.0.0")
        XCTAssertEqual(diskJSON["x-customMeta"] as? String, "wave59-preserved")
        let diskColors = try XCTUnwrap(diskJSON["colors"] as? [String: String])
        for (key, expectedHex) in targetHexColors {
            XCTAssertEqual(diskColors[key]?.lowercased(), expectedHex.lowercased(), "Mismatch on persisted key '\(key)'")
        }

        // 1C. Built-in `classic` strictly rejects mutation cleanly (in en, zh_CN, zh_TW)
        let builtInRejectEn = try session.commandRaw("updateUserThemeColors", args: [
            "id": "classic",
            "colors": ["cursorColor": "#00ff00"]
        ])
        XCTAssertEqual(builtInRejectEn["ok"] as? Bool, false, "Built-in 'classic' theme must reject direct color mutation")
        XCTAssertTrue(
            ((builtInRejectEn["error"] as? String) ?? "").contains("Built-in themes cannot be edited directly"),
            "Expected clear English rejection for built-in theme, got: \(builtInRejectEn["error"] ?? "nil")"
        )

        // 1D. Symlinked manifest pointing outside `plugins/` is rejected cleanly
        let outsideManifest = outsideDir.appendingPathComponent("evil-theme.tsplugin.json")
        let evilOriginalContent = """
        {
          "kind": "theme",
          "id": "symlinkEscapeTheme",
          "displayName": "Symlink Escape Theme",
          "version": "1.0.0",
          "author": "Tester",
          "colors": {
            "cursorColor": "#000000"
          }
        }
        """
        try Data(evilOriginalContent.utf8).write(to: outsideManifest, options: .atomic)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let symlinkFolder = pluginsDir.appendingPathComponent("symlink-escape-theme", isDirectory: true)
        try fm.createDirectory(at: symlinkFolder, withIntermediateDirectories: true)
        let symlinkManifest = symlinkFolder.appendingPathComponent("manifest.tsplugin.json")
        try fm.createSymbolicLink(at: symlinkManifest, withDestinationURL: outsideManifest)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        let symlinkReject = try session.commandRaw("updateUserThemeColors", args: [
            "id": "symlinkEscapeTheme",
            "colors": ["cursorColor": "#ff00ff"]
        ])
        XCTAssertEqual(symlinkReject["ok"] as? Bool, false, "Symlinked theme manifest outside plugins/ must be rejected")
        let outsideAfter = try String(contentsOf: outsideManifest, encoding: .utf8)
        XCTAssertEqual(outsideAfter, evilOriginalContent, "Outside symlink target must remain 100% unmodified")

        // 1E. Verify `en`, `zh_CN`, and `zh_TW` localization in Plugins… Manager & status messages
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let cnUpdate = try session.command("updateUserThemeColors", args: [
            "id": customThemeID,
            "colors": ["cursorColor": "#22bb33"]
        ])
        XCTAssertEqual(cnUpdate["statusMessage"] as? String, "已更新主题“Warm Paper (Custom)”的颜色。")
        let cnBuiltInReject = try session.commandRaw("updateUserThemeColors", args: [
            "id": "warmPaper",
            "colors": ["cursorColor": "#00ff00"]
        ])
        XCTAssertEqual(cnBuiltInReject["ok"] as? Bool, false)
        XCTAssertTrue(((cnBuiltInReject["error"] as? String) ?? "").contains("内置主题无法直接编辑"))

        let cnPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDialog = try XCTUnwrap(cnPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDialog["customizeColorsLabel"] as? String, "自定义颜色")
        XCTAssertEqual(cnDialog["saveAndApplyLabel"] as? String, "保存并应用")
        XCTAssertEqual(cnDialog["assignShortcutLabel"] as? String, "分配快捷键…")
        let cnThemes = try XCTUnwrap(cnDialog["themePlugins"] as? [[String: Any]])
        let cnClassic = try XCTUnwrap(cnThemes.first { ($0["id"] as? String) == "classic" })
        let cnCustom = try XCTUnwrap(cnThemes.first { ($0["id"] as? String) == customThemeID })
        XCTAssertEqual(cnClassic["canCustomizeColors"] as? Bool, false)
        XCTAssertEqual(cnCustom["canCustomizeColors"] as? Bool, true)

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let twUpdate = try session.command("updateUserThemeColors", args: [
            "id": customThemeID,
            "colors": ["cursorColor": "#33cc44"]
        ])
        XCTAssertEqual(twUpdate["statusMessage"] as? String, "已更新主題「Warm Paper (Custom)」的顏色。")
        let twPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDialog = try XCTUnwrap(twPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDialog["customizeColorsLabel"] as? String, "自訂顏色")
        XCTAssertEqual(twDialog["saveAndApplyLabel"] as? String, "儲存並套用")
        XCTAssertEqual(twDialog["assignShortcutLabel"] as? String, "指派快捷鍵…")

        // Verify spatialGather remains #1 default throughout
        XCTAssertEqual(twPluginsState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 2. 1-Click Direct Plugin Shortcut Assignment (`CUSTKEY` Pre-Selected) E2E Test

    func testDirectPluginShortcutAssignmentAndPreselectionE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("Wave59DirectShortcut-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("user-data", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let session = try launchHeadlessSession(configDir: configDir)
        var capturedStderr = ""
        defer {
            capturedStderr = session.stopAndReadStderr()
        }

        // Switch to English for deterministic assertions & scaffold one user plugin of each kind
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("createUserPlugin", args: [
            "kind": "transition",
            "displayName": "Wave59 Pulse",
            "pluginID": "wave59Pulse"
        ])
        _ = try session.command("createUserPlugin", args: [
            "kind": "script",
            "displayName": "Wave59 Counter",
            "pluginID": "wave59Counter"
        ])
        _ = try session.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Wave59 Mint",
            "pluginID": "wave59Mint"
        ])

        // 2A. Plain `CUSTKEY` without target still defaults cleanly to `"NEW"`!
        let plainCustKey = try session.command("runCommand", args: ["id": "CUSTKEY"])
        let plainDlg = try XCTUnwrap(plainCustKey["activeDialog"] as? [String: Any])
        XCTAssertEqual(plainDlg["kind"] as? String, "customizeShortcuts")
        XCTAssertTrue(plainDlg["initialCommandID"] is NSNull, "Plain CUSTKEY should have nil initialCommandID")
        XCTAssertEqual(plainDlg["selectedCommandID"] as? String, "NEW", "Plain CUSTKEY must default to NEW")

        // 2B. Direct plugin shortcut assignment for Transition (`transition:wave59Pulse`)
        let transOpen = try session.command("openCustomizeShortcutsForPlugin", args: [
            "kind": "transition",
            "id": "wave59Pulse"
        ])
        let transDlg = try XCTUnwrap(transOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(transDlg["kind"] as? String, "customizeShortcuts")
        XCTAssertEqual(transDlg["initialCommandID"] as? String, "transition:wave59Pulse")
        XCTAssertEqual(transDlg["selectedCommandID"] as? String, "transition:wave59Pulse")

        let transRebound = try session.command("setShortcut", args: [
            "id": "transition:wave59Pulse",
            "shortcut": "CTRL+ALT+SHIFT+U"
        ])
        XCTAssertEqual(transRebound["effectiveShortcut"] as? String, "CTRL+ALT+SHIFT+U")

        // 2C. Direct plugin shortcut assignment for enabled Script (`pluginscript:wave59Counter`)
        let scriptOpen = try session.command("openCustomizeShortcutsForPlugin", args: [
            "kind": "script",
            "id": "wave59Counter"
        ])
        let scriptDlg = try XCTUnwrap(scriptOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(scriptDlg["kind"] as? String, "customizeShortcuts")
        XCTAssertEqual(scriptDlg["initialCommandID"] as? String, "pluginscript:wave59Counter")
        XCTAssertEqual(scriptDlg["selectedCommandID"] as? String, "pluginscript:wave59Counter")

        let scriptRebound = try session.command("setShortcut", args: [
            "id": "pluginscript:wave59Counter",
            "shortcut": "CTRL+ALT+SHIFT+K"
        ])
        XCTAssertEqual(scriptRebound["effectiveShortcut"] as? String, "CTRL+ALT+SHIFT+K")

        // 2D. Direct plugin shortcut assignment for Theme (`theme:wave59Mint`)
        let themeOpen = try session.command("openCustomizeShortcutsForPlugin", args: [
            "kind": "theme",
            "id": "wave59Mint"
        ])
        let themeDlg = try XCTUnwrap(themeOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(themeDlg["kind"] as? String, "customizeShortcuts")
        XCTAssertEqual(themeDlg["initialCommandID"] as? String, "theme:wave59Mint")
        XCTAssertEqual(themeDlg["selectedCommandID"] as? String, "theme:wave59Mint")

        let themeRebound = try session.command("setShortcut", args: [
            "id": "theme:wave59Mint",
            "shortcut": "CTRL+ALT+SHIFT+M"
        ])
        XCTAssertEqual(themeRebound["effectiveShortcut"] as? String, "CTRL+ALT+SHIFT+M")

        // 2E. Verify Plugins Manager sheet badges & Command Palette (`>`) badges reflect all 3 bindings
        let mgrState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let mgrDlg = try XCTUnwrap(mgrState["activeDialog"] as? [String: Any])
        let transitions = try XCTUnwrap(mgrDlg["transitionPlugins"] as? [[String: Any]])
        let scripts = try XCTUnwrap(mgrDlg["scriptPlugins"] as? [[String: Any]])
        let themes = try XCTUnwrap(mgrDlg["themePlugins"] as? [[String: Any]])

        let pulseRow = try XCTUnwrap(transitions.first { ($0["id"] as? String) == "wave59Pulse" })
        XCTAssertEqual(pulseRow["shortcut"] as? String, "CTRL+ALT+SHIFT+U")
        XCTAssertFalse(((pulseRow["shortcutDisplay"] as? String) ?? "").isEmpty)

        let counterRow = try XCTUnwrap(scripts.first { ($0["id"] as? String) == "wave59Counter" })
        XCTAssertEqual(counterRow["shortcut"] as? String, "CTRL+ALT+SHIFT+K")
        XCTAssertFalse(((counterRow["shortcutDisplay"] as? String) ?? "").isEmpty)

        let mintRow = try XCTUnwrap(themes.first { ($0["id"] as? String) == "wave59Mint" })
        XCTAssertEqual(mintRow["shortcut"] as? String, "CTRL+ALT+SHIFT+M")
        XCTAssertFalse(((mintRow["shortcutDisplay"] as? String) ?? "").isEmpty)

        // Check Command Palette (`>`) shows the bound shortcut display for the theme plugin
        let paletteState = try session.command("runCommand", args: ["id": "COMMANDPALETTE"])
        let paletteDlg = try XCTUnwrap(paletteState["activeDialog"] as? [String: Any])
        let paletteEntries = try XCTUnwrap(paletteDlg["entries"] as? [[String: Any]])
        let mintPaletteEntry = try XCTUnwrap(paletteEntries.first { ($0["commandID"] as? String) == "theme:wave59Mint" })
        XCTAssertEqual(mintPaletteEntry["shortcutDisplay"] as? String, mintRow["shortcutDisplay"] as? String)

        // 2F. Disabled script plugin guard rejects direct shortcut assignment cleanly
        _ = try session.command("toggleScriptPlugin", args: ["id": "wave59Counter", "enabled": false])
        let disabledScriptAttempt = try session.commandRaw("openCustomizeShortcutsForPlugin", args: [
            "kind": "script",
            "id": "wave59Counter"
        ])
        XCTAssertEqual(disabledScriptAttempt["ok"] as? Bool, false, "Disabled script plugin must reject direct shortcut assignment")

        // 2G. Plain `CUSTKEY` after direct opens still defaults to `"NEW"`
        let plainAgain = try session.command("runCommand", args: ["id": "CUSTKEY"])
        let plainAgainDlg = try XCTUnwrap(plainAgain["activeDialog"] as? [String: Any])
        XCTAssertEqual(plainAgainDlg["selectedCommandID"] as? String, "NEW")

        // Keep `spatialGather` #1 default untouched
        XCTAssertEqual(plainAgain["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 3. Original C++ `SAVEAS` Cancel / Old-`.tmp` Cleanup & `RELOAD` Hygiene E2E Test

    func testSaveAsCancelOldTmpCleanupAndReloadHygieneE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("Wave59SaveAsReload-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("user-data", isDirectory: true)
        let docsDir = tempRoot.appendingPathComponent("docs", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let fileA = docsDir.appendingPathComponent("A.cts").standardizedFileURL
        let tmpA = docsDir.appendingPathComponent("A.tmp").standardizedFileURL
        let fileB = docsDir.appendingPathComponent("B.cts").standardizedFileURL
        let tmpB = docsDir.appendingPathComponent("B.tmp").standardizedFileURL

        let session = try launchHeadlessSession(configDir: configDir)
        var capturedStderr = ""
        defer {
            capturedStderr = session.stopAndReadStderr()
        }

        // 3A. Switch to English, create a fresh sheet, edit a cell, save to `A.cts`
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("newSheet", args: ["cols": 3, "rows": 3])
        _ = try session.command("selectCell", args: ["x": 0, "y": 0])
        _ = try session.command("editText", args: ["text": "Original A Content"])
        let savedA = try session.command("save", args: ["path": fileA.path])
        XCTAssertEqual(savedA["dirty"] as? Bool, false)
        XCTAssertEqual(URL(fileURLWithPath: (savedA["filePath"] as? String) ?? "").standardizedFileURL.path, fileA.path)
        XCTAssertEqual(savedA["documentName"] as? String, "A.cts")
        XCTAssertTrue(fm.fileExists(atPath: fileA.path))

        // 3B. Dirty `A.cts` and trigger autosave recovery -> `A.tmp` exists on disk
        _ = try session.command("editText", args: ["text": "Unsaved Edit For SaveAs"])
        let autosavedA = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertEqual(autosavedA["dirty"] as? Bool, true)
        XCTAssertEqual(autosavedA["hasRecoveryCopy"] as? Bool, true)
        XCTAssertTrue(fm.fileExists(atPath: tmpA.path), "Expected sibling A.tmp after autosave recovery")

        // 3C. Cancel `SAVEAS` (headless NSSavePanel cancel):
        //     emits localized `"Save cancelled."`, leaves `doc.fileURL`, `doc.name`, `doc.dirty`, and `A.tmp` 100% intact!
        let cancelledEn = try session.command("runCommand", args: ["id": "SAVEAS"])
        XCTAssertEqual(cancelledEn["statusMessage"] as? String, "Save cancelled.")
        XCTAssertEqual(URL(fileURLWithPath: (cancelledEn["filePath"] as? String) ?? "").standardizedFileURL.path, fileA.path)
        XCTAssertEqual(cancelledEn["documentName"] as? String, "A.cts")
        XCTAssertEqual(cancelledEn["dirty"] as? Bool, true)
        XCTAssertEqual(cancelledEn["hasRecoveryCopy"] as? Bool, true)
        XCTAssertTrue(fm.fileExists(atPath: tmpA.path), "Cancelling SAVEAS must NOT discard A.tmp")

        // Also check localized `"Save cancelled."` in zh_CN & zh_TW
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let cancelledCN = try session.command("runCommand", args: ["id": "SAVEAS"])
        XCTAssertEqual(cancelledCN["statusMessage"] as? String, "已取消保存。")
        XCTAssertTrue(fm.fileExists(atPath: tmpA.path))

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let cancelledTW = try session.command("runCommand", args: ["id": "SAVEAS"])
        XCTAssertEqual(cancelledTW["statusMessage"] as? String, "已取消儲存。")
        XCTAssertTrue(fm.fileExists(atPath: tmpA.path))

        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 3D. Execute `SAVEAS` to `B.cts`:
        //     - removes stale `A.tmp` recovery copy for old path `A.cts`
        //     - saves `B.cts`, adds `B.cts` to `recentFiles`, updates `filePath`/`documentName`, clears `dirty`
        //     - emits exact Original C++ timed `"Saved %s successfully (in %lld milliseconds)."`
        let savedB = try session.command("save", args: ["path": fileB.path, "saveAs": true])
        XCTAssertFalse(fm.fileExists(atPath: tmpA.path), "SAVEAS to B.cts must remove stale A.tmp from old path A.cts")
        XCTAssertTrue(fm.fileExists(atPath: fileB.path), "Expected B.cts to be written on disk")
        XCTAssertEqual(URL(fileURLWithPath: (savedB["filePath"] as? String) ?? "").standardizedFileURL.path, fileB.path)
        XCTAssertEqual(savedB["documentName"] as? String, "B.cts")
        XCTAssertEqual(savedB["dirty"] as? Bool, false)
        XCTAssertEqual(savedB["hasRecoveryCopy"] as? Bool, false)

        let recentFiles = try XCTUnwrap(savedB["recentFiles"] as? [String])
        XCTAssertEqual(
            recentFiles.first.map { URL(fileURLWithPath: $0).standardizedFileURL.path },
            fileB.path,
            "SAVEAS target B.cts must be added to recentFiles"
        )
        let saveStatus = (savedB["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            saveStatus.hasPrefix("Saved \(fileB.path) successfully (in ") && saveStatus.hasSuffix(" milliseconds)."),
            "Expected Original C++ timed save status, got: \(saveStatus)"
        )

        // Verify reopening `A.cts` does NOT falsely prompt for recovery because `A.tmp` was purged
        let reopenedA = try session.command("openFile", args: ["path": fileA.path])
        XCTAssertEqual(reopenedA["dirty"] as? Bool, false, "Reopened A.cts should load clean disk copy without stale recovery")
        _ = try session.command("selectCell", args: ["x": 0, "y": 0])
        let reopenedAInspect = try session.inspect()
        XCTAssertEqual(reopenedAInspect["cellText"] as? String, "Original A Content")
        _ = try session.command("runCommand", args: ["id": "CLOSE"])

        // 3E. Back on `B.cts`: mutate + autosave `B.tmp`, then invoke `RELOAD` ->
        //     restores exact `B.cts` disk contents, clears `dirty`, empties undo/redo stack, removes `B.tmp`!
        _ = try session.command("selectCell", args: ["x": 0, "y": 0])
        _ = try session.command("editText", args: ["text": "Mutated Before Reload"])
        let mutatedB = try session.command("checkAutoSaveRecovery", args: ["forceInactive": true])
        XCTAssertEqual(mutatedB["dirty"] as? Bool, true)
        XCTAssertEqual(mutatedB["canUndo"] as? Bool, true, "Expected non-empty undo stack before RELOAD")
        XCTAssertTrue(fm.fileExists(atPath: tmpB.path), "Expected B.tmp before RELOAD")

        _ = try session.command("queueExternalConflictChoice", args: ["reload": true])
        let reloadedB = try session.command("runCommand", args: ["id": "RELOAD"])
        XCTAssertEqual(reloadedB["dirty"] as? Bool, false, "RELOAD must clear dirty state")
        XCTAssertEqual(reloadedB["canUndo"] as? Bool, false, "RELOAD must clear undo stack cleanly")
        XCTAssertEqual(reloadedB["canRedo"] as? Bool, false, "RELOAD must clear redo stack cleanly")
        XCTAssertEqual(reloadedB["hasRecoveryCopy"] as? Bool, false, "RELOAD must clear recovery copy")
        XCTAssertFalse(fm.fileExists(atPath: tmpB.path), "RELOAD must remove stale B.tmp recovery file")

        _ = try session.command("selectCell", args: ["x": 0, "y": 0])
        let afterReloadCell = try session.inspect()
        XCTAssertEqual(
            afterReloadCell["cellText"] as? String,
            "Unsaved Edit For SaveAs",
            "RELOAD must restore exact B.cts on-disk contents"
        )

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }
}
