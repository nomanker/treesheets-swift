import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 43 E2E tests covering:
/// 1. Drop-in `"kind": "theme"` color-palette plugins with zero cross-kind false errors across all 3 loaders
///    (`transition` + `script` + `theme`), `#RRGGBB` -> `0xBBGGRR` conversion, partial-override inheritance,
///    built-in theme ID protection, invalid-hex diagnostics, 3 curated built-ins (`classic`, `warmPaper`,
///    `nordicSlate`) without altering fresh defaults, `theme:<id>` + `RESETTHEMECOLORS`, and persistence across restart.
/// 2. 1-click `INSTALLSTARTERPLUGINS` creating all 3 ready-to-edit starter sample bundles inside
///    `<userDataDirectory>/plugins/starter-examples/` non-destructively (preserving user edits on re-run),
///    reloading them live with 0 errors, executing `starterWordCount` Lobster script, activating `starterRipple`
///    transition, and applying `starterSolarizedPaper` theme.
/// 3. Configurable hierarchy transition duration scale (`setTransitionDurationScale` + clamping + resilient
///    `preferences.json` reload) & `en` / `zh_CN` / `zh_TW` localization parity.
final class Wave43ThemePluginsAndStarterInstallerE2ETests: XCTestCase {

    // MARK: - Headless App Session Helper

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
                throw NSError(domain: "AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
            }
            return reply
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

    private func launchHeadlessSession(userDataDir: URL) throws -> RunningWorkbenchSession {
        let appURL = try builtAppBinaryURL()
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointFile = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = appURL
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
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
            throw NSError(domain: "Wave43Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
    }

    // MARK: - 1. Drop-In `"kind": "theme"` Plugins, CSS Hex -> 0xBBGGRR, Built-Ins & Persistence

    func testThemePluginsDiscoveryHexConversionCrossKindIsolationAndPersistenceE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave43-themes-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let pluginsDir = profileDir.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Seed mixed plugins directory: transition + script + 2 valid themes (full & partial) + invalid hex + reserved ID
        try """
        {
          "kind": "transition",
          "id": "softSlide",
          "displayName": "Soft Slide",
          "basePreset": "crossfade"
        }
        """.write(to: pluginsDir.appendingPathComponent("soft_slide.tsplugin.json"), atomically: true, encoding: .utf8)

        try "import std\nts.set_status_message(\"ok\")\n".write(
            to: pluginsDir.appendingPathComponent("ping.lobster"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "script",
          "id": "pingScript",
          "displayName": "Ping Script",
          "scriptFile": "ping.lobster"
        }
        """.write(to: pluginsDir.appendingPathComponent("ping.tsplugin.json"), atomically: true, encoding: .utf8)

        // Full 9-color drop-in theme plugin
        try """
        {
          "kind": "theme",
          "id": "solarizedPaper",
          "displayName": "Solarized Paper",
          "description": "Warm eye-friendly palette for long writing sessions",
          "version": "1.0.0",
          "author": "Community",
          "colors": {
            "cursorColor": "#1d4ed8",
            "hoverShadowColor": "#93a1a1",
            "searchColor": "#dc322f",
            "linkColor": "#268bd2",
            "operationColor": "#eee8d5",
            "varAssignColor": "#f4ecd8",
            "varReadColor": "#e3f2fd",
            "viewColor": "#e8f5e9",
            "customColor": "#b58900"
          }
        }
        """.write(to: pluginsDir.appendingPathComponent("solarized_paper.tsplugin.json"), atomically: true, encoding: .utf8)

        // Partial override theme (only cursorColor & linkColor -> remaining 7 keys must preserve Classic defaults!)
        try """
        {
          "kind": "theme",
          "id": "partialInk",
          "displayName": "Partial Ink",
          "colors": {
            "cursorColor": "#123456",
            "linkColor": "#abcdef"
          }
        }
        """.write(to: pluginsDir.appendingPathComponent("partial_ink.tsplugin.json"), atomically: true, encoding: .utf8)

        // Invalid hex color theme + reserved built-in ID theme
        try """
        {
          "kind": "theme",
          "id": "badHexTheme",
          "displayName": "Bad Hex",
          "colors": {
            "cursorColor": "#zzzzzz"
          }
        }
        """.write(to: pluginsDir.appendingPathComponent("bad_hex.tsplugin.json"), atomically: true, encoding: .utf8)

        try """
        {
          "kind": "theme",
          "id": "warmPaper",
          "displayName": "Hijacked Warm Paper",
          "colors": {
            "cursorColor": "#ff0000"
          }
        }
        """.write(to: pluginsDir.appendingPathComponent("hijack_builtin.tsplugin.json"), atomically: true, encoding: .utf8)

        // Session 1
        do {
            let session1 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session1.stop() }
            _ = try session1.command("lang:en")

            let initial = try session1.command("inspect")
            // Fresh defaults MUST remain exact Classic C++ system.h defaults + spatialGather #1!
            XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "spatialGather")
            XCTAssertEqual(initial["activeThemePluginID"] as? String, "classic")
            let initialColors = try XCTUnwrap(initial["viewColors"] as? [String: Int])
            XCTAssertEqual(initialColors["cursorColor"], Int(TreeSheetsConstants.defaultCursorColor))
            XCTAssertEqual(initialColors["linkColor"], Int(TreeSheetsConstants.defaultLinkColor))
            XCTAssertEqual(initialColors["searchColor"], Int(TreeSheetsConstants.defaultSearchColor))

            // Zero cross-kind false errors for valid transition, script, and theme plugins!
            let loadErrors = try XCTUnwrap(initial["lastPluginLoadErrors"] as? [String])
            XCTAssertFalse(loadErrors.contains { $0.contains("softSlide") || $0.contains("soft_slide") })
            XCTAssertFalse(loadErrors.contains { $0.contains("pingScript") || $0.contains("ping.tsplugin") })
            XCTAssertFalse(loadErrors.contains { $0.contains("solarizedPaper") || $0.contains("solarized_paper") })
            XCTAssertFalse(loadErrors.contains { $0.contains("partialInk") || $0.contains("partial_ink") })
            XCTAssertTrue(loadErrors.contains { $0.contains("bad_hex.tsplugin.json") && $0.contains("invalid hex color") })
            XCTAssertTrue(loadErrors.contains { $0.contains("hijack_builtin.tsplugin.json") && $0.contains("reserved for a built-in") })

            let userThemes = try XCTUnwrap(initial["loadedUserThemePlugins"] as? [String])
            XCTAssertEqual(Set(userThemes), Set(["solarizedPaper", "partialInk"]))

            // Verify README.txt documents all 3 kinds
            let openedFolder = try session1.command("OPENPLUGINSFOLDER")
            let pluginsPath = try XCTUnwrap(openedFolder["pluginsDirectory"] as? String)
            let readme = try String(
                contentsOf: URL(fileURLWithPath: pluginsPath).appendingPathComponent("README.txt"),
                encoding: .utf8
            )
            XCTAssertTrue(readme.contains("\"kind\": \"transition\""))
            XCTAssertTrue(readme.contains("\"kind\": \"script\""))
            XCTAssertTrue(readme.contains("\"kind\": \"theme\""))

            // Apply built-in `warmPaper` and verify colors change
            let afterWarm = try session1.command("theme:warmPaper")
            XCTAssertEqual(afterWarm["activeThemePluginID"] as? String, "warmPaper")
            XCTAssertEqual(afterWarm["statusMessage"] as? String, "Theme applied: Warm Paper")
            let warmColors = try XCTUnwrap(afterWarm["viewColors"] as? [String: Int])
            XCTAssertEqual(warmColors["cursorColor"], Int(TreeSheetsColor.fromCSSHex("#b45309")!))

            // Apply partial user theme `partialInk` -> verify `#123456` -> `0x563412` (0xBBGGRR!) & Classic fallback!
            let afterPartial = try session1.command("theme:partialInk")
            XCTAssertEqual(afterPartial["activeThemePluginID"] as? String, "partialInk")
            let partialColors = try XCTUnwrap(afterPartial["viewColors"] as? [String: Int])
            XCTAssertEqual(partialColors["cursorColor"], 0x563412, "#123456 must map to exact 0xBBGGRR 0x563412")
            XCTAssertEqual(partialColors["linkColor"], 0xefcdab, "#abcdef must map to exact 0xBBGGRR 0xefcdab")
            XCTAssertEqual(partialColors["searchColor"], Int(TreeSheetsConstants.defaultSearchColor), "Omitted key must preserve Classic default")
            XCTAssertEqual(partialColors["operationColor"], Int(TreeSheetsConstants.defaultOperationColor))
            XCTAssertEqual(partialColors["customColor"], Int(TreeSheetsConstants.defaultCustomColor))

            // Apply full drop-in theme `solarizedPaper` -> verify exact BGR conversion on all 9 keys
            let afterSolarized = try session1.command("theme:solarizedPaper")
            XCTAssertEqual(afterSolarized["activeThemePluginID"] as? String, "solarizedPaper")
            XCTAssertEqual(afterSolarized["statusMessage"] as? String, "Theme applied: Solarized Paper")
            let solColors = try XCTUnwrap(afterSolarized["viewColors"] as? [String: Int])
            XCTAssertEqual(solColors["cursorColor"], 0xd84e1d)      // #1d4ed8 -> 0xBBGGRR
            XCTAssertEqual(solColors["hoverShadowColor"], 0xa1a193) // #93a1a1
            XCTAssertEqual(solColors["searchColor"], 0x2f32dc)      // #dc322f
            XCTAssertEqual(solColors["linkColor"], 0xd28b26)        // #268bd2
            XCTAssertEqual(solColors["operationColor"], 0xd5e8ee)   // #eee8d5
            XCTAssertEqual(solColors["varAssignColor"], 0xd8ecf4)   // #f4ecd8
            XCTAssertEqual(solColors["varReadColor"], 0xfdf2e3)     // #e3f2fd
            XCTAssertEqual(solColors["viewColor"], 0xe9f5e8)        // #e8f5e9
            XCTAssertEqual(solColors["customColor"], 0x0089b5)      // #b58900
        }

        // Session 2: Verify applied user theme colors persisted across restart, then reset cleanly to Classic!
        do {
            let session2 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session2.stop() }
            _ = try session2.command("lang:en")

            let restored = try session2.command("inspect")
            XCTAssertEqual(restored["activeThemePluginID"] as? String, "solarizedPaper")
            let restoredColors = try XCTUnwrap(restored["viewColors"] as? [String: Int])
            XCTAssertEqual(restoredColors["cursorColor"], 0xd84e1d)
            XCTAssertEqual(restoredColors["customColor"], 0x0089b5)

            let reset = try session2.command("resetThemeColors")
            XCTAssertEqual(reset["activeThemePluginID"] as? String, "classic")
            XCTAssertEqual(reset["statusMessage"] as? String, "Theme reset to Classic TreeSheets.")
            let classicColors = try XCTUnwrap(reset["viewColors"] as? [String: Int])
            XCTAssertEqual(classicColors["cursorColor"], Int(TreeSheetsConstants.defaultCursorColor))
            XCTAssertEqual(classicColors["hoverShadowColor"], Int(TreeSheetsConstants.defaultHoverShadowColor))
            XCTAssertEqual(classicColors["searchColor"], Int(TreeSheetsConstants.defaultSearchColor))
            XCTAssertEqual(classicColors["linkColor"], Int(TreeSheetsConstants.defaultLinkColor))
            XCTAssertEqual(classicColors["operationColor"], Int(TreeSheetsConstants.defaultOperationColor))
            XCTAssertEqual(classicColors["varAssignColor"], Int(TreeSheetsConstants.defaultVarAssignColor))
            XCTAssertEqual(classicColors["varReadColor"], Int(TreeSheetsConstants.defaultVarReadColor))
            XCTAssertEqual(classicColors["viewColor"], Int(TreeSheetsConstants.defaultViewColor))
            XCTAssertEqual(classicColors["customColor"], Int(TreeSheetsConstants.defaultCustomColor))
        }
    }

    // MARK: - 2. `INSTALLSTARTERPLUGINS` Non-Destructive Install, Live Reload & Full 3-Kind Execution

    func testInstallStarterPluginsNonDestructiveLiveReloadAndExecutionE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave43-starter-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }
        _ = try session.command("lang:en")

        // 1. Run 1-click `INSTALLSTARTERPLUGINS`
        let installed = try session.command("INSTALLSTARTERPLUGINS")
        XCTAssertEqual(installed["statusMessage"] as? String, "Starter sample plugins installed.")
        XCTAssertEqual(installed["lastPluginLoadErrors"] as? [String], [], "Starter samples must load with 0 errors")
        XCTAssertEqual(installed["hierarchyTransitionPluginID"] as? String, "spatialGather", "spatialGather must remain #1 default")

        let created = try XCTUnwrap(installed["starterCreatedFiles"] as? [String])
        XCTAssertEqual(created.count, 5, "Should create 5 starter files across 3 bundles")
        XCTAssertEqual(installed["starterSkippedFiles"] as? [String], [])

        // Verify all 3 starter plugins loaded live immediately
        let userTransitions = try XCTUnwrap(installed["loadedUserTransitionPlugins"] as? [String])
        XCTAssertTrue(userTransitions.contains("starterRipple"))

        let scripts = try XCTUnwrap(installed["scriptPlugins"] as? [[String: Any]])
        XCTAssertTrue(scripts.contains { ($0["id"] as? String) == "starterWordCount" })

        let userThemes = try XCTUnwrap(installed["loadedUserThemePlugins"] as? [String])
        XCTAssertTrue(userThemes.contains("starterSolarizedPaper"))

        // 2. Open a fresh 2x2 sheet, populate cells, and execute starter `wordcount.lobster` script plugin!
        _ = try session.command("NEW", args: ["rows": 2, "columns": 2])
        _ = try session.command("setCellText", args: ["path": [0], "text": "Hello TreeSheets world"])
        _ = try session.command("setCellText", args: ["path": [1], "text": "Metal GPU plugins"])
        let afterWordCount = try session.command("pluginscript:starterWordCount")
        XCTAssertEqual(
            afterWordCount["statusMessage"] as? String,
            "Sheet word count: 6 word(s) across 2 cell(s)"
        )

        // 3. Switch to starter Metal transition (`starterRipple`) and apply starter theme (`starterSolarizedPaper`)
        let afterTransition = try session.command("transition:starterRipple")
        XCTAssertEqual(afterTransition["hierarchyTransitionPluginID"] as? String, "starterRipple")

        let afterTheme = try session.command("theme:starterSolarizedPaper")
        XCTAssertEqual(afterTheme["activeThemePluginID"] as? String, "starterSolarizedPaper")

        // 4. Customize one starter file on disk, then re-run `INSTALLSTARTERPLUGINS` -> MUST NOT overwrite user edit!
        let pluginsPath = try XCTUnwrap(installed["pluginsDirectory"] as? String)
        let customScriptURL = URL(fileURLWithPath: pluginsPath)
            .appendingPathComponent("starter-examples/starter-wordcount-script/wordcount.lobster")
        let customMarker = "// USER CUSTOMIZED WORDCOUNT\nimport std\nts.set_status_message(\"Custom WordCount Preserved!\")\n"
        try customMarker.write(to: customScriptURL, atomically: true, encoding: .utf8)

        let reinstalled = try session.command("INSTALLSTARTERPLUGINS")
        XCTAssertEqual(reinstalled["starterCreatedFiles"] as? [String], [], "No files should be overwritten on re-install")
        XCTAssertEqual((reinstalled["starterSkippedFiles"] as? [String])?.count, 5)
        let readBack = try String(contentsOf: customScriptURL, encoding: .utf8)
        XCTAssertEqual(readBack, customMarker, "User edits in starter-examples must never be overwritten")

        let afterCustomRun = try session.command("pluginscript:starterWordCount")
        XCTAssertEqual(afterCustomRun["statusMessage"] as? String, "Custom WordCount Preserved!")
    }

    // MARK: - 3. Transition Speed Persistence, Resilient Fallback & `zh_CN` / `zh_TW` Localization

    func testTransitionDurationScalePersistenceAndChineseLocalizationE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave43-speed-l10n-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Seed corrupted `hierarchyTransitionDurationScale` alongside valid setting -> resilient fallback to 1.0
        try """
        {
          "showStatusBar": false,
          "hierarchyTransitionDurationScale": "invalid-speed"
        }
        """.write(to: profileDir.appendingPathComponent("preferences.json"), atomically: true, encoding: .utf8)

        // Session 1
        do {
            let session1 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session1.stop() }
            _ = try session1.command("lang:en")

            let initial = try session1.command("inspect")
            XCTAssertEqual((initial["preferences"] as? [String: Bool])?["SHOWSBAR"], false)
            XCTAssertEqual(try XCTUnwrap(initial["hierarchyTransitionDurationScale"] as? Double), 1.0, accuracy: 0.0001)

            // Set Cinematic (1.45x) via RPC and inspect `MANAGEPLUGINS` effectiveDurationMs
            let cinematic = try session1.command("setTransitionDurationScale", args: ["preset": "cinematic"])
            XCTAssertEqual(try XCTUnwrap(cinematic["hierarchyTransitionDurationScale"] as? Double), 1.45, accuracy: 0.0001)
            XCTAssertEqual(cinematic["statusMessage"] as? String, "Transition Speed: Cinematic")

            let mgr = try session1.command("MANAGEPLUGINS")
            let dlg = try XCTUnwrap(mgr["activeDialog"] as? [String: Any])
            XCTAssertEqual(try XCTUnwrap(dlg["hierarchyTransitionDurationScale"] as? Double), 1.45, accuracy: 0.0001)
            let trans = try XCTUnwrap(dlg["transitionPlugins"] as? [[String: Any]])
            XCTAssertEqual(trans.first?["id"] as? String, "spatialGather")
            XCTAssertEqual(trans.first?["durationMs"] as? Int, 400)
            XCTAssertEqual(trans.first?["effectiveDurationMs"] as? Int, 580)

            // Verify clamping via numeric RPC (0.05 -> 0.4, 8.0 -> 2.5), then persist Fast (0.65)
            let clampedLow = try session1.command("setTransitionDurationScale", args: ["scale": 0.05])
            XCTAssertEqual(try XCTUnwrap(clampedLow["hierarchyTransitionDurationScale"] as? Double), 0.4, accuracy: 0.0001)
            let clampedHigh = try session1.command("setTransitionDurationScale", args: ["scale": 8.0])
            XCTAssertEqual(try XCTUnwrap(clampedHigh["hierarchyTransitionDurationScale"] as? Double), 2.5, accuracy: 0.0001)

            let fast = try session1.command("setTransitionDurationScale", args: ["scale": 0.65])
            XCTAssertEqual(try XCTUnwrap(fast["hierarchyTransitionDurationScale"] as? Double), 0.65, accuracy: 0.0001)

            // Verify `zh_CN` localization for speed, built-in themes, reset, and starter installer
            _ = try session1.command("lang:zh_CN")
            let cnSpeed = try session1.command("setTransitionDurationScale", args: ["preset": "fast"])
            XCTAssertEqual(cnSpeed["statusMessage"] as? String, "切换速度: 快速")

            let cnTheme = try session1.command("theme:warmPaper")
            XCTAssertEqual(cnTheme["statusMessage"] as? String, "已应用主题：暖纸阅读")
            let cnThemes = try XCTUnwrap(cnTheme["themePlugins"] as? [[String: Any]])
            XCTAssertEqual(cnThemes.first { ($0["id"] as? String) == "classic" }?["displayName"] as? String, "经典 TreeSheets")
            XCTAssertEqual(cnThemes.first { ($0["id"] as? String) == "warmPaper" }?["displayName"] as? String, "暖纸阅读")
            XCTAssertEqual(cnThemes.first { ($0["id"] as? String) == "nordicSlate" }?["displayName"] as? String, "北欧深蓝")

            let cnReset = try session1.command("RESETTHEMECOLORS")
            XCTAssertEqual(cnReset["statusMessage"] as? String, "已重置为经典 TreeSheets 配色。")

            let cnStarter = try session1.command("INSTALLSTARTERPLUGINS")
            XCTAssertEqual(cnStarter["statusMessage"] as? String, "已安装入门示例插件。")

            // Verify `zh_TW` localization for speed, built-in themes, reset, and starter installer
            _ = try session1.command("lang:zh_TW")
            let twSpeed = try session1.command("setTransitionDurationScale", args: ["preset": "cinematic"])
            XCTAssertEqual(twSpeed["statusMessage"] as? String, "切換速度: 電影級")

            let twTheme = try session1.command("theme:nordicSlate")
            XCTAssertEqual(twTheme["statusMessage"] as? String, "已套用主題：北歐深藍")
            let twThemes = try XCTUnwrap(twTheme["themePlugins"] as? [[String: Any]])
            XCTAssertEqual(twThemes.first { ($0["id"] as? String) == "classic" }?["displayName"] as? String, "經典 TreeSheets")
            XCTAssertEqual(twThemes.first { ($0["id"] as? String) == "warmPaper" }?["displayName"] as? String, "暖紙閱讀")
            XCTAssertEqual(twThemes.first { ($0["id"] as? String) == "nordicSlate" }?["displayName"] as? String, "北歐深藍")

            let twReset = try session1.command("RESETTHEMECOLORS")
            XCTAssertEqual(twReset["statusMessage"] as? String, "已重設為經典 TreeSheets 配色。")

            let twStarter = try session1.command("INSTALLSTARTERPLUGINS")
            XCTAssertEqual(twStarter["statusMessage"] as? String, "已安裝入門範例外掛。")

            // Persist 0.65x before exit
            _ = try session1.command("setTransitionDurationScale", args: ["scale": 0.65])
        }

        // Session 2: Verify `0.65` persisted cleanly across restart!
        do {
            let session2 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session2.stop() }
            let state2 = try session2.command("inspect")
            XCTAssertEqual(try XCTUnwrap(state2["hierarchyTransitionDurationScale"] as? Double), 0.65, accuracy: 0.0001)
            XCTAssertEqual(state2["hierarchyTransitionPluginID"] as? String, "spatialGather")
        }
    }
}
