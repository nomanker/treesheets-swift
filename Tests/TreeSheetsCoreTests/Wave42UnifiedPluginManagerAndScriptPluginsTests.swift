import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 42 E2E & parity regression tests covering:
/// 1. Unified `TreeSheetsPluginKit` mixed `<userDataDirectory>/plugins/` containing BOTH
///    `"kind": "transition"` (`.metal`) + legacy omitted-`"kind"` transition plugins AND
///    `"kind": "script"` (`.lobster`) command plugins, plus malformed JSON, missing script,
///    and lexical + symlink path-traversal attacks — verifying zero cross-kind false errors,
///    zero duplicate malformed-JSON diagnostics, path-traversal rejection, `RELOADPLUGINS`
///    hot-reload, dynamic `Script` menu population, and `pluginscript:<id>` / `runScriptPlugin`
///    mutating the active sheet via Lobster.
/// 2. Native macOS `Plugins…` Manager Sheet (`MANAGEPLUGINS`) accessible from both
///    `View > Hierarchy Transition > Manage Plugins…` and `Script > Manage Plugins…` (including
///    with 0 open documents), full `en` / `zh_CN` / `zh_TW` localization, `spatialGather` #1
///    default preservation, `toggleScriptPlugin` enable/disable persistence across settings
///    reload, and disabled-plugin execution blocking.
/// 3. Original C++ `A_NEW` (`NewGrid`) & `A_ENTERGRIDN` bounds (`1...256`) and cancel hygiene
///    (`"New file cancelled."` without creating a tab; `"No subgrid created."` without expanding
///    thin selections or dirtying the document).
final class Wave42UnifiedPluginManagerAndScriptPluginsTests: XCTestCase {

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

        func commandExpectingFailure(_ name: String, args: [String: Any] = [:]) throws -> String {
            let reply = try requestRaw(cmd: "command", extra: ["name": name, "args": args])
            XCTAssertEqual(reply["ok"] as? Bool, false, "Expected command '\(name)' to fail, got: \(reply)")
            return (reply["error"] as? String) ?? ""
        }

        func getMenus() throws -> [[String: Any]] {
            let reply = try request(cmd: "command", extra: ["name": "getMenus", "args": [:]])
            let result = (reply["result"] as? [String: Any]) ?? [:]
            return (result["menus"] as? [[String: Any]]) ?? []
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
            throw NSError(domain: "Wave42Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
    }

    private func findTopMenuItems(in menus: [[String: Any]], titleContains: String) -> [[String: Any]]? {
        for top in menus {
            let title = (top["title"] as? String) ?? ""
            if title == titleContains || title.contains(titleContains) {
                return top["items"] as? [[String: Any]]
            }
        }
        return nil
    }

    private func findSubmenuItems(in menus: [[String: Any]], topTitleContains: String, subTitleContains: String) -> [[String: Any]]? {
        guard let items = findTopMenuItems(in: menus, titleContains: topTitleContains) else { return nil }
        for item in items {
            let itemTitle = (item["title"] as? String) ?? ""
            if itemTitle == subTitleContains || itemTitle.contains(subTitleContains) {
                return item["items"] as? [[String: Any]]
            }
        }
        return nil
    }

    private static let sampleCustomShaderMSL = """
    fragment float4 ts_custom_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float2 uv = clamp(in.viewPos / vp, float2(0.0), float2(1.0));
        return mix(outgoingTex.sample(s, uv), incomingTex.sample(s, uv), clamp(u.timing.y, 0.0, 1.0));
    }
    """

    // MARK: - 1. Mixed Plugins Directory: Cross-Kind Isolation, Security, Hot-Reload & Lobster Execution

    func testMixedPluginsDirectoryCrossKindIsolationPathTraversalAndLobsterExecutionE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave42-mixed-plugins-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")

        // 1. OPENPLUGINSFOLDER creates README.txt documenting BOTH "kind": "transition" and "kind": "script"
        let afterOpen = try session.command("OPENPLUGINSFOLDER")
        XCTAssertEqual(afterOpen["hierarchyTransitionPluginID"] as? String, "spatialGather", "spatialGather must remain #1 default")
        let pluginsPath = try XCTUnwrap(afterOpen["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsPath, isDirectory: true)
        let readmeText = try String(contentsOf: pluginsDir.appendingPathComponent("README.txt"), encoding: .utf8)
        XCTAssertTrue(readmeText.contains("\"kind\": \"transition\""), "README.txt must document transition manifest kind")
        XCTAssertTrue(readmeText.contains("\"kind\": \"script\""), "README.txt must document script manifest kind")
        XCTAssertTrue(readmeText.contains("scriptFile"), "README.txt must document scriptFile")

        // Outside secret Lobster file for path-traversal attack vectors
        let outsideScript = tempDir.appendingPathComponent("outside_secret.lobster")
        try "import std\nts.set_status_message(\"PWNED\")\n".write(to: outsideScript, atomically: true, encoding: .utf8)

        // 2a. Explicit `"kind": "transition"` + `.metal` shader plugin
        try Self.sampleCustomShaderMSL.write(
            to: pluginsDir.appendingPathComponent("prism_slide.metal"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "transition",
          "id": "prismSlide",
          "displayName": "Prism Slide",
          "description": "Explicit transition kind plugin",
          "duration": 0.30,
          "basePreset": "spatialGather",
          "shaderFile": "prism_slide.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: pluginsDir.appendingPathComponent("prism_slide.tsplugin.json"), atomically: true, encoding: .utf8)

        // 2b. Legacy Wave 41 transition plugin with omitted `"kind"` (100% backwards compatibility)
        try """
        {
          "id": "legacyFade",
          "displayName": "Legacy Fade",
          "description": "Omitted kind defaults to transition",
          "duration": 0.22,
          "basePreset": "crossfade"
        }
        """.write(to: pluginsDir.appendingPathComponent("legacy_fade.tsplugin.json"), atomically: true, encoding: .utf8)

        // 2c. Drop-in `"kind": "script"` Lobster command plugin inside a subfolder
        let scriptSub = pluginsDir.appendingPathComponent("quick-stats", isDirectory: true)
        try fm.createDirectory(at: scriptSub, withIntermediateDirectories: true)
        let summaryScript = """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("QuickStatsRanV1")
        ts.set_status_message("Quick summary complete")
        """
        try summaryScript.write(to: scriptSub.appendingPathComponent("summary.lobster"), atomically: true, encoding: .utf8)
        let summaryManifestURL = scriptSub.appendingPathComponent("plugin.json")
        try """
        {
          "kind": "script",
          "id": "quickStats",
          "displayName": "Quick Sheet Summary",
          "description": "Inserts summary counts into the status bar",
          "scriptFile": "summary.lobster",
          "version": "1.0.0",
          "author": "Community"
        }
        """.write(to: summaryManifestURL, atomically: true, encoding: .utf8)

        // 2d. Malformed JSON manifest
        let brokenURL = pluginsDir.appendingPathComponent("broken.tsplugin.json")
        try "{ not valid json !!!".write(to: brokenURL, atomically: true, encoding: .utf8)

        // 2e. Symlink path-traversal attack manifest (`kind: script`)
        let symlinkSub = pluginsDir.appendingPathComponent("evil-symlink", isDirectory: true)
        try fm.createDirectory(at: symlinkSub, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: symlinkSub.appendingPathComponent("escaped.lobster"),
            withDestinationURL: outsideScript
        )
        try """
        {
          "kind": "script",
          "id": "evilSymlinkScript",
          "displayName": "Evil Symlink",
          "scriptFile": "escaped.lobster"
        }
        """.write(to: symlinkSub.appendingPathComponent("plugin.json"), atomically: true, encoding: .utf8)

        // 2f. Lexical path-traversal attack manifest (`kind: script`)
        let lexicalURL = pluginsDir.appendingPathComponent("evil_lexical.tsplugin.json")
        try """
        {
          "kind": "script",
          "id": "evilLexicalScript",
          "displayName": "Evil Lexical",
          "scriptFile": "../outside_secret.lobster"
        }
        """.write(to: lexicalURL, atomically: true, encoding: .utf8)

        // 2g. Missing script file manifest (`kind: script`)
        let missingURL = pluginsDir.appendingPathComponent("missing_script.tsplugin.json")
        try """
        {
          "kind": "script",
          "id": "missingScript",
          "displayName": "Missing Script",
          "scriptFile": "nonexistent.lobster"
        }
        """.write(to: missingURL, atomically: true, encoding: .utf8)

        // 3. Reload plugins and verify cross-kind isolation + security rejections + zero duplicate errors
        let afterReload = try session.command("RELOADPLUGINS")
        let transitionIDs = try XCTUnwrap(afterReload["transitionPluginIDs"] as? [String])
        XCTAssertEqual(transitionIDs.first, "spatialGather", "spatialGather must stay #1 default")
        let loadedUserTransitions = Set((afterReload["loadedUserTransitionPlugins"] as? [String]) ?? [])
        XCTAssertEqual(loadedUserTransitions, Set(["prismSlide", "legacyFade"]))

        let scriptPlugins = try XCTUnwrap(afterReload["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(scriptPlugins.count, 1, "Only the valid quickStats script plugin should load")
        XCTAssertEqual(scriptPlugins.first?["id"] as? String, "quickStats")
        XCTAssertEqual(scriptPlugins.first?["displayName"] as? String, "Quick Sheet Summary")
        XCTAssertEqual(scriptPlugins.first?["description"] as? String, "Inserts summary counts into the status bar")
        XCTAssertEqual(scriptPlugins.first?["version"] as? String, "1.0.0")
        XCTAssertEqual(scriptPlugins.first?["author"] as? String, "Community")
        XCTAssertEqual(scriptPlugins.first?["enabled"] as? Bool, true)

        let loadErrors = try XCTUnwrap(afterReload["lastPluginLoadErrors"] as? [String])
        XCTAssertEqual(loadErrors, afterReload["pluginLoadErrors"] as? [String])
        // Zero cross-kind false errors for valid plugins
        XCTAssertFalse(loadErrors.contains { $0.contains("prismSlide") || $0.contains("prism_slide") })
        XCTAssertFalse(loadErrors.contains { $0.contains("legacyFade") || $0.contains("legacy_fade") })
        XCTAssertFalse(loadErrors.contains { $0.contains("quickStats") || $0.contains("quick-stats") })
        // Exactly one malformed-JSON error for broken.tsplugin.json (no duplicate across loaders)
        XCTAssertEqual(loadErrors.filter { $0.contains("broken.tsplugin.json") }.count, 1)
        // Both symlink and lexical path traversal attacks rejected
        XCTAssertTrue(loadErrors.contains { $0.contains("evil-symlink/plugin.json") && $0.contains("path traversal rejected") })
        XCTAssertTrue(loadErrors.contains { $0.contains("evil_lexical.tsplugin.json") && $0.contains("path traversal rejected") })
        // Missing script file cleanly reported
        XCTAssertTrue(loadErrors.contains { $0.contains("missing_script.tsplugin.json") && $0.contains("nonexistent.lobster") })

        // 4. Dynamic `Script` menu includes `pluginscript:quickStats` and `MANAGEPLUGINS`
        let menus = try session.getMenus()
        let scriptMenuItems = try XCTUnwrap(findTopMenuItems(in: menus, titleContains: "Script"))
        let quickStatsMenu = try XCTUnwrap(scriptMenuItems.first { ($0["id"] as? String) == "pluginscript:quickStats" })
        XCTAssertEqual(quickStatsMenu["title"] as? String, "Quick Sheet Summary")
        XCTAssertEqual(quickStatsMenu["enabled"] as? Bool, true)
        XCTAssertEqual(
            scriptMenuItems.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["enabled"] as? Bool,
            true
        )

        // 5. Execute `pluginscript:quickStats` -> mutates active sheet via Lobster!
        let afterPluginRun = try session.command("pluginscript:quickStats", args: ["path": [0]])
        XCTAssertEqual(afterPluginRun["cellText"] as? String, "QuickStatsRanV1")
        XCTAssertEqual(afterPluginRun["statusMessage"] as? String, "Quick summary complete")

        // 6. Hot-reload: remove bad manifests, update script & manifest version -> clean 0 errors & updated execution
        try fm.removeItem(at: brokenURL)
        try fm.removeItem(at: symlinkSub)
        try fm.removeItem(at: lexicalURL)
        try fm.removeItem(at: missingURL)
        try """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("QuickStatsRanV2")
        ts.set_status_message("Quick summary v2")
        """.write(to: scriptSub.appendingPathComponent("summary.lobster"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "script",
          "id": "quickStats",
          "displayName": "Quick Sheet Summary v2",
          "description": "Updated summary script",
          "scriptFile": "summary.lobster",
          "version": "2.0.0",
          "author": "Community"
        }
        """.write(to: summaryManifestURL, atomically: true, encoding: .utf8)

        let afterHotReload = try session.command("RELOADPLUGINS")
        XCTAssertEqual(afterHotReload["lastPluginLoadErrors"] as? [String], [])
        let updatedScripts = try XCTUnwrap(afterHotReload["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(updatedScripts.first?["version"] as? String, "2.0.0")
        XCTAssertEqual(updatedScripts.first?["displayName"] as? String, "Quick Sheet Summary v2")

        let afterRunV2 = try session.command("runScriptPlugin", args: ["id": "quickStats", "path": [0]])
        XCTAssertEqual(afterRunV2["cellText"] as? String, "QuickStatsRanV2")
        XCTAssertEqual(afterRunV2["statusMessage"] as? String, "Quick summary v2")
    }

    // MARK: - 2. `MANAGEPLUGINS` Dialog Inspection, Localization & Enable/Disable Persistence Across Restart

    func testManagePluginsDialogZeroDocLocalizationAndTogglePersistenceAcrossRestartE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave42-plugin-mgr-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let pluginsDir = profileDir.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Seed 1 script plugin + 1 malformed manifest for Diagnostics section inspection
        try """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("StampedByPlugin")
        ts.set_status_message("Stamp applied")
        """.write(to: pluginsDir.appendingPathComponent("stamp.lobster"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "script",
          "id": "stampCell",
          "displayName": "Stamp Cell",
          "description": "Writes a stamp into the first cell",
          "scriptFile": "stamp.lobster",
          "version": "1.2.0",
          "author": "TreeSheets"
        }
        """.write(to: pluginsDir.appendingPathComponent("stamp.tsplugin.json"), atomically: true, encoding: .utf8)
        try "{ broken".write(to: pluginsDir.appendingPathComponent("diag_err.tsplugin.json"), atomically: true, encoding: .utf8)

        // Session 1
        do {
            let session1 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session1.stop() }

            _ = try session1.command("lang:en")

            // Close all documents -> verify MANAGEPLUGINS is enabled in BOTH menus with 0 open docs
            let closedZero = try session1.command("closeTab", args: ["allowFallback": false])
            XCTAssertEqual(closedZero["openCount"] as? Int, 0)
            let zeroMenus = try session1.getMenus()
            let zeroTransItems = try XCTUnwrap(findSubmenuItems(in: zeroMenus, topTitleContains: "View", subTitleContains: "Hierarchy Transition"))
            let zeroScriptItems = try XCTUnwrap(findTopMenuItems(in: zeroMenus, titleContains: "Script"))
            XCTAssertEqual(zeroTransItems.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["enabled"] as? Bool, true)
            XCTAssertEqual(zeroScriptItems.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["enabled"] as? Bool, true)

            // Open MANAGEPLUGINS with 0 open documents -> inspect dialog payload
            let mgrZero = try session1.command("MANAGEPLUGINS")
            let dlg0 = try XCTUnwrap(mgrZero["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlg0["kind"] as? String, "pluginManager")
            XCTAssertEqual(dlg0["title"] as? String, "Plugins")
            XCTAssertEqual(dlg0["activeTransitionPluginID"] as? String, "spatialGather")
            let transList = try XCTUnwrap(dlg0["transitionPlugins"] as? [[String: Any]])
            XCTAssertEqual(transList.first?["id"] as? String, "spatialGather")
            XCTAssertEqual(transList.first?["active"] as? Bool, true)
            XCTAssertEqual(transList.first?["durationMs"] as? Int, 400)
            let scriptList0 = try XCTUnwrap(dlg0["scriptPlugins"] as? [[String: Any]])
            XCTAssertEqual(scriptList0.count, 1)
            XCTAssertEqual(scriptList0.first?["id"] as? String, "stampCell")
            XCTAssertEqual(scriptList0.first?["canRun"] as? Bool, false, "Run button must be disabled when 0 documents are open")
            let diags = try XCTUnwrap(dlg0["diagnostics"] as? [String])
            XCTAssertEqual(diags.count, 1)
            XCTAssertTrue(diags[0].contains("diag_err.tsplugin.json"))

            // Verify zh_CN & zh_TW menu and dialog localization
            _ = try session1.command("lang:zh_CN")
            let cnState = try session1.command("inspect")
            XCTAssertEqual((cnState["activeDialog"] as? [String: Any])?["title"] as? String, "插件")
            let cnMenus = try session1.getMenus()
            let cnTrans = try XCTUnwrap(findSubmenuItems(in: cnMenus, topTitleContains: "视图", subTitleContains: "层级切换动画"))
            XCTAssertEqual(cnTrans.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["title"] as? String, "管理插件…")
            let cnScript = try XCTUnwrap(findTopMenuItems(in: cnMenus, titleContains: "脚本"))
            XCTAssertEqual(cnScript.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["title"] as? String, "管理插件…")

            _ = try session1.command("lang:zh_TW")
            let twState = try session1.command("inspect")
            XCTAssertEqual((twState["activeDialog"] as? [String: Any])?["title"] as? String, "外掛")
            let twMenus = try session1.getMenus()
            let twTrans = try XCTUnwrap(findSubmenuItems(in: twMenus, topTitleContains: "顯示方式", subTitleContains: "層級切換動畫"))
            XCTAssertEqual(twTrans.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["title"] as? String, "管理外掛…")
            let twScript = try XCTUnwrap(findTopMenuItems(in: twMenus, titleContains: "腳本"))
            XCTAssertEqual(twScript.first { ($0["id"] as? String) == "MANAGEPLUGINS" }?["title"] as? String, "管理外掛…")

            _ = try session1.command("lang:en")
            _ = try session1.command("dismissDialog")

            // Open a document -> verify `canRun == true` inside MANAGEPLUGINS
            _ = try session1.command("NEW")
            let mgrWithDoc = try session1.command("MANAGEPLUGINS")
            let dlg1 = try XCTUnwrap(mgrWithDoc["activeDialog"] as? [String: Any])
            let scriptList1 = try XCTUnwrap(dlg1["scriptPlugins"] as? [[String: Any]])
            XCTAssertEqual(scriptList1.first?["canRun"] as? Bool, true)

            // Disable `stampCell` via toggleScriptPlugin
            let toggledOff = try session1.command("toggleScriptPlugin", args: ["id": "stampCell", "enabled": false])
            XCTAssertEqual(toggledOff["disabledScriptPluginIDs"] as? [String], ["stampCell"])
            XCTAssertEqual(toggledOff["enabled"] as? Bool, false)

            // Disabled plugin disappears from Script menu and refuses execution
            let menusWhileDisabled = try session1.getMenus()
            let scriptItemsWhileDisabled = try XCTUnwrap(findTopMenuItems(in: menusWhileDisabled, titleContains: "Script"))
            XCTAssertNil(scriptItemsWhileDisabled.first { ($0["id"] as? String) == "pluginscript:stampCell" })

            let blockedViaCmd = try session1.command("pluginscript:stampCell", args: ["path": [0]])
            XCTAssertEqual(blockedViaCmd["cellText"] as? String, "", "Disabled script plugin must not mutate sheet")
            XCTAssertEqual(blockedViaCmd["statusMessage"] as? String, "Script plugin 'Stamp Cell' is disabled.")

            let rpcErr = try session1.commandExpectingFailure("runScriptPlugin", args: ["id": "stampCell"])
            XCTAssertTrue(rpcErr.contains("disabled"))
        }

        // Session 2: Verify `disabledScriptPluginIDs` persisted cleanly across settings reload!
        do {
            let session2 = try launchHeadlessSession(userDataDir: profileDir)
            defer { session2.stop() }

            let state2 = try session2.command("inspect")
            XCTAssertEqual(state2["disabledScriptPluginIDs"] as? [String], ["stampCell"])
            let scriptPlugins2 = try XCTUnwrap(state2["scriptPlugins"] as? [[String: Any]])
            XCTAssertEqual(scriptPlugins2.first?["id"] as? String, "stampCell")
            XCTAssertEqual(scriptPlugins2.first?["enabled"] as? Bool, false)

            let menus2 = try session2.getMenus()
            let scriptMenu2 = try XCTUnwrap(findTopMenuItems(in: menus2, titleContains: "Script"))
            XCTAssertNil(scriptMenu2.first { ($0["id"] as? String) == "pluginscript:stampCell" })

            // Re-enable via toggleScriptPlugin (implicit flip) -> menu updates and execution succeeds!
            let toggledOn = try session2.command("toggleScriptPlugin", args: ["id": "stampCell"])
            XCTAssertEqual(toggledOn["disabledScriptPluginIDs"] as? [String], [])
            XCTAssertEqual(toggledOn["enabled"] as? Bool, true)

            let menusReenabled = try session2.getMenus()
            let scriptMenuReenabled = try XCTUnwrap(findTopMenuItems(in: menusReenabled, titleContains: "Script"))
            XCTAssertNotNil(scriptMenuReenabled.first { ($0["id"] as? String) == "pluginscript:stampCell" })

            let ranAfterReenable = try session2.command("pluginscript:stampCell", args: ["path": [0]])
            XCTAssertEqual(ranAfterReenable["cellText"] as? String, "StampedByPlugin")
            XCTAssertEqual(ranAfterReenable["statusMessage"] as? String, "Stamp applied")
        }
    }

    // MARK: - 3. Original C++ `A_NEW` & `A_ENTERGRIDN` Bounds (`1...256`) & Cancel Hygiene

    func testNewSheetAndEnterGridNBounds1To256AndCancelHygieneE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave42-new-bounds-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")

        // 1. Cancelled `A_NEW` with 0 open tabs -> exact localized `"New file cancelled."` and 0 tabs created (`document.h:2612`)
        let closed0 = try session.command("closeTab", args: ["allowFallback": false])
        XCTAssertEqual(closed0["openCount"] as? Int, 0)
        let openedNew0 = try session.command("NEW", args: ["prompt": true])
        XCTAssertEqual((openedNew0["activeDialog"] as? [String: Any])?["kind"] as? String, "newSheet")
        XCTAssertEqual(openedNew0["openCount"] as? Int, 0)

        let cancelledNewEn = try session.command("cancelGridSizeDialog")
        XCTAssertTrue(cancelledNewEn["activeDialog"] is NSNull)
        XCTAssertEqual(cancelledNewEn["openCount"] as? Int, 0, "Cancelling A_NEW must not create a tab")
        XCTAssertEqual(cancelledNewEn["statusMessage"] as? String, "New file cancelled.")

        // Verify zh_CN & zh_TW cancel statuses for A_NEW
        _ = try session.command("lang:zh_CN")
        _ = try session.command("NEW", args: ["prompt": true])
        let cancelledNewCN = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelledNewCN["openCount"] as? Int, 0)
        XCTAssertEqual(cancelledNewCN["statusMessage"] as? String, "已取消新建文件。")

        _ = try session.command("lang:zh_TW")
        _ = try session.command("NEW", args: ["prompt": true])
        let cancelledNewTW = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelledNewTW["openCount"] as? Int, 0)
        XCTAssertEqual(cancelledNewTW["statusMessage"] as? String, "已取消新建檔案。")
        _ = try session.command("lang:en")

        // 2. `A_NEW` upper/lower bounds (`1...256`) validation + row/column auto-sync up to 256
        _ = try session.command("NEW", args: ["prompt": true])
        let synced256 = try session.command("editGridSizeDialog", args: ["rows": "256"])
        let dlg256 = try XCTUnwrap(synced256["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg256["rows"] as? String, "256")
        XCTAssertEqual(dlg256["columns"] as? String, "256", "Rows->Columns auto-sync must accept 256")

        // Out-of-bounds 257 must NOT auto-sync columns and must fail submission without creating a tab
        let edited257 = try session.command("editGridSizeDialog", args: ["rows": "257"])
        let dlg257 = try XCTUnwrap(edited257["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg257["columns"] as? String, "256", "Out-of-bounds 257 must not overwrite auto-synced columns")
        _ = try session.commandExpectingFailure("submitGridSizeDialog")
        let stillZero = try session.command("inspect")
        XCTAssertEqual(stillZero["openCount"] as? Int, 0, "Failed out-of-bounds submit must not create a tab")

        // Out-of-bounds 0 and negative values rejected cleanly
        _ = try session.command("editGridSizeDialog", args: ["rows": "0", "columns": "10"])
        _ = try session.commandExpectingFailure("submitGridSizeDialog")
        _ = try session.command("editGridSizeDialog", args: ["rows": "-3", "columns": "10"])
        _ = try session.commandExpectingFailure("submitGridSizeDialog")

        // Valid 256x1 and 1x256 sheets succeed cleanly!
        _ = try session.command("editGridSizeDialog", args: ["rows": "256", "columns": "1"])
        let createdTall = try session.command("submitGridSizeDialog")
        XCTAssertTrue(createdTall["activeDialog"] is NSNull)
        XCTAssertEqual(createdTall["openCount"] as? Int, 1)
        XCTAssertEqual(createdTall["rootCols"] as? Int, 1)
        XCTAssertEqual(createdTall["rootRows"] as? Int, 256)

        let createdWide = try session.command("NEW", args: ["rows": 1, "columns": 256])
        XCTAssertEqual(createdWide["openCount"] as? Int, 2)
        XCTAssertEqual(createdWide["rootCols"] as? Int, 256)
        XCTAssertEqual(createdWide["rootRows"] as? Int, 1)

        // Direct `NEW` out-of-bounds rejected
        _ = try session.commandExpectingFailure("NEW", args: ["rows": 257, "columns": 5])
        _ = try session.commandExpectingFailure("NEW", args: ["rows": 5, "columns": 257])
        _ = try session.commandExpectingFailure("NEW", args: ["rows": 0, "columns": 5])

        // 3. `A_ENTERGRIDN` cancelled on thin selection -> `"No subgrid created."`, zero expansion, clean document (`document.h:3325`)
        _ = try session.command("NEW", args: ["rows": 3, "columns": 3])
        let cleanFile = tempDir.appendingPathComponent("clean_subgrid.cts")
        _ = try session.command("saveFile", args: ["path": cleanFile.path])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 1, "w": 1, "h": 0])

        let openSub = try session.command("ENTERGRIDN")
        XCTAssertEqual((openSub["activeDialog"] as? [String: Any])?["kind"] as? String, "newSubgrid")
        XCTAssertEqual(openSub["rootRows"] as? Int, 3, "Opening ENTERGRIDN must not expand thin selection")
        XCTAssertEqual(openSub["dirty"] as? Bool, false)

        let cancelSubEn = try session.command("cancelGridSizeDialog")
        XCTAssertTrue(cancelSubEn["activeDialog"] is NSNull)
        XCTAssertEqual(cancelSubEn["statusMessage"] as? String, "No subgrid created.")
        XCTAssertEqual(cancelSubEn["rootRows"] as? Int, 3, "Cancelling ENTERGRIDN must not expand thin selection")
        XCTAssertEqual(cancelSubEn["dirty"] as? Bool, false, "Cancelling ENTERGRIDN must not dirty the document")

        // Verify zh_CN & zh_TW cancel statuses for ENTERGRIDN on thin selection
        _ = try session.command("lang:zh_CN")
        _ = try session.command("ENTERGRIDN")
        let cancelSubCN = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelSubCN["statusMessage"] as? String, "未创建子网格。")
        XCTAssertEqual(cancelSubCN["rootRows"] as? Int, 3)
        XCTAssertEqual(cancelSubCN["dirty"] as? Bool, false)

        _ = try session.command("lang:zh_TW")
        _ = try session.command("ENTERGRIDN")
        let cancelSubTW = try session.command("cancelGridSizeDialog")
        XCTAssertEqual(cancelSubTW["statusMessage"] as? String, "未建立子網格。")
        XCTAssertEqual(cancelSubTW["rootRows"] as? Int, 3)
        XCTAssertEqual(cancelSubTW["dirty"] as? Bool, false)
        _ = try session.command("lang:en")

        // 4. `A_ENTERGRIDN` bounds (`1...256`): reject 257 without dirtying, accept 2x256 cleanly
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("ENTERGRIDN")
        _ = try session.command("editGridSizeDialog", args: ["rows": "2", "columns": "257"])
        _ = try session.commandExpectingFailure("submitGridSizeDialog")
        let stillClean = try session.command("inspect")
        XCTAssertEqual(stillClean["dirty"] as? Bool, false, "Rejected out-of-bounds ENTERGRIDN must not dirty document")

        _ = try session.command("editGridSizeDialog", args: ["rows": "2", "columns": "256"])
        let createdSub256 = try session.command("submitGridSizeDialog")
        XCTAssertTrue(createdSub256["activeDialog"] is NSNull)
        XCTAssertEqual(createdSub256["selectedPath"] as? [Int], [0, 0])
        XCTAssertEqual((createdSub256["gridColWidths"] as? [Int])?.count, 256)
    }

    // MARK: - 4. Script Plugin Hygiene: Duplicate IDs, Non-.lobster Rejection, Unsupported Kind & Resilient Settings

    func testScriptPluginDuplicateIDNonLobsterUnsupportedKindAndResilientSettingsE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave42-hygiene-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let pluginsDir = profileDir.appendingPathComponent("plugins", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Seed preferences.json with corrupted `disabledScriptPluginIDs` (wrong type) alongside valid sibling setting
        let prefsJSON = """
        {
          "showToolbar": false,
          "disabledScriptPluginIDs": "not-an-array",
          "hierarchyTransitionPluginID": "spatialGather"
        }
        """
        try prefsJSON.write(to: profileDir.appendingPathComponent("preferences.json"), atomically: true, encoding: .utf8)

        // Two script plugins with the same ID ("dupId"), one non-.lobster scriptFile, one unsupported kind
        try "import std\nts.set_status_message(\"First\")\n".write(
            to: pluginsDir.appendingPathComponent("first.lobster"),
            atomically: true,
            encoding: .utf8
        )
        try "echo nope\n".write(
            to: pluginsDir.appendingPathComponent("shell.sh"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "script",
          "id": "dupId",
          "displayName": "First Dup",
          "scriptFile": "first.lobster"
        }
        """.write(to: pluginsDir.appendingPathComponent("01_dup.tsplugin.json"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "script",
          "id": "dupId",
          "displayName": "Second Dup",
          "scriptFile": "first.lobster"
        }
        """.write(to: pluginsDir.appendingPathComponent("02_dup.tsplugin.json"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "script",
          "id": "badExt",
          "displayName": "Bad Extension",
          "scriptFile": "shell.sh"
        }
        """.write(to: pluginsDir.appendingPathComponent("03_bad_ext.tsplugin.json"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "widget",
          "id": "unknownKind",
          "displayName": "Unknown Kind"
        }
        """.write(to: pluginsDir.appendingPathComponent("04_unknown_kind.tsplugin.json"), atomically: true, encoding: .utf8)

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        let state = try session.command("inspect")
        // Resilient loader preserved valid sibling setting (`showToolbar == false`) and fell back `disabledScriptPluginIDs` to `[]`
        XCTAssertEqual((state["preferences"] as? [String: Bool])?["SHOWTBAR"], false)
        XCTAssertEqual(state["disabledScriptPluginIDs"] as? [String], [])
        XCTAssertEqual(state["hierarchyTransitionPluginID"] as? String, "spatialGather")

        let scripts = try XCTUnwrap(state["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(scripts.count, 1, "First valid dupId plugin must load while duplicate & invalid peers are rejected")
        XCTAssertEqual(scripts.first?["displayName"] as? String, "First Dup")

        let errors = try XCTUnwrap(state["lastPluginLoadErrors"] as? [String])
        XCTAssertTrue(errors.contains { $0.contains("02_dup.tsplugin.json") && $0.contains("duplicate script plugin ID") })
        XCTAssertTrue(errors.contains { $0.contains("03_bad_ext.tsplugin.json") && $0.contains(".lobster") })
        XCTAssertTrue(errors.contains { $0.contains("04_unknown_kind.tsplugin.json") && $0.contains("unsupported plugin kind") })
    }
}
