import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 62 Headless E2E & CLI tests covering:
/// 1. Live in-app `.metal` shader source editor (`readUserTransitionShaderSource` / `updateUserTransitionShaderSource`):
///    forking `radialIris`, reading/updating MSL atomically, live Metal GPU compile validation, broken-MSL error
///    detection + auto-clearing upon fix, `#1` default `spatialGather` preservation, built-in & escaping-symlink
///    guards, `en`/`zh_CN`/`zh_TW` localization, and 0 `AttributeGraph: cycle detected` warnings.
/// 2. Live in-app `.lobster` script source editor (`readUserScriptSource` / `updateUserScriptSource`):
///    scaffolding a script plugin, reading/updating `.lobster` source with `runImmediately: true`, immediate live
///    execution mutating document cells & status bar, atomic disk persistence, empty & escaping-symlink guards,
///    and `en`/`zh_CN`/`zh_TW` localization.
/// 3. Clean `--help` and `-h` CLI flags printing usage summary to `stdout` and exiting `0` in `< 2s` without GUI.
final class Wave62InAppPluginStudioAndHelpCLITests: XCTestCase {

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave62AgentClient")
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
                        throw NSError(domain: "Wave62AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave62AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave62AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave62AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave62AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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
        let bundleDir = Bundle(for: Wave62InAppPluginStudioAndHelpCLITests.self).bundleURL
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

    private func makeValidCustomShader(entryPoint: String, tintRGB: String) -> String {
        """
        // Wave 62 custom live-edited shader
        fragment float4 \(entryPoint)(
            TransitionVaryings in [[stage_in]],
            constant TransitionCompositeUniforms &u [[buffer(0)]],
            texture2d<float> outgoingTex [[texture(0)]],
            texture2d<float> incomingTex [[texture(1)]]
        ) {
            constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
            float2 vp = max(float2(1.0), u.viewportAndFlags.xy);
            float4 outLayer = sampleTransformedLayer(outgoingTex, s, in.viewPos, vp, u.outgoingTransform, 0.0);
            float4 inLayer = sampleTransformedLayer(incomingTex, s, in.viewPos, vp, u.incomingTransform, 0.0);
            float3 base = mix(outLayer.rgb, inLayer.rgb, clamp(u.timing.y, 0.0, 1.0));
            return float4(mix(base, float3(\(tintRGB)), 0.35), 1.0);
        }
        """
    }

    // MARK: - 1. In-App Metal Shader Editor E2E

    func testInAppMetalShaderEditorCompileHotSwapErrorDetectionAndSymlinkGuardE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave62-shader-studio-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        // 1A. Fork built-in `radialIris`
        let dupState = try session.command("duplicateBuiltInPlugin", args: [
            "kind": "transition",
            "sourceID": "radialIris"
        ])
        let duplicated = try XCTUnwrap(dupState["duplicatedPlugin"] as? [String: Any])
        let forkedID = try XCTUnwrap(duplicated["id"] as? String)
        let forkedDisplayName = try XCTUnwrap(duplicated["displayName"] as? String)
        let shaderAssetPath = try XCTUnwrap(duplicated["assetPath"] as? String)
        XCTAssertTrue(forkedID.hasPrefix("radialIris-custom"))
        XCTAssertEqual(dupState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // 1B. Read `.metal` source via `readUserTransitionShaderSource`
        let readState = try session.command("readUserTransitionShaderSource", args: ["id": forkedID])
        let shaderInfo = try XCTUnwrap(readState["shaderSource"] as? [String: Any])
        let entryPoint = try XCTUnwrap(shaderInfo["entryPoint"] as? String)
        let originalSource = try XCTUnwrap(shaderInfo["source"] as? String)
        XCTAssertEqual(shaderInfo["url"] as? String, URL(fileURLWithPath: shaderAssetPath).standardizedFileURL.path)
        XCTAssertFalse(entryPoint.isEmpty)
        XCTAssertTrue(originalSource.contains(entryPoint))

        // 1C. Edit shader to valid custom MSL via `updateUserTransitionShaderSource`
        let validEditedMSL = makeValidCustomShader(entryPoint: entryPoint, tintRGB: "0.15, 0.72, 0.90")
        let saveValidState = try session.command("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": validEditedMSL
        ])
        let updatedValid = try XCTUnwrap(saveValidState["updatedShader"] as? [String: Any])
        XCTAssertEqual(updatedValid["ok"] as? Bool, true)
        XCTAssertTrue(updatedValid["compileError"] is NSNull, "Valid MSL must produce nil compileError, got: \(updatedValid)")
        XCTAssertEqual(
            saveValidState["statusMessage"] as? String,
            "Saved and compiled shader for \(forkedDisplayName)."
        )
        XCTAssertEqual(saveValidState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // Verify `.metal` file updated atomically on disk
        let diskValid = try String(contentsOfFile: shaderAssetPath, encoding: .utf8)
        XCTAssertEqual(diskValid, validEditedMSL)

        // Verify `MANAGEPLUGINS` reports 0 `pluginShaderErrors` and exposes English studio labels
        let enPluginsOK = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDialogOK = try XCTUnwrap(enPluginsOK["activeDialog"] as? [String: Any])
        let enShaderErrorsOK = try XCTUnwrap(enDialogOK["pluginShaderErrors"] as? [String: Any])
        XCTAssertTrue(enShaderErrorsOK.isEmpty, "Valid edited shader must have 0 pluginShaderErrors, got: \(enShaderErrorsOK)")
        XCTAssertEqual(enDialogOK["editMetalShaderLabel"] as? String, "Edit Metal Shader")
        XCTAssertEqual(enDialogOK["shaderOKBadge"] as? String, "Shader OK")
        XCTAssertEqual(enDialogOK["saveAndCompileLabel"] as? String, "Save & Compile")

        // 1D. Write broken MSL -> verify non-nil compiler diagnostic surfaces in `pluginShaderErrors`
        let brokenMSL = """
        fragment float4 \(entryPoint)( {
            UNCLOSED_BROKEN_SHADER_WAVE62 ;;;
        """
        let saveBrokenState = try session.command("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": brokenMSL
        ])
        let updatedBroken = try XCTUnwrap(saveBrokenState["updatedShader"] as? [String: Any])
        XCTAssertEqual(updatedBroken["ok"] as? Bool, false)
        let brokenDiag = try XCTUnwrap(updatedBroken["compileError"] as? String)
        XCTAssertFalse(brokenDiag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertEqual(
            saveBrokenState["statusMessage"] as? String,
            "Saved shader for \(forkedDisplayName) (compile error detected)."
        )

        let pluginsBroken = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let dialogBroken = try XCTUnwrap(pluginsBroken["activeDialog"] as? [String: Any])
        let shaderErrorsBroken = try XCTUnwrap(dialogBroken["pluginShaderErrors"] as? [String: Any])
        XCTAssertNotNil(
            shaderErrorsBroken[forkedID] as? String,
            "Broken MSL diagnostic must surface in pluginShaderErrors[\(forkedID)]"
        )

        // 1E. Fix MSL back to valid custom shader -> verify error auto-clears to 0!
        let fixedMSL = makeValidCustomShader(entryPoint: entryPoint, tintRGB: "0.25, 0.85, 0.45")
        let saveFixedState = try session.command("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": fixedMSL
        ])
        let updatedFixed = try XCTUnwrap(saveFixedState["updatedShader"] as? [String: Any])
        XCTAssertEqual(updatedFixed["ok"] as? Bool, true)
        XCTAssertTrue(updatedFixed["compileError"] is NSNull)

        let pluginsFixed = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let dialogFixed = try XCTUnwrap(pluginsFixed["activeDialog"] as? [String: Any])
        let shaderErrorsFixed = try XCTUnwrap(dialogFixed["pluginShaderErrors"] as? [String: Any])
        XCTAssertTrue(shaderErrorsFixed.isEmpty, "Fixing MSL must auto-clear pluginShaderErrors to 0")

        // 1F. Built-in transition rejection & empty source rejection
        let rejectBuiltInRead = try session.commandRaw("readUserTransitionShaderSource", args: ["id": "radialIris"])
        XCTAssertEqual(rejectBuiltInRead["ok"] as? Bool, false, "Reading built-in transition shader must be rejected")
        let rejectBuiltInWrite = try session.commandRaw("updateUserTransitionShaderSource", args: [
            "id": "spatialGather",
            "source": fixedMSL
        ])
        XCTAssertEqual(rejectBuiltInWrite["ok"] as? Bool, false, "Writing built-in transition shader must be rejected")
        let rejectEmptyShader = try session.commandRaw("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": "   \n\t  "
        ])
        XCTAssertEqual(rejectEmptyShader["ok"] as? Bool, false, "Empty shader source must be rejected")
        let oversizedShader = String(repeating: "a", count: 256 * 1024 + 64)
        let rejectOversizedShader = try session.commandRaw("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": oversizedShader
        ])
        XCTAssertEqual(rejectOversizedShader["ok"] as? Bool, false, "Shader source > 256 KiB must be rejected")

        // 1G. Escaping symlink rejection (post-load TOCTOU replacement of `.metal` file with symlink to outside file)
        let outsideShader = outsideDir.appendingPathComponent("secret.metal")
        let originalOutsideContent = "// DO NOT MODIFY OUTSIDE SHADER\n"
        try Data(originalOutsideContent.utf8).write(to: outsideShader, options: .atomic)
        try fm.removeItem(atPath: shaderAssetPath)
        try fm.createSymbolicLink(atPath: shaderAssetPath, withDestinationPath: outsideShader.path)

        let rejectSymlinkRead = try session.commandRaw("readUserTransitionShaderSource", args: ["id": forkedID])
        XCTAssertEqual(rejectSymlinkRead["ok"] as? Bool, false, "Symlinked .metal shader must be rejected on read")
        let rejectSymlinkWrite = try session.commandRaw("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": fixedMSL
        ])
        XCTAssertEqual(rejectSymlinkWrite["ok"] as? Bool, false, "Symlinked .metal shader must be rejected on write")
        XCTAssertEqual(
            try String(contentsOf: outsideShader, encoding: .utf8),
            originalOutsideContent,
            "Outside symlink target must remain 100% untouched"
        )

        // Restore real file for localization checks
        try fm.removeItem(atPath: shaderAssetPath)
        try Data(fixedMSL.utf8).write(to: URL(fileURLWithPath: shaderAssetPath), options: .atomic)

        // 1H. Verify `zh_CN` and `zh_TW` localization
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let cnSave = try session.command("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": fixedMSL
        ])
        XCTAssertEqual(cnSave["statusMessage"] as? String, "已保存并编译“\(forkedDisplayName)”的着色器。")
        let cnPlugins = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDialog = try XCTUnwrap(cnPlugins["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDialog["editMetalShaderLabel"] as? String, "编辑 Metal 着色器")
        XCTAssertEqual(cnDialog["shaderOKBadge"] as? String, "着色器正常")
        XCTAssertEqual(cnDialog["saveAndCompileLabel"] as? String, "保存并编译")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let twSave = try session.command("updateUserTransitionShaderSource", args: [
            "id": forkedID,
            "source": fixedMSL
        ])
        XCTAssertEqual(twSave["statusMessage"] as? String, "已儲存並編譯「\(forkedDisplayName)」的著色器。")
        let twPlugins = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDialog = try XCTUnwrap(twPlugins["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDialog["editMetalShaderLabel"] as? String, "編輯 Metal 著色器")
        XCTAssertEqual(twDialog["shaderOKBadge"] as? String, "著色器正常")
        XCTAssertEqual(twDialog["saveAndCompileLabel"] as? String, "儲存並編譯")
        XCTAssertEqual(twPlugins["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 2. In-App Lobster Script Source Editor Save & Run E2E

    func testInAppLobsterScriptSourceEditorSaveAndRunE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ts-wave62-script-studio-\(UUID().uuidString.prefix(8))", isDirectory: true)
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

        // 2A. Scaffold a user `.lobster` script plugin
        let createState = try session.command("createUserPlugin", args: [
            "kind": "script",
            "id": "wave62StudioScript",
            "displayName": "Wave62 Studio Script",
            "description": "Live in-app edited Lobster script",
            "author": "Wave62 Studio"
        ])
        let created = try XCTUnwrap(createState["createdPlugin"] as? [String: Any])
        let scriptID = try XCTUnwrap(created["id"] as? String)
        let scriptAssetPath = try XCTUnwrap(created["assetPath"] as? String)
        XCTAssertEqual(scriptID, "wave62StudioScript")

        // 2B. Read initial `.lobster` source via `readUserScriptSource`
        let readState = try session.command("readUserScriptSource", args: ["id": scriptID])
        let scriptInfo = try XCTUnwrap(readState["scriptSource"] as? [String: Any])
        XCTAssertEqual(scriptInfo["url"] as? String, URL(fileURLWithPath: scriptAssetPath).standardizedFileURL.path)
        let initialSource = try XCTUnwrap(scriptInfo["source"] as? String)
        XCTAssertFalse(initialSource.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

        // 2C. Update script source via `updateUserScriptSource(runImmediately: true)` to write a marker cell & status
        let editedLobster = """
        import std
        ts.goto_root()
        if ts.num_children() > 0:
            ts.goto_child(0)
            ts.set_text("WAVE62_LIVE_SCRIPT_MARKER")
        ts.set_status_message("Wave62 Live Script Executed Successfully")
        """
        let saveAndRunState = try session.command("updateUserScriptSource", args: [
            "id": scriptID,
            "source": editedLobster,
            "runImmediately": true
        ])
        let updatedInfo = try XCTUnwrap(saveAndRunState["updatedScriptSource"] as? [String: Any])
        XCTAssertEqual(updatedInfo["id"] as? String, scriptID)
        XCTAssertEqual(updatedInfo["ranImmediately"] as? Bool, true)
        XCTAssertEqual(
            saveAndRunState["statusMessage"] as? String,
            "Wave62 Live Script Executed Successfully"
        )

        // Verify the marker cell was mutated live on the active document immediately!
        let inspectedCell = try session.command("getState", args: ["path": [0]])
        XCTAssertEqual(inspectedCell["cellText"] as? String, "WAVE62_LIVE_SCRIPT_MARKER")

        // Verify `.lobster` source persisted atomically on disk
        let diskLobster = try String(contentsOfFile: scriptAssetPath, encoding: .utf8)
        XCTAssertEqual(diskLobster, editedLobster)

        // 2D. Verify `runImmediately: false` emits localized status & inspect `MANAGEPLUGINS` labels in en/zh_CN/zh_TW
        let saveOnlyEn = try session.command("updateUserScriptSource", args: [
            "id": scriptID,
            "source": editedLobster,
            "runImmediately": false
        ])
        XCTAssertEqual(saveOnlyEn["statusMessage"] as? String, "Saved script source for Wave62 Studio Script.")
        let enPlugins = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDialog = try XCTUnwrap(enPlugins["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDialog["editLobsterScriptLabel"] as? String, "Edit Lobster Script")
        XCTAssertEqual(enDialog["saveScriptLabel"] as? String, "Save Script")
        XCTAssertEqual(enDialog["saveAndRunLabel"] as? String, "Save & Run")

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let saveOnlyCN = try session.command("updateUserScriptSource", args: [
            "id": scriptID,
            "source": editedLobster,
            "runImmediately": false
        ])
        XCTAssertEqual(saveOnlyCN["statusMessage"] as? String, "已保存脚本“Wave62 Studio Script”的源码。")
        let cnPlugins = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDialog = try XCTUnwrap(cnPlugins["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDialog["editLobsterScriptLabel"] as? String, "编辑 Lobster 脚本")
        XCTAssertEqual(cnDialog["saveScriptLabel"] as? String, "保存脚本")
        XCTAssertEqual(cnDialog["saveAndRunLabel"] as? String, "保存并运行")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let saveOnlyTW = try session.command("updateUserScriptSource", args: [
            "id": scriptID,
            "source": editedLobster,
            "runImmediately": false
        ])
        XCTAssertEqual(saveOnlyTW["statusMessage"] as? String, "已儲存腳本「Wave62 Studio Script」的原始碼。")
        let twPlugins = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDialog = try XCTUnwrap(twPlugins["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDialog["editLobsterScriptLabel"] as? String, "編輯 Lobster 腳本")
        XCTAssertEqual(twDialog["saveScriptLabel"] as? String, "儲存腳本")
        XCTAssertEqual(twDialog["saveAndRunLabel"] as? String, "儲存並執行")

        // 2E. Empty & oversized (> 256 KiB) source rejection
        let rejectEmpty = try session.commandRaw("updateUserScriptSource", args: [
            "id": scriptID,
            "source": "   \n  "
        ])
        XCTAssertEqual(rejectEmpty["ok"] as? Bool, false, "Empty script source must be rejected")
        let oversizedScript = String(repeating: "b", count: 256 * 1024 + 64)
        let rejectOversized = try session.commandRaw("updateUserScriptSource", args: [
            "id": scriptID,
            "source": oversizedScript
        ])
        XCTAssertEqual(rejectOversized["ok"] as? Bool, false, "Script source > 256 KiB must be rejected")

        // 2F. Escaping symlink rejection (post-load TOCTOU replacement of `.lobster` file with outside symlink)
        let outsideLobster = outsideDir.appendingPathComponent("secret.lobster")
        let originalOutsideLobster = "// DO NOT TOUCH OUTSIDE LOBSTER\n"
        try Data(originalOutsideLobster.utf8).write(to: outsideLobster, options: .atomic)
        try fm.removeItem(atPath: scriptAssetPath)
        try fm.createSymbolicLink(atPath: scriptAssetPath, withDestinationPath: outsideLobster.path)

        let rejectSymRead = try session.commandRaw("readUserScriptSource", args: ["id": scriptID])
        XCTAssertEqual(rejectSymRead["ok"] as? Bool, false, "Symlinked .lobster file must be rejected on read")
        let rejectSymWrite = try session.commandRaw("updateUserScriptSource", args: [
            "id": scriptID,
            "source": editedLobster,
            "runImmediately": false
        ])
        XCTAssertEqual(rejectSymWrite["ok"] as? Bool, false, "Symlinked .lobster file must be rejected on write")
        XCTAssertEqual(
            try String(contentsOf: outsideLobster, encoding: .utf8),
            originalOutsideLobster,
            "Outside symlink target must remain 100% untouched"
        )

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 3. `--help` / `-h` CLI Usage Summary

    func testHelpCLIFlagPrintsUsageAndExitsZeroWithoutGUI() throws {
        let exe = try appExecutableURL()

        for flag in ["--help", "-h"] {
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
            XCTAssertLessThan(elapsed, 2.0, "\(flag) must complete in < 2s without launching GUI (took \(elapsed)s)")
            XCTAssertTrue(stderrText.isEmpty, "\(flag) stderr must be empty, got: \(stderrText)")

            for requiredOption in ["-p", "-i", "-m", "-a", "-d", "-v", "-h", "--user-data-dir"] {
                XCTAssertTrue(
                    stdoutText.contains(requiredOption),
                    "\(flag) usage output must document '\(requiredOption)', got:\n\(stdoutText)"
                )
            }
        }
    }
}
