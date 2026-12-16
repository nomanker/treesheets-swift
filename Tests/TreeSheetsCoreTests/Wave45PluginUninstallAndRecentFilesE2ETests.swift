import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 45 E2E tests covering:
/// 1. Safe sandboxed user plugin uninstall (transition with active fallback to `spatialGather`, script with
///    `disabledScriptPluginIDs` cleanup & `Script` menu removal, theme plugin, standalone top-level manifest
///    + unshared sibling `.metal`, shared-shader preservation) and Reveal in Finder manifest URL tracking.
/// 2. Security rejections: refusing built-in transition & theme uninstalls, refusing deletion of `plugins/`
///    itself, rejecting paths outside `plugins/`, and rejecting symlinks escaping `plugins/`.
/// 3. Live non-destructive `previewTransitionPlugin` headless E2E validation (`spatialGather`, `radialIris`,
///    custom user transition, and `none` no-op).
/// 4. Recent Files hygiene: missing-file automatic pruning on `Open Recent` menu open (preserving Wave 14
///    canonical symlink deduplication), localized `"Clear Menu"` (`CLEARRECENT`) enabled/disabled state &
///    persistence, and full `zh_CN` / `zh_TW` localization parity for all Wave 45 strings.
final class Wave45PluginUninstallAndRecentFilesE2ETests: XCTestCase {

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

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            try requestRaw(cmd: "command", extra: ["name": name, "args": args])
        }

        func getMenus() throws -> [[String: Any]] {
            let result = try command("getMenus")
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

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave45PluginUninstallAndRecentFilesE2ETests.self).bundleURL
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

    private func launchHeadlessSession(configDir: URL, extraArgs: [String] = []) throws -> RunningWorkbenchSession {
        let exe = try appExecutableURL()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let endpointFile = configDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ] + extraArgs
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
            throw NSError(domain: "Wave45E2E", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless TreeSheetsApp"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
    }

    private func writeMinimalCTS(at url: URL, text: String) throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].text = text
        sheet.root.grid?.cells[1].text = "Detail"
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
        try TreeSheetsCTS.writeCTS(sheet).write(to: url)
    }

    private func findMenu(titled title: String, in menus: [[String: Any]]) -> [String: Any]? {
        menus.first { ($0["title"] as? String) == title }
    }

    private func findSubmenu(titled title: String, in items: [[String: Any]]) -> [String: Any]? {
        items.first { ($0["title"] as? String) == title }
    }

    private func findItem(id: String, in items: [[String: Any]]) -> [String: Any]? {
        items.first { ($0["id"] as? String) == id }
    }

    private static let minimalShaderMSL: String = """
    fragment float4 ts_custom_transition_fragment(
        TransitionVaryings in [[stage_in]],
        constant TransitionCompositeUniforms &u [[buffer(0)]],
        texture2d<float> outgoingTex [[texture(0)]],
        texture2d<float> incomingTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
        float t = clamp(u.timing.x, 0.0, 1.0);
        float4 a = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
        float4 b = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
        return float4(mix(a.rgb, b.rgb, t), 1.0);
    }
    """

    // MARK: - 1. Safe User Plugin Uninstall, Reveal, Fallback & Live Preview E2E

    func testUserPluginUninstallRevealActiveFallbackAndLivePreviewE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave45-uninstall-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let ctsURL = tempDir.appendingPathComponent("workspace.cts")
        try writeMinimalCTS(at: ctsURL, text: "Wave45 Root")

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("openFile", args: ["path": ctsURL.path])

        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let fm = FileManager.default

        // 1a. Install starter samples (3 subfolder plugins under `plugins/starter-examples/`)
        let afterStarters = try session.command("installStarterPlugins")
        XCTAssertEqual((afterStarters["loadedUserTransitionPlugins"] as? [String]) ?? [], ["starterRipple"])
        XCTAssertEqual((afterStarters["loadedUserThemePlugins"] as? [String]) ?? [], ["starterSolarizedPaper"])

        // 1b. Verify manifest URL tracking for user plugins vs built-ins (`nil`/NSNull)
        let rippleURLRes = try session.command("userPluginManifestURL", args: ["kind": "transition", "id": "starterRipple"])
        let rippleManifestPath = try XCTUnwrap(rippleURLRes["manifestURL"] as? String)
        XCTAssertTrue(rippleManifestPath.hasSuffix("starter-examples/starter-ripple-transition/manifest.tsplugin.json"))

        let builtInURLRes = try session.command("userPluginManifestURL", args: ["kind": "transition", "id": "spatialGather"])
        XCTAssertTrue(builtInURLRes["manifestURL"] is NSNull)

        let scriptURLRes = try session.command("userPluginManifestURL", args: ["kind": "script", "id": "starterWordCount"])
        let scriptManifestPath = try XCTUnwrap(scriptURLRes["manifestURL"] as? String)
        XCTAssertTrue(scriptManifestPath.hasSuffix("starter-examples/starter-wordcount-script/manifest.tsplugin.json"))

        let themeURLRes = try session.command("userPluginManifestURL", args: ["kind": "theme", "id": "starterSolarizedPaper"])
        let themeManifestPath = try XCTUnwrap(themeURLRes["manifestURL"] as? String)
        XCTAssertTrue(themeManifestPath.hasSuffix("starter-examples/starter-warm-theme/manifest.tsplugin.json"))

        let builtInThemeURLRes = try session.command("userPluginManifestURL", args: ["kind": "theme", "id": "classic"])
        XCTAssertTrue(builtInThemeURLRes["manifestURL"] is NSNull)

        // 1c. Verify Reveal in Finder records exact manifest URL without crashing in headless mode
        let revealRes = try session.command("revealUserPluginInFinder", args: ["kind": "transition", "id": "starterRipple"])
        XCTAssertEqual(revealRes["revealedManifestURL"] as? String, rippleManifestPath)
        XCTAssertEqual(revealRes["lastRevealedPluginManifestURL"] as? String, rippleManifestPath)

        // 1d. Verify 1-click live preview works non-destructively in headless E2E
        let previewRipple = try session.command("previewTransitionPlugin", args: ["id": "starterRipple"])
        XCTAssertEqual(previewRipple["previewStarted"] as? Bool, true)
        XCTAssertEqual(previewRipple["lastPreviewedTransitionPluginID"] as? String, "starterRipple")
        XCTAssertEqual(previewRipple["dirty"] as? Bool, false)
        XCTAssertEqual(previewRipple["canUndo"] as? Bool, false)

        let previewInstant = try session.command("previewTransitionPlugin", args: ["id": "none"])
        XCTAssertEqual(previewInstant["previewStarted"] as? Bool, false)

        // 1e. Start watcher so we verify uninstall refreshes watcher baseline cleanly
        _ = try session.command("startPluginWatcher", args: ["debounceMs": 50])
        let beforeReloadCount = (try session.command("getState")["pluginWatcherReloadCount"] as? Int) ?? 0

        // 1f. Activate `starterRipple`, then uninstall it -> must remove its folder, keep siblings, and fall back to `spatialGather`!
        _ = try session.command("runCommand", args: ["id": "transition:starterRipple"])
        let activeCheck = try session.command("getState")
        XCTAssertEqual(activeCheck["hierarchyTransitionPluginID"] as? String, "starterRipple")

        let afterUninstallTrans = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "starterRipple"])
        XCTAssertEqual(afterUninstallTrans["removedContainingDirectory"] as? Bool, true)
        XCTAssertEqual(afterUninstallTrans["hierarchyTransitionPluginID"] as? String, "spatialGather",
                       "Uninstalling active user transition plugin must fall back to default 'spatialGather'")
        XCTAssertEqual((afterUninstallTrans["loadedUserTransitionPlugins"] as? [String]) ?? ["x"], [])
        XCTAssertEqual(afterUninstallTrans["statusMessage"] as? String, "Plugin uninstalled: Starter Water Ripple")
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("starter-examples/starter-ripple-transition").path))
        XCTAssertTrue(fm.fileExists(atPath: scriptManifestPath), "Sibling script plugin must remain untouched")
        XCTAssertTrue(fm.fileExists(atPath: themeManifestPath), "Sibling theme plugin must remain untouched")

        // Verify persisted preferences.json also recorded fallback to `spatialGather`
        let prefsURL = configDir.appendingPathComponent("preferences.json")
        let prefsData = try Data(contentsOf: prefsURL)
        let prefsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: prefsData) as? [String: Any])
        XCTAssertEqual(prefsJSON["hierarchyTransitionPluginID"] as? String, "spatialGather")

        // 1g. Disable `starterWordCount` first, then uninstall -> must clean `disabledScriptPluginIDs` & remove from Script menu!
        let afterDisable = try session.command("toggleScriptPlugin", args: ["id": "starterWordCount"])
        XCTAssertEqual((afterDisable["disabledScriptPluginIDs"] as? [String]) ?? [], ["starterWordCount"])

        let afterUninstallScript = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "starterWordCount"])
        XCTAssertEqual(afterUninstallScript["removedContainingDirectory"] as? Bool, true)
        XCTAssertEqual((afterUninstallScript["disabledScriptPluginIDs"] as? [String]) ?? ["stale"], [],
                       "Uninstalling disabled script plugin must clean up stale disabledScriptPluginIDs entry")
        XCTAssertEqual((afterUninstallScript["scriptPlugins"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual(afterUninstallScript["statusMessage"] as? String, "Plugin uninstalled: Starter Sheet Word Count")
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("starter-examples/starter-wordcount-script").path))

        let menusAfterScriptUninstall = try session.getMenus()
        let scriptMenu = try XCTUnwrap(findMenu(titled: "Script", in: menusAfterScriptUninstall))
        let scriptItems = (scriptMenu["items"] as? [[String: Any]]) ?? []
        XCTAssertNil(findItem(id: "pluginscript:starterWordCount", in: scriptItems))

        // 1h. Uninstall user theme `starterSolarizedPaper`
        let afterUninstallTheme = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "starterSolarizedPaper"])
        XCTAssertEqual(afterUninstallTheme["removedContainingDirectory"] as? Bool, true)
        XCTAssertEqual((afterUninstallTheme["loadedUserThemePlugins"] as? [String]) ?? ["x"], [])
        XCTAssertEqual(afterUninstallTheme["statusMessage"] as? String, "Plugin uninstalled: Starter Solarized Paper")
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("starter-examples/starter-warm-theme").path))

        // Watcher baseline was refreshed during internal uninstalls -> no unexpected reload spike
        let scanAfterUninstall = try session.command("triggerPluginWatcherScan")
        XCTAssertEqual(scanAfterUninstall["watcherDetectedChange"] as? Bool, false)
        XCTAssertEqual((scanAfterUninstall["pluginWatcherReloadCount"] as? Int) ?? -1, beforeReloadCount)

        // 1i. Top-level manifest + unshared sibling `.metal` vs shared `.metal`
        let soloManifest = pluginsDir.appendingPathComponent("solo_fx.tsplugin.json")
        let soloShader = pluginsDir.appendingPathComponent("solo_fx.metal")
        try Data("""
        {
          "kind": "transition",
          "id": "soloFx",
          "displayName": "Solo FX",
          "duration": 0.25,
          "shaderFile": "solo_fx.metal"
        }
        """.utf8).write(to: soloManifest)
        try Data(Self.minimalShaderMSL.utf8).write(to: soloShader)

        let sharedShader = pluginsDir.appendingPathComponent("shared_fx.metal")
        let sharedA = pluginsDir.appendingPathComponent("shared_a.tsplugin.json")
        let sharedB = pluginsDir.appendingPathComponent("shared_b.tsplugin.json")
        try Data(Self.minimalShaderMSL.utf8).write(to: sharedShader)
        try Data("""
        { "kind": "transition", "id": "sharedA", "displayName": "Shared A", "duration": 0.25, "shaderFile": "shared_fx.metal" }
        """.utf8).write(to: sharedA)
        try Data("""
        { "kind": "transition", "id": "sharedB", "displayName": "Shared B", "duration": 0.25, "shaderFile": "shared_fx.metal" }
        """.utf8).write(to: sharedB)

        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        // Uninstalling top-level `soloFx` removes BOTH `solo_fx.tsplugin.json` and `solo_fx.metal`, leaving `plugins/` intact!
        let soloRes = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "soloFx"])
        XCTAssertEqual(soloRes["removedContainingDirectory"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: soloManifest.path))
        XCTAssertFalse(fm.fileExists(atPath: soloShader.path))
        XCTAssertTrue(fm.fileExists(atPath: pluginsDir.path), "plugins/ root folder must never be deleted!")

        // Uninstalling `sharedA` removes `shared_a.tsplugin.json` but PRESERVES `shared_fx.metal` because `sharedB` still uses it!
        let sharedARes = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "sharedA"])
        XCTAssertEqual(sharedARes["removedContainingDirectory"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: sharedA.path))
        XCTAssertTrue(fm.fileExists(atPath: sharedShader.path), "Shader referenced by another plugin must NOT be deleted")
        XCTAssertTrue(fm.fileExists(atPath: sharedB.path))
    }

    // MARK: - 2. Security Rejections: Built-in Plugins & Path Escape Attempts

    func testPluginUninstallSecurityRejectsBuiltInsAndPathEscapesE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave45-security-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        try FileManager.default.createDirectory(at: pluginsDir, withIntermediateDirectories: true)

        let outsideFile = tempDir.appendingPathComponent("outside_precious.tsplugin.json")
        try Data("""
        { "kind": "transition", "id": "outsideTrap", "displayName": "Outside Trap" }
        """.utf8).write(to: outsideFile)

        // Create a symlink inside `plugins/` pointing outside `plugins/`
        let symlinkInsidePlugins = pluginsDir.appendingPathComponent("escape_link.tsplugin.json")
        try FileManager.default.createSymbolicLink(at: symlinkInsidePlugins, withDestinationURL: outsideFile)

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }

        // 2a. Reject built-in transition & theme uninstalls
        for builtInTrans in ["spatialGather", "heroZoom", "radialIris", "none"] {
            let reply = try session.commandRaw("uninstallUserPlugin", args: ["kind": "transition", "id": builtInTrans])
            XCTAssertEqual(reply["ok"] as? Bool, false, "Built-in transition '\(builtInTrans)' uninstall must fail")
        }
        for builtInTheme in ["classic", "warmPaper", "nordicSlate"] {
            let reply = try session.commandRaw("uninstallUserPlugin", args: ["kind": "theme", "id": builtInTheme])
            XCTAssertEqual(reply["ok"] as? Bool, false, "Built-in theme '\(builtInTheme)' uninstall must fail")
        }

        // 2b. Reject uninstall targeting `pluginsDirectory` itself
        let selfReply = try session.commandRaw("uninstallUserPlugin", args: ["manifestPath": pluginsDir.path])
        XCTAssertEqual(selfReply["ok"] as? Bool, false, "Deleting pluginsDirectory itself must be refused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pluginsDir.path))

        // 2c. Reject uninstall targeting a file outside `pluginsDirectory` (direct & `..` traversal)
        let outsideReply = try session.commandRaw("uninstallUserPlugin", args: ["manifestPath": outsideFile.path])
        XCTAssertEqual(outsideReply["ok"] as? Bool, false, "Uninstall outside pluginsDirectory must be refused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        let traversalPath = pluginsDir.path + "/../../outside_precious.tsplugin.json"
        let traversalReply = try session.commandRaw("uninstallUserPlugin", args: ["manifestPath": traversalPath])
        XCTAssertEqual(traversalReply["ok"] as? Bool, false, "Lexical '..' path escape must be refused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path))

        // 2d. Reject uninstall targeting a symlink inside `plugins/` pointing outside `plugins/`
        let symlinkReply = try session.commandRaw("uninstallUserPlugin", args: ["manifestPath": symlinkInsidePlugins.path])
        XCTAssertEqual(symlinkReply["ok"] as? Bool, false, "Symlink escaping pluginsDirectory must be refused")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outsideFile.path), "Outside target must remain untouched")
    }

    // MARK: - 3. Recent Files Missing-File Pruning, CLEARRECENT Persistence & zh_CN/zh_TW Localization

    func testRecentFilesPruningClearMenuPersistenceAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave45-recent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let fileA = tempDir.appendingPathComponent("alpha.cts")
        let fileB = tempDir.appendingPathComponent("beta.cts")
        let symlinkA = tempDir.appendingPathComponent("alpha_link.cts")
        try writeMinimalCTS(at: fileA, text: "Alpha Sheet")
        try writeMinimalCTS(at: fileB, text: "Beta Sheet")
        try FileManager.default.createSymbolicLink(at: symlinkA, withDestinationURL: fileA)

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // Open `fileA`, `fileB`, and `symlinkA` -> Wave 14 canonical deduplication keeps exactly 2 entries!
        _ = try session.command("openFile", args: ["path": fileA.path])
        _ = try session.command("openFile", args: ["path": fileB.path])
        _ = try session.command("openFile", args: ["path": symlinkA.path])
        let stateTwo = try session.command("getState")
        let recentsTwo = (stateTwo["recentFiles"] as? [String]) ?? []
        XCTAssertEqual(recentsTwo.count, 2, "Canonical symlink dedup must keep 2 recent files, got: \(recentsTwo)")

        // Inspect `File > Open Recent`: both files present + enabled "Clear Menu" (`CLEARRECENT`) at bottom
        let menusBeforeDelete = try session.getMenus()
        let fileMenu1 = try XCTUnwrap(findMenu(titled: "File", in: menusBeforeDelete))
        let recentSub1 = try XCTUnwrap(findSubmenu(titled: "Open Recent", in: (fileMenu1["items"] as? [[String: Any]]) ?? []))
        let recentItems1 = (recentSub1["items"] as? [[String: Any]]) ?? []
        let clearItem1 = try XCTUnwrap(findItem(id: "CLEARRECENT", in: recentItems1))
        XCTAssertEqual(clearItem1["title"] as? String, "Clear Menu")
        XCTAssertEqual(clearItem1["enabled"] as? Bool, true)
        XCTAssertEqual(recentItems1.last?["id"] as? String, "CLEARRECENT")

        // Delete `fileB` on disk, then open/inspect `Open Recent` -> must automatically prune `fileB` & persist!
        try FileManager.default.removeItem(at: fileB)
        let menusAfterDelete = try session.getMenus()
        let fileMenu2 = try XCTUnwrap(findMenu(titled: "File", in: menusAfterDelete))
        let recentSub2 = try XCTUnwrap(findSubmenu(titled: "Open Recent", in: (fileMenu2["items"] as? [[String: Any]]) ?? []))
        let recentItems2 = (recentSub2["items"] as? [[String: Any]]) ?? []
        let remainingRecentPaths = recentItems2.compactMap { item -> String? in
            guard let id = item["id"] as? String, id.hasPrefix("recent:") else { return nil }
            return String(id.dropFirst("recent:".count))
        }
        XCTAssertEqual(remainingRecentPaths.count, 1, "Deleted recent file must be pruned on Open Recent menu open")
        XCTAssertFalse(remainingRecentPaths.contains(fileB.path))

        let stateAfterPrune = try session.command("getState")
        XCTAssertEqual((stateAfterPrune["recentFiles"] as? [String])?.count, 1)

        // Verify pruning persisted to `preferences.json`
        let prefsURL = configDir.appendingPathComponent("preferences.json")
        let prunedPrefs = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: prefsURL)) as? [String: Any])
        XCTAssertEqual((prunedPrefs["recentFiles"] as? [String])?.count, 1)

        // Execute `CLEARRECENT` -> empties recentFiles, persists, emits localized status, and disables Clear Menu!
        _ = try session.command("runCommand", args: ["id": "CLEARRECENT"])
        let stateCleared = try session.command("getState")
        XCTAssertEqual((stateCleared["recentFiles"] as? [String]) ?? ["x"], [])
        XCTAssertEqual(stateCleared["statusMessage"] as? String, "Recent files cleared.")

        let clearedPrefs = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: prefsURL)) as? [String: Any])
        XCTAssertEqual((clearedPrefs["recentFiles"] as? [String]) ?? ["x"], [])

        let menusCleared = try session.getMenus()
        let fileMenu3 = try XCTUnwrap(findMenu(titled: "File", in: menusCleared))
        let recentSub3 = try XCTUnwrap(findSubmenu(titled: "Open Recent", in: (fileMenu3["items"] as? [[String: Any]]) ?? []))
        let clearItem3 = try XCTUnwrap(findItem(id: "CLEARRECENT", in: (recentSub3["items"] as? [[String: Any]]) ?? []))
        XCTAssertEqual(clearItem3["title"] as? String, "Clear Menu")
        XCTAssertEqual(clearItem3["enabled"] as? Bool, false, "Clear Menu must be disabled when recentFiles is empty")

        // Verify full `zh_CN` localization for Clear Menu, Recent files cleared., Preview, and Plugin uninstalled: %s
        _ = try session.command("installStarterPlugins")
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])

        let zhCNMenus = try session.getMenus()
        let zhCNFile = try XCTUnwrap(findMenu(titled: "文件", in: zhCNMenus))
        let zhCNRecent = try XCTUnwrap(findSubmenu(titled: "打开最近使用", in: (zhCNFile["items"] as? [[String: Any]]) ?? []))
        let zhCNClear = try XCTUnwrap(findItem(id: "CLEARRECENT", in: (zhCNRecent["items"] as? [[String: Any]]) ?? []))
        XCTAssertEqual(zhCNClear["title"] as? String, "清除菜单")

        _ = try session.command("runCommand", args: ["id": "CLEARRECENT"])
        XCTAssertEqual(try session.command("getState")["statusMessage"] as? String, "已清除最近打开的文件记录。")

        let zhCNPreview = try session.command("previewTransitionPlugin", args: ["id": "spatialGather"])
        XCTAssertEqual(zhCNPreview["statusMessage"] as? String, "预览: 空间推散与合围")

        let zhCNUninstall = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "starterSolarizedPaper"])
        XCTAssertEqual(zhCNUninstall["statusMessage"] as? String, "已卸载插件：Starter Solarized Paper")

        // Verify full `zh_TW` localization
        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])

        let zhTWMenus = try session.getMenus()
        let zhTWFile = try XCTUnwrap(findMenu(titled: "檔案", in: zhTWMenus))
        let zhTWRecent = try XCTUnwrap(findSubmenu(titled: "打開最近使用過的檔案", in: (zhTWFile["items"] as? [[String: Any]]) ?? []))
        let zhTWClear = try XCTUnwrap(findItem(id: "CLEARRECENT", in: (zhTWRecent["items"] as? [[String: Any]]) ?? []))
        XCTAssertEqual(zhTWClear["title"] as? String, "清除選單")

        _ = try session.command("runCommand", args: ["id": "CLEARRECENT"])
        XCTAssertEqual(try session.command("getState")["statusMessage"] as? String, "已清除最近開啟的檔案記錄。")

        let zhTWPreview = try session.command("previewTransitionPlugin", args: ["id": "spatialGather"])
        XCTAssertEqual(zhTWPreview["statusMessage"] as? String, "預覽: 空間推散與合圍")

        let zhTWUninstall = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "starterWordCount"])
        XCTAssertEqual(zhTWUninstall["statusMessage"] as? String, "已解除安裝外掛：Starter Sheet Word Count")
    }
}
