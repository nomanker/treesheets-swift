import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 46 E2E tests covering:
/// 1. Portable `.tsplugin.zip` plugin archive export (`PluginBundleArchiver` / `exportUserPlugin`),
///    uninstall, and full round-trip re-import via BOTH `installPlugin` and canvas drag-and-drop
///    (`handleDroppedFiles`) for all 3 user plugin kinds (`.metal` transition, `.lobster` script,
///    and `"kind": "theme"` color palette), plus built-in export protection and plain `.zip` handling.
/// 2. Strict ZIP security: rejecting zip-slip (`../escape.txt`), absolute path (`/tmp/...`),
///    escaping Unix symlink archive entries, entry-count bomb (> 256 files), and corrupt `.tsplugin.zip`
///    archives without writing a single byte into `plugins/`.
/// 3. Configurable Spatial Depth HUD visibility (`SHOWDEPTHHUD`): default `true`, 0-document enabled
///    menu item in `View > Hierarchy Transition`, `isCommandChecked("SHOWDEPTHHUD")`, `MANAGEPLUGINS`
///    dialog state, persistence across app restart, and full `zh_CN` / `zh_TW` localization parity.
final class Wave46PluginZipArchiveAndHUDToggleE2ETests: XCTestCase {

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
        let bundleDir = Bundle(for: Wave46PluginZipArchiveAndHUDToggleE2ETests.self).bundleURL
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
            throw NSError(domain: "Wave46E2E", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for headless TreeSheetsApp"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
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

    // MARK: - Pure Swift Deterministic Stored-ZIP Builder (for Security & Round-Trip Tests)

    private struct RawZipEntry {
        let name: String
        let payload: Data
        let unixMode: UInt32
    }

    private static func ieeeCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xEDB88320
                } else {
                    crc >>= 1
                }
            }
        }
        return ~crc
    }

    private static func appendLE16(_ out: inout Data, _ v: UInt16) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendLE32(_ out: inout Data, _ v: UInt32) {
        out.append(UInt8(v & 0xFF))
        out.append(UInt8((v >> 8) & 0xFF))
        out.append(UInt8((v >> 16) & 0xFF))
        out.append(UInt8((v >> 24) & 0xFF))
    }

    private static func buildStoredZip(entries: [RawZipEntry]) -> Data {
        var archive = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let crc = ieeeCRC32(entry.payload)
            let size = UInt32(entry.payload.count)
            let localOffset = UInt32(archive.count)

            // Local File Header (`0x04034b50`)
            appendLE32(&archive, 0x04034b50)
            appendLE16(&archive, 20)                  // version needed
            appendLE16(&archive, 0x0800)              // UTF-8 flag
            appendLE16(&archive, 0)                   // stored (method 0)
            appendLE16(&archive, 0)                   // mod time
            appendLE16(&archive, 0)                   // mod date
            appendLE32(&archive, crc)
            appendLE32(&archive, size)                // compressed size
            appendLE32(&archive, size)                // uncompressed size
            appendLE16(&archive, UInt16(nameData.count))
            appendLE16(&archive, 0)                   // extra len
            archive.append(nameData)
            archive.append(entry.payload)

            // Central Directory Header (`0x02014b50`)
            appendLE32(&centralDirectory, 0x02014b50)
            appendLE16(&centralDirectory, (3 << 8) | 20) // Unix creator (3), version 2.0
            appendLE16(&centralDirectory, 20)            // version needed
            appendLE16(&centralDirectory, 0x0800)        // UTF-8 flag
            appendLE16(&centralDirectory, 0)             // stored
            appendLE16(&centralDirectory, 0)             // mod time
            appendLE16(&centralDirectory, 0)             // mod date
            appendLE32(&centralDirectory, crc)
            appendLE32(&centralDirectory, size)
            appendLE32(&centralDirectory, size)
            appendLE16(&centralDirectory, UInt16(nameData.count))
            appendLE16(&centralDirectory, 0)             // extra len
            appendLE16(&centralDirectory, 0)             // comment len
            appendLE16(&centralDirectory, 0)             // disk number start
            appendLE16(&centralDirectory, 0)             // internal attrs
            appendLE32(&centralDirectory, entry.unixMode << 16)
            appendLE32(&centralDirectory, localOffset)
            centralDirectory.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDirectory.count)
        archive.append(centralDirectory)

        // End of Central Directory (`0x06054b50`)
        appendLE32(&archive, 0x06054b50)
        appendLE16(&archive, 0)
        appendLE16(&archive, 0)
        appendLE16(&archive, UInt16(entries.count))
        appendLE16(&archive, UInt16(entries.count))
        appendLE32(&archive, cdSize)
        appendLE32(&archive, cdOffset)
        appendLE16(&archive, 0)

        return archive
    }

    private static func customShaderMSL(marker: String) -> String {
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
            float t = clamp(u.timing.x, 0.0, 1.0);
            float4 a = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 b = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            return mix(a, b, smoothstep(0.0, 1.0, t));
        }
        """
    }

    // MARK: - 1. Export -> Uninstall -> Re-Import `.tsplugin.zip` Round-Trip (Install + Drag-and-Drop)

    func testExportUninstallAndReimportPluginZipRoundTripForAllThreeKindsE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave46-roundtrip-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let sourceDir = tempDir.appendingPathComponent("source-bundles", isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exported-zips", isDirectory: true)
        try fm.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("NEW")

        // Verify Spatial Gather & Disperse remains the #1 default transition plugin!
        let initialState = try session.command("getState")
        XCTAssertEqual(initialState["hierarchyTransitionPluginID"] as? String, "spatialGather")
        XCTAssertEqual((initialState["transitionPluginIDs"] as? [String])?.first, "spatialGather")

        // A. Prepare & install 3 custom user plugins: `.metal` transition, `.lobster` script, `"kind": "theme"`
        let shaderMarker = "WAVE46_AURORA_SHADER_V1"
        let transDir = sourceDir.appendingPathComponent("aurora-transition", isDirectory: true)
        try fm.createDirectory(at: transDir, withIntermediateDirectories: true)
        try """
        {
          "kind": "transition",
          "id": "auroraWave",
          "displayName": "Aurora Wave",
          "description": "Custom Wave 46 Metal shader transition.",
          "duration": 0.34,
          "basePreset": "spatialGather",
          "shaderFile": "aurora.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: transDir.appendingPathComponent("manifest.tsplugin.json"), atomically: true, encoding: .utf8)
        try Self.customShaderMSL(marker: shaderMarker).write(
            to: transDir.appendingPathComponent("aurora.metal"),
            atomically: true,
            encoding: .utf8
        )

        let scriptDir = sourceDir.appendingPathComponent("stamp-script", isDirectory: true)
        try fm.createDirectory(at: scriptDir, withIntermediateDirectories: true)
        try """
        {
          "kind": "script",
          "id": "wave46Stamper",
          "displayName": "Wave 46 Stamper",
          "description": "Stamps cell[0] for Wave 46 archive round-trip verification.",
          "scriptFile": "stamp.lobster",
          "version": "2.0.0",
          "author": "Wave46"
        }
        """.write(to: scriptDir.appendingPathComponent("manifest.tsplugin.json"), atomically: true, encoding: .utf8)
        try """
        import std
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("WAVE46_ZIP_ROUNDTRIP_OK")
        ts.set_status_message("Wave46 stamp complete")
        """.write(to: scriptDir.appendingPathComponent("stamp.lobster"), atomically: true, encoding: .utf8)

        let themeManifestURL = sourceDir.appendingPathComponent("emerald_dusk.tsplugin.json")
        try """
        {
          "kind": "theme",
          "id": "emeraldDusk",
          "displayName": "Emerald Dusk",
          "description": "Custom emerald & amber palette for Wave 46 archive round-trip.",
          "version": "1.1.0",
          "author": "Wave46",
          "colors": {
            "cursorColor": "#10b981",
            "linkColor": "#f59e0b",
            "searchColor": "#ef4444"
          }
        }
        """.write(to: themeManifestURL, atomically: true, encoding: .utf8)

        _ = try session.command("installPlugin", args: ["path": transDir.path])
        _ = try session.command("installPlugin", args: ["path": scriptDir.path])
        _ = try session.command("installPlugin", args: ["path": themeManifestURL.path])

        // B. Export all 3 user plugins to `.tsplugin.zip` archives
        let transZipURL = exportDir.appendingPathComponent("auroraWave.tsplugin.zip")
        let scriptZipURL = exportDir.appendingPathComponent("wave46Stamper.tsplugin.zip")
        let themeZipURL = exportDir.appendingPathComponent("emeraldDusk.tsplugin.zip")

        let expTrans = try session.command("exportUserPlugin", args: [
            "kind": "transition",
            "id": "auroraWave",
            "path": transZipURL.path
        ])
        XCTAssertEqual(expTrans["statusMessage"] as? String, "Plugin exported: Aurora Wave")
        XCTAssertEqual(expTrans["lastExportedPluginArchiveURL"] as? String, transZipURL.standardizedFileURL.path)
        XCTAssertTrue(fm.fileExists(atPath: transZipURL.path))
        let expTransInfo = try XCTUnwrap(expTrans["exportedPlugin"] as? [String: Any])
        XCTAssertEqual((expTransInfo["archivedFiles"] as? [String])?.sorted(), ["aurora.metal", "manifest.tsplugin.json"])

        let expScript = try session.command("exportUserPlugin", args: [
            "kind": "script",
            "id": "wave46Stamper",
            "path": scriptZipURL.path
        ])
        XCTAssertEqual(expScript["statusMessage"] as? String, "Plugin exported: Wave 46 Stamper")
        XCTAssertTrue(fm.fileExists(atPath: scriptZipURL.path))
        let expScriptInfo = try XCTUnwrap(expScript["exportedPlugin"] as? [String: Any])
        XCTAssertEqual((expScriptInfo["archivedFiles"] as? [String])?.sorted(), ["manifest.tsplugin.json", "stamp.lobster"])

        let expTheme = try session.command("exportUserPlugin", args: [
            "kind": "theme",
            "id": "emeraldDusk",
            "path": themeZipURL.path
        ])
        XCTAssertEqual(expTheme["statusMessage"] as? String, "Plugin exported: Emerald Dusk")
        XCTAssertTrue(fm.fileExists(atPath: themeZipURL.path))
        let expThemeInfo = try XCTUnwrap(expTheme["exportedPlugin"] as? [String: Any])
        XCTAssertEqual(expThemeInfo["archivedFiles"] as? [String], ["manifest.tsplugin.json"])

        // Built-in plugins MUST be protected from export
        let builtInTransExportURL = exportDir.appendingPathComponent("spatialGather.tsplugin.zip")
        let builtInTransReply = try session.commandRaw("exportUserPlugin", args: [
            "kind": "transition",
            "id": "spatialGather",
            "path": builtInTransExportURL.path
        ])
        XCTAssertEqual(builtInTransReply["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: builtInTransExportURL.path))

        let builtInThemeExportURL = exportDir.appendingPathComponent("classic.tsplugin.zip")
        let builtInThemeReply = try session.commandRaw("exportUserPlugin", args: [
            "kind": "theme",
            "id": "classic",
            "path": builtInThemeExportURL.path
        ])
        XCTAssertEqual(builtInThemeReply["ok"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: builtInThemeExportURL.path))

        // C. Uninstall all 3 plugins completely and verify they are gone
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "auroraWave"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "wave46Stamper"])
        let afterUninstallAll = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "emeraldDusk"])
        XCTAssertEqual((afterUninstallAll["loadedUserTransitionPlugins"] as? [String]) ?? ["x"], [])
        XCTAssertEqual((afterUninstallAll["scriptPlugins"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((afterUninstallAll["loadedUserThemePlugins"] as? [String]) ?? ["x"], [])

        // D. Re-import `.metal` transition `.tsplugin.zip` via `installPlugin` -> verify shader source fidelity!
        let reimportTrans = try session.command("installPlugin", args: ["path": transZipURL.path])
        XCTAssertEqual(reimportTrans["statusMessage"] as? String, "Plugin installed: Aurora Wave")
        XCTAssertEqual(reimportTrans["loadedUserTransitionPlugins"] as? [String], ["auroraWave"])
        XCTAssertEqual((reimportTrans["transitionPluginIDs"] as? [String])?.first, "spatialGather")
        let reimportTransInfo = try XCTUnwrap(reimportTrans["installedPlugin"] as? [String: Any])
        let reinstalledShaderPath = URL(fileURLWithPath: try XCTUnwrap(reimportTransInfo["destinationDirectory"] as? String))
            .appendingPathComponent("aurora.metal")
        let reinstalledShaderSource = try String(contentsOf: reinstalledShaderPath, encoding: .utf8)
        XCTAssertTrue(reinstalledShaderSource.contains(shaderMarker), "Custom .metal shader source must survive zip round-trip intact")

        // E. Re-import `.lobster` script `.tsplugin.zip` via canvas drag-and-drop (`dropFiles`) -> execute & verify!
        let beforeDropState = try session.command("getState")
        XCTAssertEqual(beforeDropState["dirty"] as? Bool, false)

        let dropScriptState = try session.command("dropFiles", args: ["paths": [scriptZipURL.path]])
        XCTAssertEqual(dropScriptState["statusMessage"] as? String, "Plugin installed: Wave 46 Stamper")
        XCTAssertEqual(dropScriptState["dirty"] as? Bool, false, "Dropping a .tsplugin.zip must install the plugin instead of pasting path into a cell")
        let reloadedScripts = try XCTUnwrap(dropScriptState["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(reloadedScripts.map { $0["id"] as? String }, ["wave46Stamper"])

        let afterScriptRun = try session.command("runScriptPlugin", args: ["id": "wave46Stamper", "path": [0]])
        XCTAssertEqual(afterScriptRun["cellText"] as? String, "WAVE46_ZIP_ROUNDTRIP_OK")
        XCTAssertEqual(afterScriptRun["statusMessage"] as? String, "Wave46 stamp complete")

        // F. Re-import `"kind": "theme"` `.tsplugin.zip` via canvas drag-and-drop (`dropFiles`) -> apply & verify colors!
        let dropThemeState = try session.command("dropFiles", args: ["paths": [themeZipURL.path]])
        XCTAssertEqual(dropThemeState["statusMessage"] as? String, "Plugin installed: Emerald Dusk")
        XCTAssertEqual(dropThemeState["loadedUserThemePlugins"] as? [String], ["emeraldDusk"])

        let afterThemeApply = try session.command("applyThemePlugin", args: ["id": "emeraldDusk"])
        XCTAssertEqual(afterThemeApply["activeThemePluginID"] as? String, "emeraldDusk")
        let colors = try XCTUnwrap(afterThemeApply["viewColors"] as? [String: Int])
        // `#10b981` -> 0xBBGGRR = 0x81b910; `#f59e0b` -> 0xBBGGRR = 0x0b9ef5; `#ef4444` -> 0x4444ef
        XCTAssertEqual(colors["cursorColor"], 0x81b910)
        XCTAssertEqual(colors["linkColor"], 0x0b9ef5)
        XCTAssertEqual(colors["searchColor"], 0x4444ef)

        // G. Plain `.zip` containing a valid plugin manifest installs via canvas drop, while unrelated `.zip` pastes path!
        let plainPluginZipURL = exportDir.appendingPathComponent("cobalt_plain.zip")
        let cobaltManifest = """
        {
          "kind": "theme",
          "id": "cobaltPlainZip",
          "displayName": "Cobalt Plain Zip",
          "colors": { "cursorColor": "#1d4ed8" }
        }
        """
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "manifest.tsplugin.json", payload: Data(cobaltManifest.utf8), unixMode: 0o100644)
        ]).write(to: plainPluginZipURL)

        let afterPlainPluginDrop = try session.command("dropFiles", args: ["paths": [plainPluginZipURL.path]])
        XCTAssertEqual(afterPlainPluginDrop["statusMessage"] as? String, "Plugin installed: Cobalt Plain Zip")
        let loadedThemes = (afterPlainPluginDrop["loadedUserThemePlugins"] as? [String]) ?? []
        XCTAssertTrue(loadedThemes.contains("cobaltPlainZip"))

        let unrelatedZipURL = exportDir.appendingPathComponent("ordinary_notes.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "readme.txt", payload: Data("just a normal archive".utf8), unixMode: 0o100644)
        ]).write(to: unrelatedZipURL)
        _ = try session.command("NEW")
        let afterUnrelatedZipDrop = try session.command("dropFiles", args: ["paths": [unrelatedZipURL.path], "path": [0]])
        XCTAssertEqual(afterUnrelatedZipDrop["cellText"] as? String, unrelatedZipURL.standardizedFileURL.path)
    }

    // MARK: - 2. Strict Zip-Slip, Absolute Path, Escaping Symlink & Bomb Security Tests

    func testPluginZipSecurityRejectsZipSlipSymlinkAbsolutePathAndBombWithoutWritingToPluginsE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave46-security-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let evilDir = tempDir.appendingPathComponent("evil-archives", isDirectory: true)
        try fm.createDirectory(at: evilDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("NEW")

        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let validManifestData = Data("""
        {
          "kind": "theme",
          "id": "maliciousPayload",
          "displayName": "Malicious Payload",
          "colors": { "cursorColor": "#ff0000" }
        }
        """.utf8)

        func pluginsDirectoryEntries() -> [String] {
            guard fm.fileExists(atPath: pluginsDir.path) else { return [] }
            let items = (try? fm.contentsOfDirectory(atPath: pluginsDir.path)) ?? []
            return items.filter { $0 != "README.txt" && !$0.hasPrefix(".") }.sorted()
        }

        XCTAssertEqual(pluginsDirectoryEntries(), [])

        // 1. Zip-Slip (`../escape.txt`)
        let zipSlipURL = evilDir.appendingPathComponent("zipslip.tsplugin.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "maliciousPayload/manifest.tsplugin.json", payload: validManifestData, unixMode: 0o100644),
            RawZipEntry(name: "../escape.txt", payload: Data("PWNED".utf8), unixMode: 0o100644)
        ]).write(to: zipSlipURL)

        let zipSlipReply = try session.commandRaw("installPlugin", args: ["path": zipSlipURL.path])
        XCTAssertEqual(zipSlipReply["ok"] as? Bool, false, "Zip-slip archive MUST be rejected")
        XCTAssertTrue(
            ((zipSlipReply["error"] as? String) ?? "").lowercased().contains("traversal"),
            "Expected path traversal rejection message, got: \(zipSlipReply["error"] ?? "nil")"
        )
        XCTAssertEqual(pluginsDirectoryEntries(), [], "Zero files must be written to plugins/ on zip-slip rejection")
        XCTAssertFalse(fm.fileExists(atPath: configDir.appendingPathComponent("escape.txt").path))

        // Also test dropping the zip-slip `.tsplugin.zip` onto the canvas
        let dropZipSlipState = try session.command("dropFiles", args: ["paths": [zipSlipURL.path]])
        XCTAssertTrue(
            ((dropZipSlipState["statusMessage"] as? String) ?? "").hasPrefix("Plugin install failed:"),
            "Canvas drop of zip-slip .tsplugin.zip must report Plugin install failed"
        )
        XCTAssertEqual(dropZipSlipState["dirty"] as? Bool, false)
        XCTAssertEqual(pluginsDirectoryEntries(), [])

        // 2. Absolute path (`/etc/evil_ts_escape.txt`)
        let absPathURL = evilDir.appendingPathComponent("abspath.tsplugin.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "maliciousPayload/manifest.tsplugin.json", payload: validManifestData, unixMode: 0o100644),
            RawZipEntry(name: "/tmp/wave46_abs_escape.txt", payload: Data("ABS_PWNED".utf8), unixMode: 0o100644)
        ]).write(to: absPathURL)

        let absReply = try session.commandRaw("installPlugin", args: ["path": absPathURL.path])
        XCTAssertEqual(absReply["ok"] as? Bool, false, "Absolute-path archive MUST be rejected")
        XCTAssertFalse(fm.fileExists(atPath: "/tmp/wave46_abs_escape.txt"))
        XCTAssertEqual(pluginsDirectoryEntries(), [])

        // 3. Escaping Symbolic Link entry (`S_IFLNK = 0o120000` pointing to `../../../outside.txt`)
        let symlinkZipURL = evilDir.appendingPathComponent("symlink_escape.tsplugin.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "maliciousPayload/manifest.tsplugin.json", payload: validManifestData, unixMode: 0o100644),
            RawZipEntry(name: "maliciousPayload/escape_link", payload: Data("../../../outside.txt".utf8), unixMode: 0o120777)
        ]).write(to: symlinkZipURL)

        let symlinkReply = try session.commandRaw("installPlugin", args: ["path": symlinkZipURL.path])
        XCTAssertEqual(symlinkReply["ok"] as? Bool, false, "Symlink-escape archive MUST be rejected")
        XCTAssertTrue(
            ((symlinkReply["error"] as? String) ?? "").lowercased().contains("symbolic link"),
            "Expected symbolic link rejection message, got: \(symlinkReply["error"] ?? "nil")"
        )
        XCTAssertEqual(pluginsDirectoryEntries(), [], "Zero files must be written to plugins/ on symlink rejection")

        // 4. Oversized entry-count bomb (> 256 files)
        var bombEntries: [RawZipEntry] = [
            RawZipEntry(name: "bomb/manifest.tsplugin.json", payload: validManifestData, unixMode: 0o100644)
        ]
        for i in 0..<260 {
            bombEntries.append(RawZipEntry(name: "bomb/file_\(i).txt", payload: Data("x".utf8), unixMode: 0o100644))
        }
        let bombZipURL = evilDir.appendingPathComponent("bomb_entries.tsplugin.zip")
        try Self.buildStoredZip(entries: bombEntries).write(to: bombZipURL)

        let bombReply = try session.commandRaw("installPlugin", args: ["path": bombZipURL.path])
        XCTAssertEqual(bombReply["ok"] as? Bool, false, "Archive exceeding 256 files MUST be rejected")
        XCTAssertEqual(pluginsDirectoryEntries(), [])

        // 5. Corrupt non-ZIP `.tsplugin.zip`
        let corruptZipURL = evilDir.appendingPathComponent("corrupt.tsplugin.zip")
        try Data("NOT_A_VALID_ZIP_FILE_HEADER".utf8).write(to: corruptZipURL)
        let corruptReply = try session.commandRaw("installPlugin", args: ["path": corruptZipURL.path])
        XCTAssertEqual(corruptReply["ok"] as? Bool, false, "Corrupt .tsplugin.zip MUST be rejected")
        XCTAssertEqual(pluginsDirectoryEntries(), [])
    }

    // MARK: - 3. `SHOWDEPTHHUD` Toggle Persistence, Menu Validation & `zh_CN` / `zh_TW` Localization

    func testShowSpatialDepthHUDTogglePersistenceMenusAndLocalizationE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave46-hud-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("l10n-exports", isDirectory: true)
        try fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Session 1: verify default true, 0-doc menu enabled, toggle OFF, and persist to disk
        do {
            let session1 = try launchHeadlessSession(configDir: configDir)
            defer { session1.stop() }
            _ = try session1.command("runCommand", args: ["id": "lang:en"])

            // Close any open documents to verify 0-doc enabled state!
            let state0 = try session1.command("getState")
            if (state0["openCount"] as? Int ?? 0) > 0 {
                _ = try session1.command("closeTab", args: ["allowFallback": false])
            }

            let zeroDocState = try session1.command("getState")
            XCTAssertEqual(zeroDocState["openCount"] as? Int, 0)
            XCTAssertEqual(zeroDocState["showSpatialDepthHUD"] as? Bool, true)
            XCTAssertEqual(zeroDocState["checkedSHOWDEPTHHUD"] as? Bool, true)

            let checkTrue = try session1.command("isCommandChecked", args: ["id": "SHOWDEPTHHUD"])
            XCTAssertEqual(checkTrue["checked"] as? Bool, true)

            let zeroMenus = try session1.getMenus()
            let viewMenu = try XCTUnwrap(findMenu(titled: "View", in: zeroMenus))
            let transSub = try XCTUnwrap(findSubmenu(titled: "Hierarchy Transition", in: (viewMenu["items"] as? [[String: Any]]) ?? []))
            let hudItem = try XCTUnwrap(findItem(id: "SHOWDEPTHHUD", in: (transSub["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(hudItem["title"] as? String, "Show Spatial Depth HUD")
            XCTAssertEqual(hudItem["enabled"] as? Bool, true, "SHOWDEPTHHUD must be enabled with 0 open documents")
            XCTAssertEqual(hudItem["checked"] as? Bool, true)

            // Verify `MANAGEPLUGINS` dialog exposes `showSpatialDepthHUD`
            let mgrBefore = try session1.command("runCommand", args: ["id": "MANAGEPLUGINS"])
            let dlgBefore = try XCTUnwrap(mgrBefore["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlgBefore["showSpatialDepthHUD"] as? Bool, true)

            // Toggle `SHOWDEPTHHUD` OFF
            _ = try session1.command("runCommand", args: ["id": "SHOWDEPTHHUD"])
            let afterOff = try session1.command("getState")
            XCTAssertEqual(afterOff["showSpatialDepthHUD"] as? Bool, false)
            XCTAssertEqual(afterOff["checkedSHOWDEPTHHUD"] as? Bool, false)

            let checkFalse = try session1.command("isCommandChecked", args: ["id": "SHOWDEPTHHUD"])
            XCTAssertEqual(checkFalse["checked"] as? Bool, false)

            let menusAfterOff = try session1.getMenus()
            let viewMenuOff = try XCTUnwrap(findMenu(titled: "View", in: menusAfterOff))
            let transSubOff = try XCTUnwrap(findSubmenu(titled: "Hierarchy Transition", in: (viewMenuOff["items"] as? [[String: Any]]) ?? []))
            let hudItemOff = try XCTUnwrap(findItem(id: "SHOWDEPTHHUD", in: (transSubOff["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(hudItemOff["checked"] as? Bool, false)

            // Confirm `preferences.json` persisted `showSpatialDepthHUD = false`
            let prefsURL = configDir.appendingPathComponent("preferences.json")
            let prefsObj = try XCTUnwrap(JSONSerialization.jsonObject(with: try Data(contentsOf: prefsURL)) as? [String: Any])
            XCTAssertEqual(prefsObj["showSpatialDepthHUD"] as? Bool, false)
        }

        // Session 2: relaunch on SAME `configDir` -> verify `showSpatialDepthHUD == false` persisted across restart!
        do {
            let session2 = try launchHeadlessSession(configDir: configDir)
            defer { session2.stop() }
            _ = try session2.command("NEW")

            let relaunched = try session2.command("getState")
            XCTAssertEqual(relaunched["showSpatialDepthHUD"] as? Bool, false)
            XCTAssertEqual(relaunched["checkedSHOWDEPTHHUD"] as? Bool, false)
            let prefs = try XCTUnwrap(relaunched["preferences"] as? [String: Bool])
            XCTAssertEqual(prefs["SHOWDEPTHHUD"], false)

            // Toggle back ON -> verify state & `MANAGEPLUGINS` sync
            _ = try session2.command("runCommand", args: ["id": "SHOWDEPTHHUD"])
            let backOn = try session2.command("getState")
            XCTAssertEqual(backOn["showSpatialDepthHUD"] as? Bool, true)
            XCTAssertEqual(backOn["checkedSHOWDEPTHHUD"] as? Bool, true)

            let mgrOn = try session2.command("runCommand", args: ["id": "MANAGEPLUGINS"])
            let dlgOn = try XCTUnwrap(mgrOn["activeDialog"] as? [String: Any])
            XCTAssertEqual(dlgOn["showSpatialDepthHUD"] as? Bool, true)

            // Install starter plugins & verify full `zh_CN` and `zh_TW` localization
            _ = try session2.command("installStarterPlugins")

            _ = try session2.command("runCommand", args: ["id": "lang:zh_CN"])
            let cnMenus = try session2.getMenus()
            let cnView = try XCTUnwrap(findMenu(titled: "视图", in: cnMenus))
            let cnTrans = try XCTUnwrap(findSubmenu(titled: "层级切换动画", in: (cnView["items"] as? [[String: Any]]) ?? []))
            let cnHUD = try XCTUnwrap(findItem(id: "SHOWDEPTHHUD", in: (cnTrans["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(cnHUD["title"] as? String, "显示空间层级指示器")
            XCTAssertEqual(cnHUD["checked"] as? Bool, true)

            let cnExport = try session2.command("exportUserPlugin", args: [
                "kind": "theme",
                "id": "starterSolarizedPaper",
                "path": exportDir.appendingPathComponent("cn_theme.tsplugin.zip").path
            ])
            XCTAssertEqual(cnExport["statusMessage"] as? String, "已导出插件：Starter Solarized Paper")

            _ = try session2.command("runCommand", args: ["id": "lang:zh_TW"])
            let twMenus = try session2.getMenus()
            let twView = try XCTUnwrap(findMenu(titled: "顯示方式", in: twMenus))
            let twTrans = try XCTUnwrap(findSubmenu(titled: "層級切換動畫", in: (twView["items"] as? [[String: Any]]) ?? []))
            let twHUD = try XCTUnwrap(findItem(id: "SHOWDEPTHHUD", in: (twTrans["items"] as? [[String: Any]]) ?? []))
            XCTAssertEqual(twHUD["title"] as? String, "顯示空間層級指示器")
            XCTAssertEqual(twHUD["checked"] as? Bool, true)

            let twExport = try session2.command("exportUserPlugin", args: [
                "kind": "script",
                "id": "starterWordCount",
                "path": exportDir.appendingPathComponent("tw_script.tsplugin.zip").path
            ])
            XCTAssertEqual(twExport["statusMessage"] as? String, "已匯出外掛：Starter Sheet Word Count")
        }
    }

    // MARK: - 4. Top-Level Unshared Bundle Isolation & Multi-Manifest Archive Rejection

    func testTopLevelPluginExportIsolatesSinglePluginAndMultiManifestZipRejectedE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave46-isolation-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempDir.appendingPathComponent("config", isDirectory: true)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        try fm.createDirectory(at: pluginsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: exportDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        // Place TWO independent top-level plugins directly inside `plugins/`
        try """
        {
          "kind": "transition",
          "id": "topLevelPrism",
          "displayName": "Top Level Prism",
          "duration": 0.25,
          "shaderFile": "prism.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """.write(to: pluginsDir.appendingPathComponent("top_prism.tsplugin.json"), atomically: true, encoding: .utf8)
        try Self.customShaderMSL(marker: "TOP_LEVEL_PRISM_ONLY").write(
            to: pluginsDir.appendingPathComponent("prism.metal"),
            atomically: true,
            encoding: .utf8
        )
        try """
        {
          "kind": "theme",
          "id": "siblingSecretTheme",
          "displayName": "Sibling Secret Theme",
          "colors": { "cursorColor": "#123456" }
        }
        """.write(to: pluginsDir.appendingPathComponent("sibling_secret.tsplugin.json"), atomically: true, encoding: .utf8)

        let session = try launchHeadlessSession(configDir: configDir)
        defer { session.stop() }
        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // Export ONLY `topLevelPrism` -> archive must contain ONLY manifest + `prism.metal`, NEVER `sibling_secret.tsplugin.json`!
        let prismZipURL = exportDir.appendingPathComponent("topLevelPrism.tsplugin.zip")
        let expResult = try session.command("exportUserPlugin", args: [
            "kind": "transition",
            "id": "topLevelPrism",
            "path": prismZipURL.path
        ])
        let expInfo = try XCTUnwrap(expResult["exportedPlugin"] as? [String: Any])
        XCTAssertEqual((expInfo["archivedFiles"] as? [String])?.sorted(), ["manifest.tsplugin.json", "prism.metal"])

        // Uninstall `topLevelPrism`, keep `siblingSecretTheme`, then re-import `prismZipURL` cleanly
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "topLevelPrism"])
        let reimport = try session.command("installPlugin", args: ["path": prismZipURL.path])
        XCTAssertEqual(reimport["loadedUserTransitionPlugins"] as? [String], ["topLevelPrism"])
        XCTAssertEqual(reimport["loadedUserThemePlugins"] as? [String], ["siblingSecretTheme"])

        // Multi-manifest ZIP archive MUST be rejected cleanly (ambiguous bundle)
        let multiZipURL = exportDir.appendingPathComponent("multi.tsplugin.zip")
        let themeA = Data("""
        {"kind":"theme","id":"multiA","displayName":"Multi A","colors":{"cursorColor":"#111111"}}
        """.utf8)
        let themeB = Data("""
        {"kind":"theme","id":"multiB","displayName":"Multi B","colors":{"cursorColor":"#222222"}}
        """.utf8)
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "multiA/manifest.tsplugin.json", payload: themeA, unixMode: 0o100644),
            RawZipEntry(name: "multiB/manifest.tsplugin.json", payload: themeB, unixMode: 0o100644)
        ]).write(to: multiZipURL)

        let multiReply = try session.commandRaw("installPlugin", args: ["path": multiZipURL.path])
        XCTAssertEqual(multiReply["ok"] as? Bool, false, "Multi-manifest archive MUST be rejected")
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("multiA").path))
        XCTAssertFalse(fm.fileExists(atPath: pluginsDir.appendingPathComponent("multiB").path))
    }
}
