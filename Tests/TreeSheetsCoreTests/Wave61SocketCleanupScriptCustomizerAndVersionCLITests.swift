import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 61 Headless E2E & CLI tests covering:
/// 1. Zero-leak `SIGTERM` agent socket & token cleanup (`TreeSheetsApplicationDelegate` signal sources +
///    `AgentSocketServer.start(endpointMarker:)`) and PID-wrap-safe `TestUnixSocketHelper.waitForAgentEndpoint(...)`
///    ignoring pre-existing stale PID sockets until a fresh `endpointMarker` is written.
/// 2. `TreeSheetsPluginKit` Inline User Script Metadata Customizer (`ScriptPluginEditor` /
///    `updateUserScriptMetadata`): atomic persistence preserving `scriptFile`/`id`/`kind`/extra keys,
///    immediate sync to `Script` menu, `CUSTKEY`, & Command Palette, clean execution after rename,
///    empty displayName & escaping symlink rejections, `en`/`zh_CN`/`zh_TW` localization, and
///    0 `AttributeGraph: cycle detected` warnings.
/// 3. Clean `--version` and `-v` CLI flags printing version string to `stdout` and exiting `0` cleanly
///    without launching GUI windows or IPC sockets.
final class Wave61SocketCleanupScriptCustomizerAndVersionCLITests: XCTestCase {

    // MARK: - Headless App Session Helper (using TestUnixSocketHelper.waitForAgentEndpoint & connectUnixStream)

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave61AgentClient")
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
                        throw NSError(domain: "Wave61AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave61AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave61AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave61AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave61AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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
        let bundleDir = Bundle(for: Wave61SocketCleanupScriptCustomizerAndVersionCLITests.self).bundleURL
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

    private func launchHeadlessSession(configDir: URL, files: [URL] = []) throws -> RunningWorkbenchSession {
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
        ] + files.map(\.path)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrHandle
        try proc.run()
        try? stderrHandle.close()

        let endpoint: (socketPath: String, token: String)
        do {
            endpoint = try TestUnixSocketHelper.waitForAgentEndpoint(
                process: proc,
                endpointMarker: endpointFile,
                timeout: 15.0
            )
        } catch {
            if proc.isRunning {
                proc.terminate()
                proc.waitUntilExit()
            }
            throw error
        }

        return RunningWorkbenchSession(
            process: proc,
            socketPath: endpoint.socketPath,
            tokenPath: endpoint.socketPath + ".token",
            token: endpoint.token,
            stderrURL: stderrURL
        )
    }

    private func flattenMenus(_ menus: [[String: Any]]) -> [String: [String: Any]] {
        var result: [String: [String: Any]] = [:]
        func walk(_ items: [[String: Any]]) {
            for item in items {
                if let id = item["id"] as? String, !id.isEmpty, id != "-" {
                    result[id] = item
                }
                if let children = item["items"] as? [[String: Any]] {
                    walk(children)
                }
            }
        }
        walk(menus)
        return result
    }

    // MARK: - 1. Zero-Leak SIGTERM Agent Socket Cleanup & PID-Wrap-Safe Endpoint Discovery E2E

    func testSIGTERMCleanlyUnlinksAgentSocketAndTokenZeroTmpLeakE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave61-sigterm-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // 1A. Launch headless `--isolated --agent`, confirm `.sock` & `.sock.token` exist and respond to ping
        let session = try launchHeadlessSession(configDir: tempRoot.appendingPathComponent("profile", isDirectory: true))
        let sockPath = session.socketPath
        let tokPath = session.tokenPath

        XCTAssertTrue(fm.fileExists(atPath: sockPath), "Agent .sock must exist while running")
        XCTAssertTrue(fm.fileExists(atPath: tokPath), "Agent .sock.token must exist while running")
        let ping = try session.request(cmd: "ping")
        XCTAssertEqual(ping["ok"] as? Bool, true)

        // Send SIGTERM directly (NOT graceful EXIT RPC) and wait for clean shutdown
        session.process.terminate()
        let exitDeadline = Date().addingTimeInterval(5.0)
        while session.process.isRunning && Date() < exitDeadline {
            Thread.sleep(forTimeInterval: 0.025)
        }
        XCTAssertFalse(session.process.isRunning, "TreeSheetsApp must exit cleanly on SIGTERM")
        XCTAssertEqual(session.process.terminationReason, .exit, "SIGTERM handler should perform clean exit(0)")
        XCTAssertEqual(session.process.terminationStatus, 0, "SIGTERM handler should exit with status 0")

        // Verify ZERO leaked files in /tmp/ for this process!
        XCTAssertFalse(
            fm.fileExists(atPath: sockPath),
            "SIGTERM must cleanly unlink agent socket \(sockPath)"
        )
        XCTAssertFalse(
            fm.fileExists(atPath: tokPath),
            "SIGTERM must cleanly unlink agent token \(tokPath)"
        )

        // 1B. Verify `TestUnixSocketHelper.waitForAgentEndpoint` ignores a pre-existing stale PID socket
        // until the child writes its fresh `endpointMarker` (preventing macOS PID wraparound `bad token`).
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["5"]
        sleeper.standardOutput = FileHandle.nullDevice
        sleeper.standardError = FileHandle.nullDevice
        try sleeper.run()
        defer {
            if sleeper.isRunning {
                sleeper.terminate()
                sleeper.waitUntilExit()
            }
        }

        let recycledPID = sleeper.processIdentifier
        let staleSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(recycledPID).sock"
        let staleTokPath = staleSockPath + ".token"
        let staleToken = String(repeating: "a", count: 32)
        defer {
            unlink(staleSockPath)
            unlink(staleTokPath)
        }
        fm.createFile(atPath: staleSockPath, contents: Data())
        try Data(staleToken.utf8).write(to: URL(fileURLWithPath: staleTokPath), options: .atomic)

        let freshMarker = tempRoot.appendingPathComponent("fresh-marker.txt")
        XCTAssertFalse(fm.fileExists(atPath: freshMarker.path))

        // Without `freshMarker`, `waitForAgentEndpoint` MUST ignore the stale PID files and time out!
        XCTAssertThrowsError(
            try TestUnixSocketHelper.waitForAgentEndpoint(
                process: sleeper,
                endpointMarker: freshMarker,
                timeout: 0.25,
                pollDelayMicroseconds: 15_000
            ),
            "waitForAgentEndpoint must NEVER fall back to stale /tmp/TreeSheets-agent-<user>-<pid>.sock before endpointMarker is written"
        )

        // Now write a fresh socket + 32-hex token + endpointMarker and confirm immediate discovery
        let freshSockPath = tempRoot.appendingPathComponent("fresh-agent.sock").path
        let freshTokPath = freshSockPath + ".token"
        let freshToken = "0123456789abcdef0123456789abcdef"
        fm.createFile(atPath: freshSockPath, contents: Data())
        try Data(freshToken.utf8).write(to: URL(fileURLWithPath: freshTokPath), options: .atomic)
        try Data(freshSockPath.utf8).write(to: freshMarker, options: .atomic)

        let discovered = try TestUnixSocketHelper.waitForAgentEndpoint(
            process: sleeper,
            endpointMarker: freshMarker,
            timeout: 2.0,
            pollDelayMicroseconds: 15_000
        )
        XCTAssertEqual(discovered.socketPath, freshSockPath)
        XCTAssertEqual(discovered.token, freshToken)
    }

    // MARK: - 2. Inline User Script Metadata Customizer E2E

    func testUserScriptMetadataCustomizerPersistenceMenuSyncSymlinkGuardAndLocalizationE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave61-script-customizer-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("profile", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let session = try launchHeadlessSession(configDir: configDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 2A. Scaffold a user `.lobster` script plugin via `createUserPlugin`
        let createState = try session.command("createUserPlugin", args: [
            "kind": "script",
            "id": "wave61Script",
            "displayName": "Wave61 Initial Script",
            "description": "Initial description",
            "author": "Initial Author"
        ])
        let created = try XCTUnwrap(createState["createdPlugin"] as? [String: Any])
        let scriptID = try XCTUnwrap(created["id"] as? String)
        let manifestPath = try XCTUnwrap(created["manifestPath"] as? String)
        let scriptAssetPath = try XCTUnwrap(created["assetPath"] as? String)
        XCTAssertEqual(scriptID, "wave61Script")

        // Write a deterministic Lobster script and inject an extra custom key into `.tsplugin.json`
        let lobsterSource = """
        import std
        ts.goto_root()
        ts.set_status_message("Wave61 Script Executed OK")
        """
        try Data(lobsterSource.utf8).write(to: URL(fileURLWithPath: scriptAssetPath), options: .atomic)

        let manifestURL = URL(fileURLWithPath: manifestPath)
        let origData = try Data(contentsOf: manifestURL)
        var origJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: origData) as? [String: Any])
        let originalScriptFile = try XCTUnwrap(origJSON["scriptFile"] as? String)
        origJSON["x-customScriptMeta"] = "wave61-preserved"
        var patched = try JSONSerialization.data(withJSONObject: origJSON, options: [.prettyPrinted, .sortedKeys])
        patched.append(0x0A)
        try patched.write(to: manifestURL, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        // 2B. Update `displayName`, `description`, `author`, `version` via `updateUserScriptMetadata`
        let updatedState = try session.command("updateUserScriptMetadata", args: [
            "id": scriptID,
            "displayName": "Wave61 Polished Script",
            "description": "Transforms outline cells cleanly.",
            "author": "TreeSheets Studio",
            "version": "2.4.0"
        ])
        XCTAssertEqual(
            updatedState["statusMessage"] as? String,
            "Updated script metadata for Wave61 Polished Script."
        )
        let updatedScript = try XCTUnwrap(updatedState["updatedScript"] as? [String: Any])
        XCTAssertEqual(updatedScript["id"] as? String, scriptID)
        XCTAssertEqual(updatedScript["displayName"] as? String, "Wave61 Polished Script")
        XCTAssertEqual(updatedScript["description"] as? String, "Transforms outline cells cleanly.")
        XCTAssertEqual(updatedScript["author"] as? String, "TreeSheets Studio")
        XCTAssertEqual(updatedScript["version"] as? String, "2.4.0")

        // Confirm `spatialGather` remains #1 default!
        XCTAssertEqual(updatedState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // Verify on-disk `.tsplugin.json` preserves `kind`, `id`, `scriptFile`, `x-customScriptMeta`
        let diskData = try Data(contentsOf: manifestURL)
        let diskJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: diskData) as? [String: Any])
        XCTAssertEqual(diskJSON["kind"] as? String, "script")
        XCTAssertEqual(diskJSON["id"] as? String, scriptID)
        XCTAssertEqual(diskJSON["scriptFile"] as? String, originalScriptFile)
        XCTAssertEqual(diskJSON["x-customScriptMeta"] as? String, "wave61-preserved")
        XCTAssertEqual(diskJSON["displayName"] as? String, "Wave61 Polished Script")
        XCTAssertEqual(diskJSON["description"] as? String, "Transforms outline cells cleanly.")
        XCTAssertEqual(diskJSON["author"] as? String, "TreeSheets Studio")
        XCTAssertEqual(diskJSON["version"] as? String, "2.4.0")

        // 2C. Verify live `Script` menu reflects the new display name immediately
        let menusResult = try session.command("getMenus")
        let menus = try XCTUnwrap(menusResult["menus"] as? [[String: Any]])
        let flatMenus = flattenMenus(menus)
        let scriptMenuItem = try XCTUnwrap(
            flatMenus["pluginscript:\(scriptID)"],
            "Updated script plugin must appear in Script menu under pluginscript:\(scriptID)"
        )
        XCTAssertEqual(scriptMenuItem["title"] as? String, "Wave61 Polished Script")

        // Verify Command Palette (`quickJumpEntries` with `>`) reflects the new display name immediately
        let paletteResult = try session.command("quickJumpEntries", args: ["query": ">Wave61 Polished"])
        let paletteEntries = try XCTUnwrap(paletteResult["entries"] as? [[String: Any]])
        XCTAssertTrue(
            paletteEntries.contains { ($0["commandID"] as? String) == "pluginscript:\(scriptID)" && ($0["title"] as? String)?.contains("Wave61 Polished Script") == true },
            "Command Palette must reflect renamed script displayName immediately, got: \(paletteEntries)"
        )

        // Verify `CUSTKEY` dialog lists the new display name immediately
        let custKeyState = try session.command("runCommand", args: ["id": "CUSTKEY"])
        let custKeyDialog = try XCTUnwrap(custKeyState["activeDialog"] as? [String: Any])
        let custCommands = try XCTUnwrap(custKeyDialog["customizableCommands"] as? [[String: Any]])
        let custScriptEntry = try XCTUnwrap(custCommands.first { ($0["id"] as? String) == "pluginscript:\(scriptID)" })
        XCTAssertTrue(
            ((custScriptEntry["title"] as? String) ?? "").contains("Wave61 Polished Script"),
            "CUSTKEY must reflect renamed script displayName, got: \(custScriptEntry)"
        )

        // 2D. Verify the script still executes cleanly after metadata update
        let execState = try session.command("runScriptPlugin", args: ["id": scriptID])
        XCTAssertEqual(execState["statusMessage"] as? String, "Wave61 Script Executed OK")

        // 2E. Verify `MANAGEPLUGINS` dialog exposes `canCustomizeScript` & English customizer labels
        let enPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDialog = try XCTUnwrap(enPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDialog["customizeScriptLabel"] as? String, "Customize Script")
        XCTAssertEqual(enDialog["descriptionLabel"] as? String, "Description")
        XCTAssertEqual(enDialog["authorLabel"] as? String, "Author")
        XCTAssertEqual(enDialog["versionLabel"] as? String, "Version")
        let enScripts = try XCTUnwrap(enDialog["scriptPlugins"] as? [[String: Any]])
        let enScriptRow = try XCTUnwrap(enScripts.first { ($0["id"] as? String) == scriptID })
        XCTAssertEqual(enScriptRow["canCustomizeScript"] as? Bool, true)
        XCTAssertEqual(enScriptRow["displayName"] as? String, "Wave61 Polished Script")
        XCTAssertEqual(enScriptRow["description"] as? String, "Transforms outline cells cleanly.")
        XCTAssertEqual(enScriptRow["author"] as? String, "TreeSheets Studio")
        XCTAssertEqual(enScriptRow["version"] as? String, "2.4.0")

        // 2F. Validation rejection: empty / whitespace-only displayName
        let rejectEmptyName = try session.commandRaw("updateUserScriptMetadata", args: [
            "id": scriptID,
            "displayName": "   \t  ",
            "description": "Should fail",
            "author": "Nobody",
            "version": "0.0.1"
        ])
        XCTAssertEqual(rejectEmptyName["ok"] as? Bool, false, "Empty/whitespace displayName must be rejected")

        // 2G. Escaping symlinked script manifest must be rejected cleanly without modifying outside file
        let outsideManifest = outsideDir.appendingPathComponent("evil-script.tsplugin.json")
        let outsideLobster = outsideDir.appendingPathComponent("evil.lobster")
        let evilManifestContent = """
        {
          "kind": "script",
          "id": "symlinkEscapeScript",
          "displayName": "Symlink Escape Script",
          "scriptFile": "evil.lobster",
          "description": "Untouched",
          "author": "External",
          "version": "1.0.0"
        }
        """
        try Data(evilManifestContent.utf8).write(to: outsideManifest, options: .atomic)
        try Data("import std\nts.set_status_message(\"noop\")\n".utf8).write(to: outsideLobster, options: .atomic)

        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let symlinkFolder = pluginsDir.appendingPathComponent("symlink-escape-script", isDirectory: true)
        try fm.createDirectory(at: symlinkFolder, withIntermediateDirectories: true)
        let symlinkManifest = symlinkFolder.appendingPathComponent("manifest.tsplugin.json")
        let localLobster = symlinkFolder.appendingPathComponent("evil.lobster")
        try fm.createSymbolicLink(at: symlinkManifest, withDestinationURL: outsideManifest)
        try Data("import std\nts.set_status_message(\"noop\")\n".utf8).write(to: localLobster, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        let rejectSymlink = try session.commandRaw("updateUserScriptMetadata", args: [
            "id": "symlinkEscapeScript",
            "displayName": "Tampered",
            "description": "Tampered",
            "author": "Attacker",
            "version": "9.9.9"
        ])
        XCTAssertEqual(rejectSymlink["ok"] as? Bool, false, "Escaping symlinked script manifest must be rejected")
        let outsideAfter = try String(contentsOf: outsideManifest, encoding: .utf8)
        XCTAssertEqual(outsideAfter, evilManifestContent, "Outside symlink target must remain 100% unmodified")

        // 2H. Verify `zh_CN` and `zh_TW` localization in status messages & Plugins Manager labels
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let cnUpdate = try session.command("updateUserScriptMetadata", args: [
            "id": scriptID,
            "displayName": "Wave61 Polished Script",
            "description": "中文脚本描述",
            "author": "TreeSheets Studio",
            "version": "2.4.1"
        ])
        XCTAssertEqual(cnUpdate["statusMessage"] as? String, "已更新脚本“Wave61 Polished Script”的元数据。")
        let cnPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDialog = try XCTUnwrap(cnPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDialog["customizeScriptLabel"] as? String, "自定义脚本")
        XCTAssertEqual(cnDialog["descriptionLabel"] as? String, "描述")
        XCTAssertEqual(cnDialog["authorLabel"] as? String, "作者")
        XCTAssertEqual(cnDialog["versionLabel"] as? String, "版本")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let twUpdate = try session.command("updateUserScriptMetadata", args: [
            "id": scriptID,
            "displayName": "Wave61 Polished Script",
            "description": "繁體腳本描述",
            "author": "TreeSheets Studio",
            "version": "2.4.2"
        ])
        XCTAssertEqual(twUpdate["statusMessage"] as? String, "已更新腳本「Wave61 Polished Script」的中繼資料。")
        let twPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDialog = try XCTUnwrap(twPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDialog["customizeScriptLabel"] as? String, "自訂腳本")
        XCTAssertEqual(twDialog["descriptionLabel"] as? String, "描述")
        XCTAssertEqual(twDialog["authorLabel"] as? String, "作者")
        XCTAssertEqual(twDialog["versionLabel"] as? String, "版本")

        // Verify `spatialGather` remains #1 default throughout
        XCTAssertEqual(twPluginsState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 3. `--version` / `-v` CLI Parity

    func testVersionCLIFlagPrintsVersionAndExitsZeroWithoutGUI() throws {
        let exe = try appExecutableURL()

        for flag in ["--version", "-v"] {
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            let proc = Process()
            proc.executableURL = exe
            proc.arguments = [flag]
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            let start = Date()
            try proc.run()
            proc.waitUntilExit()
            let elapsed = Date().timeIntervalSince(start)

            let stdoutText = String(data: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let stderrText = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""

            XCTAssertEqual(proc.terminationStatus, 0, "\(flag) must exit 0 cleanly")
            XCTAssertLessThan(elapsed, 2.0, "\(flag) must finish in < 2s without launching GUI (took \(elapsed)s)")
            XCTAssertTrue(stdoutText.contains("TreeSheets"), "\(flag) stdout must contain 'TreeSheets', got: \(stdoutText)")
            XCTAssertTrue(stdoutText.contains("2.24.14"), "\(flag) stdout must contain version '2.24.14', got: \(stdoutText)")
            XCTAssertTrue(stderrText.isEmpty, "\(flag) stderr must be empty, got: \(stderrText)")
        }
    }
}
