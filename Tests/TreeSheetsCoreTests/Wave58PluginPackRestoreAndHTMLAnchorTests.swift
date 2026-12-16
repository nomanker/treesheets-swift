import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 58 Core & Headless E2E tests covering:
/// 1. Full Multi-Plugin Backup Pack `.zip` Restore Round-Trip E2E:
///    - Scaffolds 3 user plugins (`.metal` transition, `.lobster` script, `"kind": "theme"`) ->
///      runs Wave 57 `exportAllUserPlugins` -> uninstalls all 3 (0 user plugins remain, `spatialGather` active) ->
///      restores via `restoreUserPluginsBackup`, unified `installPlugin` (`INSTALLPLUGIN`), and canvas drag-and-drop (`dropFiles`) ->
///      verifies all 3 plugins return cleanly with 0 Metal shader errors, `.lobster` script executes cleanly,
///      theme applies cleanly, `Restore Backup…` UI labels & `"Restored %d plugin(s) from backup."` status are localized
///      in `en`, `zh_CN`, and `zh_TW`, and 0 `AttributeGraph: cycle detected` warnings occur.
/// 2. Strict Backup Pack Security, All-or-Nothing Atomicity & Unrelated `.zip` Canvas Drop Regression:
///    - Rejects zip-slip (`../evil.txt`), Unix symlink (`S_IFLNK`), duplicate plugin IDs inside a pack,
///      partial-valid/partial-invalid backup packs, and ambiguous same-folder multi-manifest packs BEFORE mutating
///      `<userDataDirectory>/plugins/` (preserving existing plugins 100% untouched with zero leftover staging dirs).
///    - Dropping an unrelated regular `.zip` (no plugin manifests) onto the canvas still pastes its file path cleanly.
/// 3. Original C++ HTML Internal-Link Anchor & Export Parity Audit (`upstream/src/document.h:2182-2248`):
///    - Zoomed view (`view != []`) emits matching `id="cellN"` / `href="#cellN"` pairs ONLY for strict descendants
///      inside `exportroot` (including formula-evaluated targets), suppresses broken `#anchor` links for out-of-view
///      targets and self-targeting `viewRoot`, properly HTML-escapes `<title>` (`< > & "`), emits `<meta charset="UTF-8" />`,
///      `@media (prefers-color-scheme: dark)` CSS, and formats root background `#RRGGBB` from native `0xBBGGRR`.
final class Wave58PluginPackRestoreAndHTMLAnchorTests: XCTestCase {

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave58AgentClient")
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
                        throw NSError(domain: "Wave58AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave58AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave58AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave58AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave58AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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
        let bundleDir = Bundle(for: Wave58PluginPackRestoreAndHTMLAnchorTests.self).bundleURL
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
                throw NSError(domain: "Wave58Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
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
            throw NSError(domain: "Wave58Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, socketPath: sp, tokenPath: sp + ".token", token: tok, stderrURL: stderrURL)
    }

    // MARK: - Pure Swift Deterministic Stored-ZIP Builder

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
            appendLE16(&archive, 20)
            appendLE16(&archive, 0x0800)
            appendLE16(&archive, 0)
            appendLE16(&archive, 0)
            appendLE16(&archive, 0)
            appendLE32(&archive, crc)
            appendLE32(&archive, size)
            appendLE32(&archive, size)
            appendLE16(&archive, UInt16(nameData.count))
            appendLE16(&archive, 0)
            archive.append(nameData)
            archive.append(entry.payload)

            // Central Directory Header (`0x02014b50`)
            appendLE32(&centralDirectory, 0x02014b50)
            appendLE16(&centralDirectory, (3 << 8) | 20)
            appendLE16(&centralDirectory, 20)
            appendLE16(&centralDirectory, 0x0800)
            appendLE16(&centralDirectory, 0)
            appendLE16(&centralDirectory, 0)
            appendLE16(&centralDirectory, 0)
            appendLE32(&centralDirectory, crc)
            appendLE32(&centralDirectory, size)
            appendLE32(&centralDirectory, size)
            appendLE16(&centralDirectory, UInt16(nameData.count))
            appendLE16(&centralDirectory, 0)
            appendLE16(&centralDirectory, 0)
            appendLE16(&centralDirectory, 0)
            appendLE16(&centralDirectory, 0)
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

    // MARK: - 1. Full Backup <-> Restore Round-Trip E2E (RPC + INSTALLPLUGIN + Canvas Drop + i18n)

    func testPluginBackupPackRestoreRoundTripE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("treesheets-wave58-pack-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: profileDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("NEW")

        // Verify Spatial Gather & Disperse remains the #1 default transition plugin
        let initialState = try session.inspect()
        XCTAssertEqual(initialState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((initialState["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")
        XCTAssertEqual(initialState["userPluginCount"] as? Int, 0)

        // A. Scaffold 3 user plugins: `.metal` transition, `.lobster` script, `.theme` color palette
        _ = try session.command("createUserPlugin", args: [
            "kind": "transition",
            "displayName": "Wave58 Aurora",
            "id": "wave58-aurora",
            "description": "Custom Wave 58 Metal transition"
        ])
        _ = try session.command("createUserPlugin", args: [
            "kind": "script",
            "displayName": "Wave58 Counter",
            "id": "wave58-counter",
            "description": "Custom Wave 58 Lobster script"
        ])
        let afterScaffold = try session.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Wave58 Ocean",
            "id": "wave58-ocean",
            "description": "Custom Wave 58 theme palette"
        ])
        XCTAssertEqual(afterScaffold["userPluginCount"] as? Int, 3)
        XCTAssertEqual((afterScaffold["pluginShaderErrors"] as? [String: String])?.count ?? 0, 0)
        XCTAssertEqual((afterScaffold["pluginDiagnostics"] as? [String])?.count ?? 0, 0)
        XCTAssertEqual((afterScaffold["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")

        // B. Export full user-plugin pack via Wave 57 `exportAllUserPlugins`
        let backupZipURL = tempDir.appendingPathComponent("treesheets-plugins-backup.zip")
        let exportState = try session.command("exportAllUserPlugins", args: ["path": backupZipURL.path])
        XCTAssertEqual(exportState["statusMessage"] as? String, "Backed up 3 user plugin(s).")
        XCTAssertTrue(fm.fileExists(atPath: backupZipURL.path))
        let exportPack = try XCTUnwrap(exportState["exportedPluginPack"] as? [String: Any])
        XCTAssertEqual(exportPack["pluginCount"] as? Int, 3)

        // C. Uninstall all 3 user plugins and confirm clean empty state + spatialGather still active
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "wave58-aurora"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "wave58-counter"])
        let afterUninstall = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "wave58-ocean"])
        XCTAssertEqual(afterUninstall["userPluginCount"] as? Int, 0)
        XCTAssertEqual((afterUninstall["loadedUserTransitionPlugins"] as? [String]) ?? ["x"], [])
        XCTAssertEqual((afterUninstall["scriptPlugins"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((afterUninstall["loadedUserThemePlugins"] as? [String]) ?? ["x"], [])
        XCTAssertEqual(afterUninstall["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // Verify localized `Restore Backup…` UI button label in Plugins Manager sheet across en / zh_CN / zh_TW
        let enMgr = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDlg = try XCTUnwrap(enMgr["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDlg["restoreBackupLabel"] as? String, "Restore Backup…")
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let cnMgr = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDlg = try XCTUnwrap(cnMgr["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDlg["restoreBackupLabel"] as? String, "恢复备份…")
        _ = try session.command("dismissDialog")

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let twMgr = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDlg = try XCTUnwrap(twMgr["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDlg["restoreBackupLabel"] as? String, "還原備份…")
        _ = try session.command("dismissDialog")
        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // D. Restore via `restoreUserPluginsBackup` RPC (clean install of 3 plugins)
        let restoredEN = try session.command("restoreUserPluginsBackup", args: ["path": backupZipURL.path])
        XCTAssertEqual(restoredEN["statusMessage"] as? String, "Restored 3 plugin(s) from backup.")
        XCTAssertEqual(restoredEN["userPluginCount"] as? Int, 3)
        XCTAssertEqual((restoredEN["pluginShaderErrors"] as? [String: String])?.count ?? 0, 0, "Restored .metal shader must compile with 0 errors")
        XCTAssertEqual((restoredEN["pluginDiagnostics"] as? [String])?.count ?? 0, 0)
        XCTAssertEqual(restoredEN["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((restoredEN["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")
        XCTAssertEqual(restoredEN["loadedUserTransitionPlugins"] as? [String], ["wave58-aurora"])
        XCTAssertEqual(restoredEN["loadedUserThemePlugins"] as? [String], ["wave58-ocean"])
        let restoredScripts = try XCTUnwrap(restoredEN["scriptPlugins"] as? [[String: Any]])
        XCTAssertEqual(restoredScripts.map { $0["id"] as? String }, ["wave58-counter"])

        let packReport = try XCTUnwrap(restoredEN["restoredPluginPack"] as? [String: Any])
        XCTAssertEqual(packReport["restoredCount"] as? Int, 3)
        XCTAssertEqual(packReport["installedCount"] as? Int, 3)
        XCTAssertEqual(packReport["upgradedCount"] as? Int, 0)

        // Verify restored `.lobster` script runs cleanly and restored `.theme` applies cleanly!
        let afterScriptRun = try session.command("runScriptPlugin", args: ["id": "wave58-counter"])
        XCTAssertTrue(
            ((afterScriptRun["statusMessage"] as? String) ?? "").contains("Wave58 Counter:"),
            "Restored .lobster script must execute cleanly; got: \(afterScriptRun["statusMessage"] ?? "nil")"
        )
        let afterThemeApply = try session.command("applyThemePlugin", args: ["id": "wave58-ocean"])
        XCTAssertEqual(afterThemeApply["activeThemePluginID"] as? String, "wave58-ocean")

        // Verify localized in-place upgrade restore status in `zh_CN` and `zh_TW`
        _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
        let restoredCN = try session.command("restoreUserPluginsBackup", args: ["path": backupZipURL.path])
        XCTAssertEqual(restoredCN["statusMessage"] as? String, "已从备份恢复 3 个插件。")
        let cnPackReport = try XCTUnwrap(restoredCN["restoredPluginPack"] as? [String: Any])
        XCTAssertEqual(cnPackReport["upgradedCount"] as? Int, 3)
        XCTAssertEqual(cnPackReport["installedCount"] as? Int, 0)

        _ = try session.command("runCommand", args: ["id": "lang:zh_TW"])
        let restoredTW = try session.command("restoreUserPluginsBackup", args: ["path": backupZipURL.path])
        XCTAssertEqual(restoredTW["statusMessage"] as? String, "已從備份還原 3 個外掛。")
        _ = try session.command("runCommand", args: ["id": "lang:en"])

        // E. Uninstall all 3 -> restore seamlessly via unified `installPlugin` (`INSTALLPLUGIN` path)
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "wave58-aurora"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "wave58-counter"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "wave58-ocean"])
        XCTAssertEqual((try session.inspect())["userPluginCount"] as? Int, 0)

        let viaInstallPlugin = try session.command("installPlugin", args: ["path": backupZipURL.path])
        XCTAssertEqual(viaInstallPlugin["statusMessage"] as? String, "Restored 3 plugin(s) from backup.")
        XCTAssertEqual(viaInstallPlugin["userPluginCount"] as? Int, 3)
        XCTAssertEqual((viaInstallPlugin["pluginShaderErrors"] as? [String: String])?.count ?? 0, 0)

        // F. Uninstall all 3 -> restore seamlessly via canvas drag-and-drop (`dropFiles`) without dirtying sheet!
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "wave58-aurora"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "wave58-counter"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "wave58-ocean"])
        _ = try session.command("NEW")
        XCTAssertEqual((try session.inspect())["dirty"] as? Bool, false)

        let viaDrop = try session.command("dropFiles", args: ["paths": [backupZipURL.path]])
        XCTAssertEqual(viaDrop["statusMessage"] as? String, "Restored 3 plugin(s) from backup.")
        XCTAssertEqual(viaDrop["dirty"] as? Bool, false, "Dropping a backup pack ZIP must restore plugins instead of pasting path")
        XCTAssertEqual(viaDrop["userPluginCount"] as? Int, 3)
        XCTAssertEqual((viaDrop["pluginShaderErrors"] as? [String: String])?.count ?? 0, 0)
        XCTAssertEqual(viaDrop["loadedUserTransitionPlugins"] as? [String], ["wave58-aurora"])
        XCTAssertEqual(viaDrop["loadedUserThemePlugins"] as? [String], ["wave58-ocean"])

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 2. Security, All-or-Nothing Atomicity & Unrelated `.zip` Canvas Drop Regression

    func testPluginBackupPackSecurityAtomicityAndUnrelatedZipDropE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("treesheets-wave58-sec-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let evilDir = tempDir.appendingPathComponent("evil-packs", isDirectory: true)
        try fm.createDirectory(at: profileDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: evilDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: profileDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("runCommand", args: ["id": "lang:en"])
        _ = try session.command("NEW")

        // Install 1 baseline plugin so we can verify rejected packs leave existing `plugins/` 100% untouched!
        _ = try session.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Baseline Safe Theme",
            "id": "baseline-safe"
        ])
        let initial = try session.inspect()
        let pluginsDir = URL(fileURLWithPath: try XCTUnwrap(initial["pluginsDirectory"] as? String), isDirectory: true)

        func visiblePluginEntries() -> [String] {
            let items = (try? fm.contentsOfDirectory(atPath: pluginsDir.path)) ?? []
            return items.filter { $0 != "README.txt" }.sorted()
        }
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"])

        let validThemeA = Data("""
        {"kind":"theme","id":"evilGoodA","displayName":"Good A","colors":{"cursorColor":"#22c55e"}}
        """.utf8)
        let validThemeB = Data("""
        {"kind":"theme","id":"evilGoodB","displayName":"Good B","colors":{"cursorColor":"#3b82f6"}}
        """.utf8)

        // 1. Zip-Slip (`../evil.txt`) inside backup pack
        let zipSlipPackURL = evilDir.appendingPathComponent("zipslip-backup.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "treesheets-plugins-backup/evilGoodA/manifest.tsplugin.json", payload: validThemeA, unixMode: 0o100644),
            RawZipEntry(name: "../evil.txt", payload: Data("ESCAPED".utf8), unixMode: 0o100644)
        ]).write(to: zipSlipPackURL)

        let zipSlipReply = try session.commandRaw("restoreUserPluginsBackup", args: ["path": zipSlipPackURL.path])
        XCTAssertEqual(zipSlipReply["ok"] as? Bool, false, "Backup pack with zip-slip MUST be rejected")
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"], "Existing plugins/ must remain untouched after zip-slip rejection")
        XCTAssertFalse(fm.fileExists(atPath: profileDir.appendingPathComponent("evil.txt").path))

        // 2. Unix Symlink (`S_IFLNK = 0o120777`) inside backup pack
        let symlinkPackURL = evilDir.appendingPathComponent("symlink-backup.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "treesheets-plugins-backup/evilGoodA/manifest.tsplugin.json", payload: validThemeA, unixMode: 0o100644),
            RawZipEntry(name: "treesheets-plugins-backup/evilGoodA/escape_link", payload: Data("../../../etc/passwd".utf8), unixMode: 0o120777)
        ]).write(to: symlinkPackURL)

        let symlinkReply = try session.commandRaw("restoreUserPluginsBackup", args: ["path": symlinkPackURL.path])
        XCTAssertEqual(symlinkReply["ok"] as? Bool, false, "Backup pack containing Unix symlink MUST be rejected")
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"], "Existing plugins/ must remain untouched after symlink rejection")

        // 3. Duplicate plugin ID inside the same backup pack
        let dupPackURL = evilDir.appendingPathComponent("duplicate-id-backup.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "treesheets-plugins-backup/folderOne/manifest.tsplugin.json", payload: validThemeA, unixMode: 0o100644),
            RawZipEntry(name: "treesheets-plugins-backup/folderTwo/manifest.tsplugin.json", payload: validThemeA, unixMode: 0o100644)
        ]).write(to: dupPackURL)

        let dupReply = try session.commandRaw("restoreUserPluginsBackup", args: ["path": dupPackURL.path])
        XCTAssertEqual(dupReply["ok"] as? Bool, false, "Backup pack with duplicate plugin IDs MUST be rejected")
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"], "Existing plugins/ must remain untouched after duplicate ID rejection")

        // 4. All-or-nothing atomicity: Plugin 1 valid (`evilGoodA`), Plugin 2 invalid (missing `.lobster` asset)
        let brokenScriptManifest = Data("""
        {"kind":"script","id":"brokenMissingScript","displayName":"Broken Script","scriptFile":"does_not_exist.lobster"}
        """.utf8)
        let partialBrokenURL = evilDir.appendingPathComponent("partial-invalid-backup.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "treesheets-plugins-backup/evilGoodA/manifest.tsplugin.json", payload: validThemeA, unixMode: 0o100644),
            RawZipEntry(name: "treesheets-plugins-backup/brokenMissingScript/manifest.tsplugin.json", payload: brokenScriptManifest, unixMode: 0o100644)
        ]).write(to: partialBrokenURL)

        let partialReply = try session.commandRaw("restoreUserPluginsBackup", args: ["path": partialBrokenURL.path])
        XCTAssertEqual(partialReply["ok"] as? Bool, false, "Backup pack with one invalid plugin MUST fail atomically")
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"], "Valid sibling plugin MUST NOT be half-installed when another plugin fails validation")

        // Also test dropping the partial-invalid backup onto the canvas: must report failure and leave plugins/ untouched
        let dropPartialState = try session.command("dropFiles", args: ["paths": [partialBrokenURL.path]])
        XCTAssertTrue(
            ((dropPartialState["statusMessage"] as? String) ?? "").hasPrefix("Plugin install failed:"),
            "Expected Plugin install failed status on canvas drop of broken backup pack"
        )
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"])

        // 5. Two manifests inside the exact same plugin subfolder -> rejected cleanly
        let sameDirPackURL = evilDir.appendingPathComponent("same-dir-multi.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "treesheets-plugins-backup/shared-dir/a.tsplugin.json", payload: validThemeA, unixMode: 0o100644),
            RawZipEntry(name: "treesheets-plugins-backup/shared-dir/b.tsplugin.json", payload: validThemeB, unixMode: 0o100644)
        ]).write(to: sameDirPackURL)

        let sameDirReply = try session.commandRaw("restoreUserPluginsBackup", args: ["path": sameDirPackURL.path])
        XCTAssertEqual(sameDirReply["ok"] as? Bool, false, "Two manifests in the exact same plugin subfolder MUST be rejected")
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"])

        // 6. Unrelated regular `.zip` (zero plugin manifests) dropped on canvas MUST still paste file path!
        let unrelatedZipURL = evilDir.appendingPathComponent("regular-archive.zip")
        try Self.buildStoredZip(entries: [
            RawZipEntry(name: "docs/notes.txt", payload: Data("Plain document archive".utf8), unixMode: 0o100644)
        ]).write(to: unrelatedZipURL)

        _ = try session.command("NEW")
        let afterUnrelatedDrop = try session.command("dropFiles", args: ["paths": [unrelatedZipURL.path], "path": [0]])
        XCTAssertEqual(afterUnrelatedDrop["cellText"] as? String, unrelatedZipURL.standardizedFileURL.path)
        XCTAssertEqual(visiblePluginEntries(), ["baseline-safe"])

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 3. Original C++ HTML Internal-Link Anchor Scoping & Escaping Parity Audit

    func testHTMLInternalLinkAnchorScopingAndEscapingAudit() throws {
        // Construct a sheet with:
        // - Root background `0x332211` (native 0xBBGGRR -> CSS `#112233`!)
        // - `[0]`: "OutsideTarget" (outside zoomed view `[1]`)
        // - `[1]`: "Section <Root>" (zoomed exportroot) containing a 3x1 subgrid:
        //   - `[1, 0]`: text with 4 internal links:
        //     1. "InsideTarget" -> target `[1, 1]` (strict descendant inside exportroot -> MUST emit anchor!)
        //     2. "OutsideTarget" -> target `[0]` (outside exportroot -> MUST NOT emit broken `#anchor`!)
        //     3. "Section <Root>" -> target `[1]` (exportroot itself -> MUST NOT emit anchor, matching `exportroot->IsParentOf(exportroot) == false`!)
        //     4. "99" -> target `[1, 2]` (formula `=90+9` inside exportroot -> MUST emit anchor!)
        //   - `[1, 1]`: "InsideTarget"
        //   - `[1, 2]`: "=90+9" (formula)
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.background = 0x332211
        sheet.root.modifyCell(at: [0]) { $0.text = "OutsideTarget" }
        sheet.root.modifyCell(at: [1]) { section in
            section.text = "Section <Root>"
            var sub = try! Grid(cols: 3, rows: 1, styleCell: section)
            let linkText = "GoIn | GoOut | GoSelf | GoCalc"
            sub.cells[0].text = linkText
            sub.cells[0].links = [
                TextLink(start: 0, length: 4, internalLink: true, target: "InsideTarget"),
                TextLink(start: 7, length: 5, internalLink: true, target: "OutsideTarget"),
                TextLink(start: 15, length: 6, internalLink: true, target: "Section <Root>"),
                TextLink(start: 24, length: 6, internalLink: true, target: "99")
            ]
            sub.cells[1].text = "InsideTarget"
            sub.cells[2].text = "=90+9"
            sub.cells[2].type = 6
            section.grid = sub
        }

        let evaluated = TreeSheetsFormulas.evaluateAll(in: sheet)
        XCTAssertEqual(evaluated[[1, 2]], "99")

        // A. Zoomed export (`view = [1]`) with special XML/HTML chars in filename
        let zoomedOut = TreeSheetsHTML.exportHTML(
            doc: sheet,
            view: [1],
            mode: .table,
            evaluated: evaluated,
            settings: HTMLSettings(
                font: "Verdana",
                fixedFont: "Courier New",
                filename: "Report <Q1> & \"Draft\".cts"
            )
        )

        // 1. `<title>` escaping, `<meta charset="UTF-8" />`, dark-mode `@media` CSS, and `0xBBGGRR` -> `#RRGGBB` background
        XCTAssertTrue(
            zoomedOut.page.contains("<title>export of TreeSheets file Report &lt;Q1&gt; &amp; &quot;Draft&quot;.cts</title>"),
            "HTML <title> must escape <, >, &, and \" matching C++ Text::htmlify"
        )
        XCTAssertTrue(zoomedOut.page.contains("<meta charset=\"UTF-8\" />"))
        XCTAssertTrue(zoomedOut.page.contains("@media (prefers-color-scheme: dark) {\n  html { filter: invert(1); }\n  img { filter: invert(1); }\n}"))
        XCTAssertTrue(
            zoomedOut.page.contains("<body style=\"background-color: #112233;\">"),
            "Native 0xBBGGRR (0x332211) must format as #112233 matching C++ SwapColor(root->cellcolor)"
        )

        // 2. In-view strict descendants (`InsideTarget` and formula `99`) MUST emit matching anchor + link pairs
        XCTAssertTrue(zoomedOut.fragment.contains("<a href=\"#cell0\">GoIn</a>"), "In-view target must emit #cell0 link")
        XCTAssertTrue(zoomedOut.fragment.contains("<a id=\"cell0\"></a>InsideTarget"), "In-view target must emit id=\"cell0\" anchor")
        XCTAssertTrue(zoomedOut.fragment.contains("<a href=\"#cell1\">GoCalc</a>"), "In-view formula target must emit #cell1 link")
        XCTAssertTrue(zoomedOut.fragment.contains("<a id=\"cell1\"></a>99"), "In-view formula target must emit id=\"cell1\" anchor")

        // 3. Out-of-view target (`OutsideTarget`) and self-targeting `viewRoot` (`Section <Root>`) MUST NOT emit broken `#anchor` links!
        XCTAssertFalse(zoomedOut.fragment.contains("GoOut</a>"), "Out-of-view target must render as plain text, never a broken #anchor link")
        XCTAssertTrue(zoomedOut.fragment.contains(" | GoOut | "), "Out-of-view link text must remain intact without <a>")
        XCTAssertFalse(zoomedOut.fragment.contains("GoSelf</a>"), "Self-targeting exportroot must not emit an anchor link")
        XCTAssertTrue(zoomedOut.fragment.contains(" | GoSelf | "))
        XCTAssertFalse(zoomedOut.fragment.contains("id=\"cell2\""), "Only the 2 strictly in-view targets should receive anchors")

        // B. Full-sheet export (`view = []`): now `OutsideTarget` and `Section <Root>` ARE strict descendants of root -> all 4 links resolve!
        let fullOut = TreeSheetsHTML.exportHTML(
            doc: sheet,
            view: [],
            mode: .table,
            evaluated: evaluated,
            settings: HTMLSettings(filename: "full.cts")
        )
        XCTAssertTrue(fullOut.fragment.contains("<a href=\"#cell0\">GoIn</a>"))
        XCTAssertTrue(fullOut.fragment.contains("<a href=\"#cell1\">GoOut</a>"))
        XCTAssertTrue(fullOut.fragment.contains("<a href=\"#cell2\">GoSelf</a>"))
        XCTAssertTrue(fullOut.fragment.contains("<a href=\"#cell3\">GoCalc</a>"))
        XCTAssertTrue(fullOut.fragment.contains("<a id=\"cell1\"></a>OutsideTarget"))
        XCTAssertTrue(fullOut.fragment.contains("<a id=\"cell2\"></a>Section &lt;Root&gt;"))
    }
}
