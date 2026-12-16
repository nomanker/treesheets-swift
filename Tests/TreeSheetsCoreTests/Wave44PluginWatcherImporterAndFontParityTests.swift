import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 44 E2E tests covering:
/// 1. `PluginBundleImporter`: standalone `.tsplugin.json` + `.metal` pair, `.tsplugin.json` + `.lobster`
///    directory bundle, `"kind": "theme"` manifest, atomic same-ID upgrade, and pre-write validation
///    rejections (malformed JSON, reserved built-in IDs, path traversal, symlink escape, missing assets).
/// 2. Drag-and-drop `.tsplugin.json` onto `handleDroppedFiles` installing & hot-reloading automatically
///    without dirtying or corrupting the active cell.
/// 3. `PluginDirectoryWatcher`: detecting external `.metal` shader and `.tsplugin.json` edits, firing a
///    single debounced hot-reload callback, clearing custom Metal pipeline caches, updating live plugin
///    source, and stopping cleanly on `stop()` / `shutdown()` with zero FD leaks.
/// 4. Original C++ font settings & bounds parity (`10...20`, `SELECT_FONT`/`SET_FIXED_FONT` + aliases,
///    `INCFONTSIZE`/`DECFONTSIZE`/`RESETFONTSIZE`, cancel hygiene with zero dirty/redraw/atlas thrash)
///    and full `zh_CN` / `zh_TW` localization parity.
final class Wave44PluginWatcherImporterAndFontParityTests: XCTestCase {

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

        func state() throws -> [String: Any] {
            try command("getState")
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
            throw NSError(domain: "Wave44Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
    }

    private func sampleMetalShader(marker: String) -> String {
        """
        // \(marker)
        fragment float4 ts_custom_transition_fragment(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            return mix(outLayer, inLayer, clamp(u.timing.y, 0.0, 1.0));
        }
        """
    }

    // MARK: - 1. PluginBundleImporter: Standalone Metal, Script Dir, Theme, Atomic Upgrade & Rejections

    func testPluginBundleImporterStandaloneMetalDirectoryScriptThemeAtomicUpgradeAndRejectionsE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave44-importer-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let stagingSourceDir = tempDir.appendingPathComponent("external-downloads", isDirectory: true)
        try fm.createDirectory(at: stagingSourceDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        let initial = try session.command("lang:en")
        let initialTransitionIDs = try XCTUnwrap(initial["transitionPluginIDs"] as? [String])
        XCTAssertEqual(initialTransitionIDs.first, "spatialGather", "SpatialGatherTransitionPlugin must remain #1 default")
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "spatialGather")
        XCTAssertEqual(initial["pluginWatcherRunning"] as? Bool, false, "Watcher must stay disabled by default in headless tests")

        // Verify INSTALLPLUGIN is wired in both View > Hierarchy Transition and Script menus
        let menuTree = try session.getMenus()
        func findMenuCommands(_ items: [[String: Any]]) -> [String] {
            var ids: [String] = []
            for item in items {
                if let id = item["id"] as? String { ids.append(id) }
                if let sub = item["items"] as? [[String: Any]] {
                    ids.append(contentsOf: findMenuCommands(sub))
                }
            }
            return ids
        }
        let viewMenu = try XCTUnwrap(menuTree.first { ($0["title"] as? String) == "View" }?["items"] as? [[String: Any]])
        let scriptMenu = try XCTUnwrap(menuTree.first { ($0["title"] as? String) == "Script" }?["items"] as? [[String: Any]])
        XCTAssertTrue(findMenuCommands(viewMenu).contains("INSTALLPLUGIN"), "View > Hierarchy Transition must include INSTALLPLUGIN")
        XCTAssertTrue(findMenuCommands(scriptMenu).contains("INSTALLPLUGIN"), "Script menu must include INSTALLPLUGIN")

        let pluginsDir = URL(fileURLWithPath: try XCTUnwrap(initial["pluginsDirectory"] as? String), isDirectory: true)

        // A. Standalone `.tsplugin.json` + sibling `.metal` file
        let auroraShaderURL = stagingSourceDir.appendingPathComponent("aurora_wave.metal")
        let auroraManifestURL = stagingSourceDir.appendingPathComponent("aurora_wave.tsplugin.json")
        try sampleMetalShader(marker: "AURORA_V1").write(to: auroraShaderURL, atomically: true, encoding: .utf8)
        try """
        {
          "kind": "transition",
          "id": "auroraWave",
          "displayName": "Aurora Wave",
          "description": "Standalone custom Metal wave transition",
          "duration": 0.36,
          "basePreset": "spatialGather",
          "shaderFile": "aurora_wave.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: auroraManifestURL, atomically: true, encoding: .utf8)

        let afterAurora = try session.command("installPlugin", args: ["path": auroraManifestURL.path])
        let auroraInfo = try XCTUnwrap(afterAurora["installedPlugin"] as? [String: Any])
        XCTAssertEqual(auroraInfo["id"] as? String, "auroraWave")
        XCTAssertEqual(auroraInfo["kind"] as? String, "transition")
        XCTAssertEqual(auroraInfo["didOverwriteExisting"] as? Bool, false)
        XCTAssertEqual(afterAurora["statusMessage"] as? String, "Plugin installed: Aurora Wave")
        XCTAssertEqual((afterAurora["loadedUserTransitionPlugins"] as? [String]), ["auroraWave"])
        XCTAssertTrue(fm.fileExists(atPath: pluginsDir.appendingPathComponent("auroraWave/manifest.tsplugin.json").path))
        XCTAssertTrue(fm.fileExists(atPath: pluginsDir.appendingPathComponent("auroraWave/aurora_wave.metal").path))
        let transitionsV1 = try XCTUnwrap(afterAurora["transitionPlugins"] as? [[String: Any]])
        let auroraV1 = try XCTUnwrap(transitionsV1.first { ($0["id"] as? String) == "auroraWave" })
        XCTAssertTrue((auroraV1["shaderSource"] as? String)?.contains("AURORA_V1") == true)

        // B. Atomic same-ID upgrade (overwriting `auroraWave` cleanly with v2)
        try sampleMetalShader(marker: "AURORA_V2").write(to: auroraShaderURL, atomically: true, encoding: .utf8)
        try """
        {
          "kind": "transition",
          "id": "auroraWave",
          "displayName": "Aurora Wave v2",
          "duration": 0.42,
          "basePreset": "heroZoom",
          "shaderFile": "aurora_wave.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: auroraManifestURL, atomically: true, encoding: .utf8)

        let afterAuroraV2 = try session.command("installPlugin", args: ["path": auroraManifestURL.path])
        let auroraInfoV2 = try XCTUnwrap(afterAuroraV2["installedPlugin"] as? [String: Any])
        XCTAssertEqual(auroraInfoV2["didOverwriteExisting"] as? Bool, true)
        XCTAssertEqual(afterAuroraV2["statusMessage"] as? String, "Plugin updated: Aurora Wave v2")
        XCTAssertEqual((afterAuroraV2["loadedUserTransitionPlugins"] as? [String]), ["auroraWave"])
        XCTAssertEqual((afterAuroraV2["pluginLoadErrors"] as? [String]) ?? [], [])
        let transitionsV2 = try XCTUnwrap(afterAuroraV2["transitionPlugins"] as? [[String: Any]])
        let auroraV2 = try XCTUnwrap(transitionsV2.first { ($0["id"] as? String) == "auroraWave" })
        XCTAssertEqual(auroraV2["displayName"] as? String, "Aurora Wave v2")
        XCTAssertTrue((auroraV2["shaderSource"] as? String)?.contains("AURORA_V2") == true)

        // C. Plugin directory bundle containing `.tsplugin.json` + `.lobster` script
        let scriptBundleDir = stagingSourceDir.appendingPathComponent("badge-script-bundle", isDirectory: true)
        try fm.createDirectory(at: scriptBundleDir, withIntermediateDirectories: true)
        try """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("STAMPED_BY_IMPORTED_PLUGIN")
        ts.set_status_message("Badge script ran")
        """.write(to: scriptBundleDir.appendingPathComponent("badge.lobster"), atomically: true, encoding: .utf8)
        try """
        {
          "kind": "script",
          "id": "badgeScript",
          "displayName": "Badge Stamper",
          "description": "Stamps the first cell via an imported Lobster plugin bundle",
          "scriptFile": "badge.lobster",
          "version": "1.2.0",
          "author": "Wave44"
        }
        """.write(to: scriptBundleDir.appendingPathComponent("manifest.tsplugin.json"), atomically: true, encoding: .utf8)

        let afterScriptInstall = try session.command("installPlugin", args: ["path": scriptBundleDir.path])
        let scriptInstallInfo = try XCTUnwrap(afterScriptInstall["installedPlugin"] as? [String: Any])
        XCTAssertEqual(scriptInstallInfo["kind"] as? String, "script")
        XCTAssertEqual(scriptInstallInfo["id"] as? String, "badgeScript")
        XCTAssertEqual(afterScriptInstall["statusMessage"] as? String, "Plugin installed: Badge Stamper")
        let scripts = try XCTUnwrap(afterScriptInstall["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(scripts.map { $0["id"] as? String }, ["badgeScript"])

        // Execute the imported script plugin against a fresh sheet
        _ = try session.command("NEW")
        let afterScriptRun = try session.command("runScriptPlugin", args: ["id": "badgeScript", "path": [0]])
        XCTAssertEqual(afterScriptRun["cellText"] as? String, "STAMPED_BY_IMPORTED_PLUGIN")

        // D. Standalone `"kind": "theme"` manifest
        let themeManifestURL = stagingSourceDir.appendingPathComponent("midnight_ocean.tsplugin.json")
        try """
        {
          "kind": "theme",
          "id": "midnightOcean",
          "displayName": "Midnight Ocean",
          "version": "1.0.0",
          "colors": {
            "cursorColor": "#0ea5e9",
            "linkColor": "#38bdf8"
          }
        }
        """.write(to: themeManifestURL, atomically: true, encoding: .utf8)

        let afterThemeInstall = try session.command("installPlugin", args: ["path": themeManifestURL.path])
        let themeInfo = try XCTUnwrap(afterThemeInstall["installedPlugin"] as? [String: Any])
        XCTAssertEqual(themeInfo["kind"] as? String, "theme")
        XCTAssertEqual(themeInfo["id"] as? String, "midnightOcean")
        XCTAssertEqual(afterThemeInstall["loadedUserThemePlugins"] as? [String], ["midnightOcean"])

        let afterThemeApply = try session.command("applyThemePlugin", args: ["id": "midnightOcean"])
        XCTAssertEqual(afterThemeApply["activeThemePluginID"] as? String, "midnightOcean")
        let viewColors = try XCTUnwrap(afterThemeApply["viewColors"] as? [String: Int])
        // `#0ea5e9` -> 0xBBGGRR = 0xe9a50e
        XCTAssertEqual(viewColors["cursorColor"], 0xe9a50e)

        // E. Pre-write validation rejections (nothing written to `plugins/` on failure)
        let badDir = tempDir.appendingPathComponent("bad-inputs", isDirectory: true)
        try fm.createDirectory(at: badDir, withIntermediateDirectories: true)

        // E1. Malformed JSON
        let malformedURL = badDir.appendingPathComponent("malformed.tsplugin.json")
        try "{ not valid json".write(to: malformedURL, atomically: true, encoding: .utf8)
        let rMalformed = try session.commandRaw("installPlugin", args: ["path": malformedURL.path])
        XCTAssertEqual(rMalformed["ok"] as? Bool, false)

        // E2. Reserved built-in transition ID (`spatialGather`)
        let reservedTransURL = badDir.appendingPathComponent("hijack_spatial.tsplugin.json")
        try """
        {
          "kind": "transition",
          "id": "spatialGather",
          "displayName": "Hijacked Spatial"
        }
        """.write(to: reservedTransURL, atomically: true, encoding: .utf8)
        let rReservedTrans = try session.commandRaw("installPlugin", args: ["path": reservedTransURL.path])
        XCTAssertEqual(rReservedTrans["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("spatialGather").path))

        // E3. Reserved built-in theme ID (`classic`)
        let reservedThemeURL = badDir.appendingPathComponent("hijack_theme.tsplugin.json")
        try """
        {
          "kind": "theme",
          "id": "classic",
          "displayName": "Hijacked Classic",
          "colors": { "cursorColor": "#ff0000" }
        }
        """.write(to: reservedThemeURL, atomically: true, encoding: .utf8)
        let rReservedTheme = try session.commandRaw("installPlugin", args: ["path": reservedThemeURL.path])
        XCTAssertEqual(rReservedTheme["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("classic").path))

        // E4. Path traversal in `shaderFile` (`../secret.metal`)
        let secretMetal = tempDir.appendingPathComponent("secret.metal")
        try sampleMetalShader(marker: "SECRET").write(to: secretMetal, atomically: true, encoding: .utf8)
        let traversalShaderURL = badDir.appendingPathComponent("traversal_shader.tsplugin.json")
        try """
        {
          "kind": "transition",
          "id": "evilTraversal",
          "displayName": "Evil Traversal",
          "shaderFile": "../secret.metal"
        }
        """.write(to: traversalShaderURL, atomically: true, encoding: .utf8)
        let rTraversalShader = try session.commandRaw("installPlugin", args: ["path": traversalShaderURL.path])
        XCTAssertEqual(rTraversalShader["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("evilTraversal").path))

        // E5. Path traversal in plugin `id` (`../escapedID`)
        let traversalIDURL = badDir.appendingPathComponent("traversal_id.tsplugin.json")
        try """
        {
          "kind": "theme",
          "id": "../escapedID",
          "displayName": "Evil ID",
          "colors": { "cursorColor": "#112233" }
        }
        """.write(to: traversalIDURL, atomically: true, encoding: .utf8)
        let rTraversalID = try session.commandRaw("installPlugin", args: ["path": traversalIDURL.path])
        XCTAssertEqual(rTraversalID["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: profileDir.appendingPathComponent("escapedID").path))

        // E6. Missing referenced `.metal` file
        let missingMetalURL = badDir.appendingPathComponent("missing_shader.tsplugin.json")
        try """
        {
          "kind": "transition",
          "id": "missingShaderPlugin",
          "displayName": "Missing Shader",
          "shaderFile": "does_not_exist.metal"
        }
        """.write(to: missingMetalURL, atomically: true, encoding: .utf8)
        let rMissing = try session.commandRaw("installPlugin", args: ["path": missingMetalURL.path])
        XCTAssertEqual(rMissing["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("missingShaderPlugin").path))

        // E7. Escaping symlink inside directory bundle
        let symBundleDir = badDir.appendingPathComponent("symlink-bundle", isDirectory: true)
        try fm.createDirectory(at: symBundleDir, withIntermediateDirectories: true)
        try """
        {
          "kind": "theme",
          "id": "symlinkEscape",
          "displayName": "Symlink Escape",
          "colors": { "cursorColor": "#112233" }
        }
        """.write(to: symBundleDir.appendingPathComponent("manifest.tsplugin.json"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: symBundleDir.appendingPathComponent("escape.metal"), withDestinationURL: secretMetal)
        let rSymlink = try session.commandRaw("installPlugin", args: ["path": symBundleDir.path])
        XCTAssertEqual(rSymlink["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("symlinkEscape").path))
    }

    // MARK: - 2. Drag-and-Drop `.tsplugin.json` onto Canvas (`handleDroppedFiles`)

    func testDragAndDropTSPluginJSONInstallsAndHotReloadsAutomaticallyE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave44-drop-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let dropSourceDir = tempDir.appendingPathComponent("drop-source", isDirectory: true)
        try fm.createDirectory(at: dropSourceDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")
        _ = try session.command("NEW")
        // Leave the brand-new document clean and record cell[0] text
        let beforeDrop = try session.state()
        XCTAssertEqual(beforeDrop["dirty"] as? Bool, false)

        // Create a `.tsplugin.json` + `.metal` pair outside `plugins/` and drop the manifest onto the canvas
        try sampleMetalShader(marker: "DROPPED_PULSE_SHADER").write(
            to: dropSourceDir.appendingPathComponent("pulse.metal"),
            atomically: true,
            encoding: .utf8
        )
        let dropManifestURL = dropSourceDir.appendingPathComponent("dropped_pulse.tsplugin.json")
        try """
        {
          "kind": "transition",
          "id": "droppedPulse",
          "displayName": "Dropped Pulse",
          "shaderFile": "pulse.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: dropManifestURL, atomically: true, encoding: .utf8)

        let afterDrop = try session.command("dropFiles", args: ["paths": [dropManifestURL.path]])
        XCTAssertEqual(afterDrop["statusMessage"] as? String, "Plugin installed: Dropped Pulse")
        XCTAssertEqual(afterDrop["loadedUserTransitionPlugins"] as? [String], ["droppedPulse"])
        XCTAssertEqual(afterDrop["dirty"] as? Bool, false, "Dropping a .tsplugin.json must not dirty the active sheet")
        XCTAssertEqual(afterDrop["cellText"] as? String, "", "Dropping a .tsplugin.json must not paste the file path into the cell")

        // Dropping an invalid `.tsplugin.json` reports a clear localized failure without corrupting the sheet
        let invalidDropURL = dropSourceDir.appendingPathComponent("bad_drop.tsplugin.json")
        try "{ broken".write(to: invalidDropURL, atomically: true, encoding: .utf8)
        let afterBadDrop = try session.command("dropFiles", args: ["paths": [invalidDropURL.path]])
        XCTAssertTrue((afterBadDrop["statusMessage"] as? String)?.hasPrefix("Plugin install failed:") == true)
        XCTAssertEqual(afterBadDrop["dirty"] as? Bool, false)
        XCTAssertEqual(afterBadDrop["cellText"] as? String, "")
    }

    // MARK: - 3. Live `PluginDirectoryWatcher` External Edit Detection, Debouncing & Clean Stop

    func testPluginDirectoryWatcherDetectsExternalEditsDebouncesReloadsAndStopsCleanlyE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave44-watcher-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let pluginsDir = profileDir.appendingPathComponent("plugins", isDirectory: true)
        let bundleDir = pluginsDir.appendingPathComponent("liveRipple", isDirectory: true)
        try fm.createDirectory(at: bundleDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let shaderURL = bundleDir.appendingPathComponent("ripple.metal")
        let manifestURL = bundleDir.appendingPathComponent("manifest.tsplugin.json")
        try sampleMetalShader(marker: "LIVE_SHADER_V1").write(to: shaderURL, atomically: true, encoding: .utf8)
        try """
        {
          "kind": "transition",
          "id": "liveRipple",
          "displayName": "Live Ripple v1",
          "shaderFile": "ripple.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: manifestURL, atomically: true, encoding: .utf8)

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        let initial = try session.command("lang:en")
        XCTAssertEqual(initial["pluginWatcherRunning"] as? Bool, false)
        XCTAssertEqual(initial["loadedUserTransitionPlugins"] as? [String], ["liveRipple"])
        let initialCacheInvalidations = try XCTUnwrap(initial["pluginPipelineCacheInvalidationCount"] as? Int)

        // Start watcher with a short debounce window for deterministic fast testing
        let started = try session.command("startPluginWatcher", args: ["debounceMs": 80])
        XCTAssertEqual(started["pluginWatcherRunning"] as? Bool, true)
        XCTAssertGreaterThan(started["pluginWatcherDescriptorCount"] as? Int ?? 0, 0)
        XCTAssertEqual(started["pluginWatcherReloadCount"] as? Int, 0)

        // Perform a rapid 2-write burst to the `.metal` shader -> must coalesce into ONE debounced reload!
        try sampleMetalShader(marker: "LIVE_SHADER_INTERMEDIATE").write(to: shaderURL, atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.02)
        try sampleMetalShader(marker: "LIVE_SHADER_V2_FINAL").write(to: shaderURL, atomically: true, encoding: .utf8)

        // Poll until the debounced hot-reload fires (max 4s, no brittle fixed sleep)
        var afterEdit = try session.state()
        let deadline1 = Date().addingTimeInterval(4.0)
        while (afterEdit["pluginWatcherReloadCount"] as? Int ?? 0) < 1 && Date() < deadline1 {
            Thread.sleep(forTimeInterval: 0.04)
            afterEdit = try session.state()
        }
        // Allow debounce window to settle and verify exactly 1 coalesced reload fired
        Thread.sleep(forTimeInterval: 0.22)
        afterEdit = try session.state()
        XCTAssertEqual(afterEdit["pluginWatcherReloadCount"] as? Int, 1, "Burst shader edits must debounce into a single reload")
        XCTAssertEqual(afterEdit["statusMessage"] as? String, "Plugins reloaded.")
        XCTAssertGreaterThan(
            afterEdit["pluginPipelineCacheInvalidationCount"] as? Int ?? 0,
            initialCacheInvalidations,
            "Hot-reload must invalidate custom Metal transition pipeline caches"
        )
        let transitionsAfterEdit = try XCTUnwrap(afterEdit["transitionPlugins"] as? [[String: Any]])
        let liveAfterEdit = try XCTUnwrap(transitionsAfterEdit.first { ($0["id"] as? String) == "liveRipple" })
        XCTAssertTrue((liveAfterEdit["shaderSource"] as? String)?.contains("LIVE_SHADER_V2_FINAL") == true)

        // Now edit the `.tsplugin.json` manifest externally -> watcher detects it and updates displayName live!
        try """
        {
          "kind": "transition",
          "id": "liveRipple",
          "displayName": "Live Ripple Renamed",
          "shaderFile": "ripple.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: manifestURL, atomically: true, encoding: .utf8)

        var afterManifestEdit = try session.state()
        let deadline2 = Date().addingTimeInterval(4.0)
        while (afterManifestEdit["pluginWatcherReloadCount"] as? Int ?? 0) < 2 && Date() < deadline2 {
            Thread.sleep(forTimeInterval: 0.04)
            afterManifestEdit = try session.state()
        }
        XCTAssertEqual(afterManifestEdit["pluginWatcherReloadCount"] as? Int, 2)
        let transitionsAfterManifest = try XCTUnwrap(afterManifestEdit["transitionPlugins"] as? [[String: Any]])
        let liveRenamed = try XCTUnwrap(transitionsAfterManifest.first { ($0["id"] as? String) == "liveRipple" })
        XCTAssertEqual(liveRenamed["displayName"] as? String, "Live Ripple Renamed")

        // Also test an in-place (non-atomic) write to the `.metal` file (simulating editors that overwrite in-place)
        try sampleMetalShader(marker: "LIVE_SHADER_INPLACE_V3").write(to: shaderURL, atomically: false, encoding: .utf8)
        var afterInPlaceEdit = try session.state()
        let deadline3 = Date().addingTimeInterval(4.0)
        while (afterInPlaceEdit["pluginWatcherReloadCount"] as? Int ?? 0) < 3 && Date() < deadline3 {
            Thread.sleep(forTimeInterval: 0.04)
            afterInPlaceEdit = try session.state()
        }
        XCTAssertEqual(afterInPlaceEdit["pluginWatcherReloadCount"] as? Int, 3)
        let transitionsAfterInPlace = try XCTUnwrap(afterInPlaceEdit["transitionPlugins"] as? [[String: Any]])
        let liveInPlace = try XCTUnwrap(transitionsAfterInPlace.first { ($0["id"] as? String) == "liveRipple" })
        XCTAssertTrue((liveInPlace["shaderSource"] as? String)?.contains("LIVE_SHADER_INPLACE_V3") == true)

        // Stop watcher cleanly -> descriptors released and subsequent edits do NOT trigger reload
        let stopped = try session.command("stopPluginWatcher")
        XCTAssertEqual(stopped["pluginWatcherRunning"] as? Bool, false)
        XCTAssertEqual(stopped["pluginWatcherDescriptorCount"] as? Int, 0)

        try sampleMetalShader(marker: "LIVE_SHADER_AFTER_STOP").write(to: shaderURL, atomically: true, encoding: .utf8)
        Thread.sleep(forTimeInterval: 0.25)
        let afterStopEdit = try session.state()
        XCTAssertEqual(afterStopEdit["pluginWatcherReloadCount"] as? Int, 3, "Stopped watcher must never fire callbacks")
        let transitionsAfterStop = try XCTUnwrap(afterStopEdit["transitionPlugins"] as? [[String: Any]])
        let liveStillV3 = try XCTUnwrap(transitionsAfterStop.first { ($0["id"] as? String) == "liveRipple" })
        XCTAssertTrue((liveStillV3["shaderSource"] as? String)?.contains("LIVE_SHADER_INPLACE_V3") == true)
        XCTAssertFalse((liveStillV3["shaderSource"] as? String)?.contains("LIVE_SHADER_AFTER_STOP") == true)

        // Restart watcher and terminate session to verify clean shutdown tear-down
        let restarted = try session.command("startPluginWatcher", args: ["debounceMs": 80])
        XCTAssertEqual(restarted["pluginWatcherRunning"] as? Bool, true)
        session.stop()
        XCTAssertFalse(session.process.isRunning)
    }

    // MARK: - 4. Original C++ Font Settings Bounds, Cancel Hygiene & zh_CN / zh_TW Localization

    func testCppFontSettingsBoundsCancelHygieneAndBilingualLocalizationE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave44-font-i18n-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let srcDir = tempDir.appendingPathComponent("plugin-src", isDirectory: true)
        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")
        _ = try session.command("NEW")

        // A. Command alias parity (`SETFONT` -> `SELECT_FONT`, `SETFIXEDFONT` -> `SET_FIXED_FONT`) + Cancel hygiene
        let openedFont = try session.command("SETFONT")
        let fontDialog = try XCTUnwrap(openedFont["activeDialog"] as? [String: Any])
        XCTAssertEqual(fontDialog["kind"] as? String, "fontPrompt")
        let origFont = try XCTUnwrap(openedFont["font"] as? String)
        let origFixedFont = try XCTUnwrap(openedFont["fixedFont"] as? String)
        let origBaseSize = try XCTUnwrap(openedFont["baseSize"] as? Double)
        let origDefaultBase = try XCTUnwrap(openedFont["defaultBaseSize"] as? Double)
        let revBeforeCancel = try XCTUnwrap(openedFont["workbenchRevision"] as? Int)
        let atlasSyncBeforeCancel = try XCTUnwrap(openedFont["fontAtlasSyncCount"] as? Int)

        let afterCancel = try session.command("cancelFontDialog")
        XCTAssertTrue(afterCancel["activeDialog"] is NSNull, "Cancelled font dialog must close cleanly")
        XCTAssertEqual(afterCancel["font"] as? String, origFont)
        XCTAssertEqual(afterCancel["fixedFont"] as? String, origFixedFont)
        XCTAssertEqual(afterCancel["baseSize"] as? Double, origBaseSize)
        XCTAssertEqual(afterCancel["defaultBaseSize"] as? Double, origDefaultBase)
        XCTAssertEqual(afterCancel["dirty"] as? Bool, false, "Cancelling font dialog must not dirty document")
        XCTAssertEqual(afterCancel["workbenchRevision"] as? Int, revBeforeCancel, "Cancelling font dialog must cause zero redraw thrash")
        XCTAssertEqual(afterCancel["fontAtlasSyncCount"] as? Int, atlasSyncBeforeCancel, "Cancelling font dialog must cause zero GlyphAtlas thrash")

        // Also test `SETFIXEDFONT` alias + `dismissDialog` cancel hygiene
        let openedFixed = try session.command("SETFIXEDFONT")
        let fixedDialog = try XCTUnwrap(openedFixed["activeDialog"] as? [String: Any])
        XCTAssertEqual(fixedDialog["kind"] as? String, "fixedFontPrompt")
        let revBeforeFixedCancel = try XCTUnwrap(openedFixed["workbenchRevision"] as? Int)
        let afterFixedDismiss = try session.command("dismissDialog")
        XCTAssertTrue(afterFixedDismiss["activeDialog"] is NSNull)
        XCTAssertEqual(afterFixedDismiss["workbenchRevision"] as? Int, revBeforeFixedCancel)
        XCTAssertEqual(afterFixedDismiss["fixedFont"] as? String, origFixedFont)

        // B. Exact C++ clamping bounds (`g_min_deftextsize = 10`, `g_max_deftextsize = 20`, `document.h:2717-2749`)
        let afterHighClamp = try session.command("applyFontDialog", args: [
            "isFixedFont": false,
            "font": "Georgia",
            "size": 99
        ])
        XCTAssertEqual(afterHighClamp["font"] as? String, "Georgia")
        XCTAssertEqual(afterHighClamp["baseSize"] as? Double, 20.0)
        XCTAssertEqual(afterHighClamp["defaultBaseSize"] as? Double, 20.0)
        XCTAssertEqual(afterHighClamp["dirty"] as? Bool, false)
        XCTAssertGreaterThan(afterHighClamp["fontAtlasSyncCount"] as? Int ?? 0, atlasSyncBeforeCancel)

        let syncAfterHigh = try XCTUnwrap(afterHighClamp["fontAtlasSyncCount"] as? Int)
        let afterLowClamp = try session.command("applyFontDialog", args: [
            "isFixedFont": true,
            "font": "Menlo",
            "size": 2
        ])
        XCTAssertEqual(afterLowClamp["font"] as? String, "Georgia", "Changing fixed font must preserve proportional font")
        XCTAssertEqual(afterLowClamp["fixedFont"] as? String, "Menlo")
        XCTAssertEqual(afterLowClamp["baseSize"] as? Double, 10.0)
        XCTAssertEqual(afterLowClamp["defaultBaseSize"] as? Double, 10.0)
        XCTAssertEqual(afterLowClamp["dirty"] as? Bool, false)
        XCTAssertGreaterThan(afterLowClamp["fontAtlasSyncCount"] as? Int ?? 0, syncAfterHigh)

        // Set default base size to 14, then exercise INCFONTSIZE / DECFONTSIZE / RESETFONTSIZE
        _ = try session.command("applyFontDialog", args: ["isFixedFont": false, "font": "Georgia", "size": 14])
        var state = try session.state()
        for _ in 0..<10 {
            state = try session.command("INCFONTSIZE")
        }
        XCTAssertEqual(state["baseSize"] as? Double, 20.0, "INCFONTSIZE must clamp at g_max_deftextsize (20)")
        XCTAssertEqual(state["defaultBaseSize"] as? Double, 14.0, "INCFONTSIZE must not overwrite g_deftextsize_default")

        for _ in 0..<15 {
            state = try session.command("DECFONTSIZE")
        }
        XCTAssertEqual(state["baseSize"] as? Double, 10.0, "DECFONTSIZE must clamp at g_min_deftextsize (10)")
        XCTAssertEqual(state["defaultBaseSize"] as? Double, 14.0, "DECFONTSIZE must not overwrite g_deftextsize_default")

        let afterReset = try session.command("RESETFONTSIZE")
        XCTAssertEqual(afterReset["baseSize"] as? Double, 14.0, "RESETFONTSIZE must restore g_deftextsize_default (14)")
        XCTAssertEqual(afterReset["dirty"] as? Bool, false)

        // C. Full `zh_CN` and `zh_TW` localization checks for Wave 44 strings
        let themeFile = srcDir.appendingPathComponent("i18n_theme.tsplugin.json")
        try """
        {
          "kind": "theme",
          "id": "i18nOcean",
          "displayName": "I18N Ocean",
          "colors": { "cursorColor": "#1d4ed8" }
        }
        """.write(to: themeFile, atomically: true, encoding: .utf8)

        let badFile = srcDir.appendingPathComponent("bad_i18n.tsplugin.json")
        try "{ broken".write(to: badFile, atomically: true, encoding: .utf8)

        // zh_CN
        _ = try session.command("lang:zh_CN")
        let zhCNTree = try session.getMenus()
        func findMenuTitle(id targetID: String, in items: [[String: Any]]) -> String? {
            for item in items {
                if (item["id"] as? String) == targetID {
                    return item["title"] as? String
                }
                if let sub = item["items"] as? [[String: Any]], let found = findMenuTitle(id: targetID, in: sub) {
                    return found
                }
            }
            return nil
        }
        XCTAssertEqual(findMenuTitle(id: "INSTALLPLUGIN", in: zhCNTree), "安装插件…")

        let zhCNInstall = try session.command("installPlugin", args: ["path": themeFile.path])
        XCTAssertEqual(zhCNInstall["statusMessage"] as? String, "已安装插件：I18N Ocean")
        let zhCNUpdate = try session.command("installPlugin", args: ["path": themeFile.path])
        XCTAssertEqual(zhCNUpdate["statusMessage"] as? String, "已更新插件：I18N Ocean")
        let zhCNBadDrop = try session.command("dropFiles", args: ["paths": [badFile.path]])
        XCTAssertTrue((zhCNBadDrop["statusMessage"] as? String)?.hasPrefix("插件安装失败：") == true)

        // Trigger watcher reload in zh_CN
        _ = try session.command("startPluginWatcher", args: ["debounceMs": 50])
        let pluginsDir = URL(fileURLWithPath: try XCTUnwrap(zhCNInstall["pluginsDirectory"] as? String), isDirectory: true)
        try """
        {
          "kind": "theme",
          "id": "i18nOcean",
          "displayName": "I18N Ocean v2",
          "colors": { "cursorColor": "#2563eb" }
        }
        """.write(to: pluginsDir.appendingPathComponent("i18nOcean/manifest.tsplugin.json"), atomically: true, encoding: .utf8)
        let zhCNWatcherDeadline = Date().addingTimeInterval(4.0)
        var zhCNState = try session.state()
        while (zhCNState["pluginWatcherReloadCount"] as? Int ?? 0) < 1 && Date() < zhCNWatcherDeadline {
            Thread.sleep(forTimeInterval: 0.04)
            zhCNState = try session.state()
        }
        XCTAssertEqual(zhCNState["statusMessage"] as? String, "已重新加载插件。")

        // zh_TW
        _ = try session.command("lang:zh_TW")
        let zhTWTree = try session.getMenus()
        XCTAssertEqual(findMenuTitle(id: "INSTALLPLUGIN", in: zhTWTree), "安裝外掛…")

        let zhTWUpdate = try session.command("installPlugin", args: ["path": themeFile.path])
        XCTAssertEqual(zhTWUpdate["statusMessage"] as? String, "已更新外掛：I18N Ocean")
        let zhTWBadDrop = try session.command("dropFiles", args: ["paths": [badFile.path]])
        XCTAssertTrue((zhTWBadDrop["statusMessage"] as? String)?.hasPrefix("外掛安裝失敗：") == true)

        // Trigger watcher reload in zh_TW
        try """
        {
          "kind": "theme",
          "id": "i18nOcean",
          "displayName": "I18N Ocean v3",
          "colors": { "cursorColor": "#3b82f6" }
        }
        """.write(to: pluginsDir.appendingPathComponent("i18nOcean/manifest.tsplugin.json"), atomically: true, encoding: .utf8)
        let zhTWWatcherDeadline = Date().addingTimeInterval(4.0)
        var zhTWState = try session.state()
        while (zhTWState["pluginWatcherReloadCount"] as? Int ?? 0) < 2 && Date() < zhTWWatcherDeadline {
            Thread.sleep(forTimeInterval: 0.04)
            zhTWState = try session.state()
        }
        XCTAssertEqual(zhTWState["statusMessage"] as? String, "已重新載入外掛。")
        _ = try session.command("stopPluginWatcher")
    }
}
