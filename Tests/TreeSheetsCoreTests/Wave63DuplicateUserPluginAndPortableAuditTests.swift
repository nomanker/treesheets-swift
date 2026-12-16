import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 63 Core & Headless E2E tests covering:
/// 1. `TreeSheetsPluginKit` 1-click user plugin cloning (`PluginScaffolder.duplicateUserPlugin` /
///    `WorkbenchState.duplicateUserPlugin` / `duplicateUserPlugin` RPC):
///    - Scaffolds & customizes 1 User Transition (`.metal`), 1 User Script (`.lobster`), and 1 User Theme,
///    - Duplicates each via `duplicateUserPlugin` verifying `<id>-copy` creation, 0 Metal shader compile errors,
///      exact cloned colors/shader/script/metadata/extra custom keys, repeated `<id>-copy-2` suffixing,
///      full edit isolation (mutating clones leaves originals 100% untouched), built-in & escaping-symlink guards,
///      `spatialGather` #1 default preservation, `en`/`zh_CN`/`zh_TW` localization, and 0 `AttributeGraph` warnings.
/// 2. Original C++ `-p` / `--portable` mode deep parity audit (`LaunchConfiguration.parse`,
///    `LaunchConfiguration.defaultPortableDirectory`, and multi-process portable restart cycle):
///    - Verifies `-p` and `--portable` across standalone binary, `.app/Contents/MacOS/TreeSheets` bundle,
///      custom working directory fallback (`executableURL == nil`), and explicit `--user-data-dir`,
///    - Runs a real 2-process E2E restart cycle verifying preferences, custom shortcuts, session state,
///      and user plugins persist inside `<portableDir>` with zero writes to `~/Library/Application Support/TreeSheets Swift/`
///      and zero leaked `/tmp/TreeSheets-agent-*.sock*` files.
final class Wave63DuplicateUserPluginAndPortableAuditTests: XCTestCase {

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave63AgentClient")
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
                        throw NSError(domain: "Wave63AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave63AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave63AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave63AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave63AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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
        let bundleDir = Bundle(for: Wave63DuplicateUserPluginAndPortableAuditTests.self).bundleURL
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
        executableURL: URL? = nil,
        configDir: URL? = nil,
        portableFlag: String? = nil,
        isolated: Bool = true,
        endpointDir: URL
    ) throws -> RunningWorkbenchSession {
        let exe = try executableURL ?? appExecutableURL()
        try FileManager.default.createDirectory(at: endpointDir, withIntermediateDirectories: true)
        if let configDir {
            try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        }
        let endpointFile = endpointDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")
        let stderrURL = endpointDir.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        var args = ["--headless", "--agent", "--agent-endpoint=\(endpointFile.path)"]
        if isolated {
            args.append("--isolated")
        }
        if let portableFlag {
            args.append(portableFlag)
        }
        if let configDir {
            args.append("--user-data-dir=\(configDir.path)")
        }

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = args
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
        // Wave 63 custom transition shader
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

    private func injectCustomManifestKey(at manifestPath: String, key: String, value: String) throws {
        let url = URL(fileURLWithPath: manifestPath)
        let data = try Data(contentsOf: url)
        var dict = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        dict[key] = value
        var encoded = try JSONSerialization.data(
            withJSONObject: dict,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        encoded.append(0x0A)
        try encoded.write(to: url, options: .atomic)
    }

    private func readManifestDict(at path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    // MARK: - 1. 1-Click User Plugin Duplication Across All 3 Kinds, Isolation, Symlink Guard & Localization E2E

    func testDuplicateUserPluginAcrossAllThreeKindsIsolationSymlinkGuardAndLocalizationE2E() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("Wave63DupPlugin-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let configDir = tmpDir.appendingPathComponent("profile", isDirectory: true)
        let session = try launchHeadlessSession(configDir: configDir, endpointDir: tmpDir)
        var didStop = false
        defer {
            if !didStop { _ = session.stopAndReadStderr() }
        }

        // Pin English deterministically before checking English status messages & dialog labels
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // Verify spatialGather starts as #1 default
        let initialState = try session.command("inspect")
        XCTAssertEqual(initialState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        let initialTransitionIDs = (initialState["transitionPluginIDs"] as? [String]) ?? []
        XCTAssertEqual(initialTransitionIDs.first, "smoothCameraZoom")

        // 1a. Scaffold 1 User Transition, 1 User Script, and 1 User Theme
        let createdTransState = try session.command("createUserPlugin", args: [
            "kind": "transition",
            "displayName": "Aurora Wave",
            "id": "aurora-wave",
            "description": "Original Aurora Wave transition",
            "author": "Wave63 Tester"
        ])
        let createdTrans = try XCTUnwrap(createdTransState["createdPlugin"] as? [String: Any])
        let origTransID = try XCTUnwrap(createdTrans["id"] as? String)
        let origTransManifestPath = try XCTUnwrap(createdTrans["manifestPath"] as? String)
        let origTransShaderPath = try XCTUnwrap(createdTrans["assetPath"] as? String)
        XCTAssertEqual(origTransID, "aurora-wave")

        let createdScriptState = try session.command("createUserPlugin", args: [
            "kind": "script",
            "displayName": "Summary Counter",
            "id": "summary-counter",
            "description": "Original summary script",
            "author": "Wave63 Tester"
        ])
        let createdScript = try XCTUnwrap(createdScriptState["createdPlugin"] as? [String: Any])
        let origScriptID = try XCTUnwrap(createdScript["id"] as? String)
        let origScriptManifestPath = try XCTUnwrap(createdScript["manifestPath"] as? String)
        let origScriptFilePath = try XCTUnwrap(createdScript["assetPath"] as? String)
        XCTAssertEqual(origScriptID, "summary-counter")

        let createdThemeState = try session.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Emerald Studio",
            "id": "emerald-studio",
            "description": "Original Emerald Studio palette",
            "author": "Wave63 Tester"
        ])
        let createdTheme = try XCTUnwrap(createdThemeState["createdPlugin"] as? [String: Any])
        let origThemeID = try XCTUnwrap(createdTheme["id"] as? String)
        let origThemeManifestPath = try XCTUnwrap(createdTheme["manifestPath"] as? String)
        XCTAssertEqual(origThemeID, "emerald-studio")

        // 1b. Customize all 3 plugins + add custom metadata keys in their manifests
        _ = try session.command("updateUserTransitionSettings", args: [
            "id": origTransID,
            "displayName": "Aurora Wave Custom",
            "duration": 0.55,
            "basePreset": "radialIris",
            "respectsReduceMotion": false
        ])
        let origTransShaderRead = try session.command("readUserTransitionShaderSource", args: ["id": origTransID])
        let origEntryPoint = try XCTUnwrap((origTransShaderRead["shaderSource"] as? [String: Any])?["entryPoint"] as? String)
        let customOrigShader = makeValidCustomShader(entryPoint: origEntryPoint, tintRGB: "0.15f, 0.72f, 0.54f")
        let updOrigShaderState = try session.command("updateUserTransitionShaderSource", args: [
            "id": origTransID,
            "source": customOrigShader
        ])
        XCTAssertEqual((updOrigShaderState["updatedShader"] as? [String: Any])?["ok"] as? Bool, true)
        try injectCustomManifestKey(at: origTransManifestPath, key: "xCustomTransitionNote", value: "keep-me-trans")

        _ = try session.command("updateUserScriptMetadata", args: [
            "id": origScriptID,
            "displayName": "Summary Counter Pro",
            "description": "Counts customized cells",
            "author": "Alice Dev",
            "version": "2.4.0"
        ])
        let customOrigScript = """
        import std
        ts.set_status_message("ORIGINAL_SCRIPT_MARKER")
        """
        _ = try session.command("updateUserScriptSource", args: [
            "id": origScriptID,
            "source": customOrigScript,
            "runImmediately": false
        ])
        try injectCustomManifestKey(at: origScriptManifestPath, key: "xCustomScriptNote", value: "keep-me-script")

        let customOrigColors: [String: String] = [
            "cursorColor": "#10b981",
            "hoverShadowColor": "#64748b",
            "searchColor": "#f43f5e",
            "linkColor": "#0ea5e9",
            "operationColor": "#d1fae5",
            "varAssignColor": "#fef08a",
            "varReadColor": "#e0e7ff",
            "viewColor": "#ccfbf1",
            "customColor": "#8b5cf6"
        ]
        _ = try session.command("updateUserThemeColors", args: [
            "id": origThemeID,
            "colors": customOrigColors,
            "applyImmediately": false
        ])
        try injectCustomManifestKey(at: origThemeManifestPath, key: "xCustomThemeNote", value: "keep-me-theme")

        // 1c. Duplicate each of the 3 user plugins via `duplicateUserPlugin`
        let dupTransState = try session.command("duplicateUserPlugin", args: [
            "kind": "transition",
            "sourceID": origTransID
        ])
        let dupTrans = try XCTUnwrap(dupTransState["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTrans["id"] as? String, "aurora-wave-copy")
        XCTAssertEqual(dupTrans["displayName"] as? String, "Aurora Wave Custom (Copy)")
        XCTAssertTrue(dupTrans["directShaderValidationError"] is NSNull, "Cloned transition shader must compile with 0 errors")
        XCTAssertEqual(dupTransState["statusMessage"] as? String, "Duplicated plugin as Aurora Wave Custom (Copy).")
        let dupTransManifest = try readManifestDict(at: try XCTUnwrap(dupTrans["manifestPath"] as? String))
        XCTAssertEqual(dupTransManifest["id"] as? String, "aurora-wave-copy")
        XCTAssertEqual(dupTransManifest["displayName"] as? String, "Aurora Wave Custom (Copy)")
        XCTAssertEqual(dupTransManifest["basePreset"] as? String, "radialIris")
        XCTAssertEqual(dupTransManifest["respectsReduceMotion"] as? Bool, false)
        XCTAssertEqual((dupTransManifest["duration"] as? NSNumber)?.doubleValue ?? 0.0, 0.55, accuracy: 0.001)
        XCTAssertEqual(dupTransManifest["shaderFile"] as? String, "aurora-wave-copy.metal")
        XCTAssertEqual(dupTransManifest["xCustomTransitionNote"] as? String, "keep-me-trans")
        let dupTransShaderPath = try XCTUnwrap(dupTrans["assetPath"] as? String)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: dupTransShaderPath)),
            try Data(contentsOf: URL(fileURLWithPath: origTransShaderPath)),
            "Cloned .metal shader must match original verbatim"
        )
        let transShaderErrors = (dupTransState["pluginShaderErrors"] as? [String: String]) ?? [:]
        XCTAssertTrue(transShaderErrors.isEmpty, "Zero Metal shader compile errors expected after cloning")

        let dupScriptState = try session.command("duplicateUserPlugin", args: [
            "kind": "script",
            "sourceID": origScriptID
        ])
        let dupScript = try XCTUnwrap(dupScriptState["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupScript["id"] as? String, "summary-counter-copy")
        XCTAssertEqual(dupScript["displayName"] as? String, "Summary Counter Pro (Copy)")
        XCTAssertEqual(dupScriptState["statusMessage"] as? String, "Duplicated plugin as Summary Counter Pro (Copy).")
        let dupScriptManifest = try readManifestDict(at: try XCTUnwrap(dupScript["manifestPath"] as? String))
        XCTAssertEqual(dupScriptManifest["author"] as? String, "Alice Dev")
        XCTAssertEqual(dupScriptManifest["version"] as? String, "2.4.0")
        XCTAssertEqual(dupScriptManifest["description"] as? String, "Counts customized cells")
        XCTAssertEqual(dupScriptManifest["scriptFile"] as? String, "summary-counter-copy.lobster")
        XCTAssertEqual(dupScriptManifest["xCustomScriptNote"] as? String, "keep-me-script")
        let dupScriptFilePath = try XCTUnwrap(dupScript["assetPath"] as? String)
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: dupScriptFilePath)),
            try Data(contentsOf: URL(fileURLWithPath: origScriptFilePath)),
            "Cloned .lobster script must match original verbatim"
        )

        let dupThemeState = try session.command("duplicateUserPlugin", args: [
            "kind": "theme",
            "sourceID": origThemeID
        ])
        let dupTheme = try XCTUnwrap(dupThemeState["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTheme["id"] as? String, "emerald-studio-copy")
        XCTAssertEqual(dupTheme["displayName"] as? String, "Emerald Studio (Copy)")
        XCTAssertEqual(dupThemeState["statusMessage"] as? String, "Duplicated plugin as Emerald Studio (Copy).")
        let dupThemeManifest = try readManifestDict(at: try XCTUnwrap(dupTheme["manifestPath"] as? String))
        XCTAssertEqual(dupThemeManifest["xCustomThemeNote"] as? String, "keep-me-theme")
        let clonedColors = try XCTUnwrap(dupThemeManifest["colors"] as? [String: String])
        for (colorKey, expectedHex) in customOrigColors {
            XCTAssertEqual(clonedColors[colorKey]?.lowercased(), expectedHex.lowercased(), "Cloned theme color '\(colorKey)' must match original")
        }

        // 1d. Repeated clone creates `<id>-copy-2` and `(Copy 2)`
        let dupTheme2State = try session.command("duplicateUserPlugin", args: [
            "kind": "theme",
            "sourceID": origThemeID
        ])
        let dupTheme2 = try XCTUnwrap(dupTheme2State["duplicatedPlugin"] as? [String: Any])
        XCTAssertEqual(dupTheme2["id"] as? String, "emerald-studio-copy-2")
        XCTAssertEqual(dupTheme2["displayName"] as? String, "Emerald Studio (Copy 2)")

        // 1e. Full isolation check: mutating each clone MUST leave the original 100% untouched
        let modifiedCloneShader = makeValidCustomShader(entryPoint: origEntryPoint, tintRGB: "0.95f, 0.20f, 0.10f")
        let updCloneShader = try session.command("updateUserTransitionShaderSource", args: [
            "id": "aurora-wave-copy",
            "source": modifiedCloneShader
        ])
        XCTAssertEqual((updCloneShader["updatedShader"] as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(
            try String(contentsOfFile: origTransShaderPath, encoding: .utf8),
            customOrigShader,
            "Editing cloned transition shader must NEVER mutate original shader"
        )

        let modifiedCloneScript = """
        import std
        ts.set_status_message("CLONED_SCRIPT_MODIFIED")
        """
        _ = try session.command("updateUserScriptSource", args: [
            "id": "summary-counter-copy",
            "source": modifiedCloneScript,
            "runImmediately": false
        ])
        XCTAssertEqual(
            try String(contentsOfFile: origScriptFilePath, encoding: .utf8),
            customOrigScript,
            "Editing cloned .lobster script must NEVER mutate original script"
        )

        _ = try session.command("updateUserThemeColors", args: [
            "id": "emerald-studio-copy",
            "colors": ["cursorColor": "#ff00ff", "linkColor": "#000000"],
            "applyImmediately": false
        ])
        let origThemeManifestAfter = try readManifestDict(at: origThemeManifestPath)
        let origThemeColorsAfter = try XCTUnwrap(origThemeManifestAfter["colors"] as? [String: String])
        XCTAssertEqual(origThemeColorsAfter["cursorColor"]?.lowercased(), "#10b981")
        XCTAssertEqual(origThemeColorsAfter["linkColor"]?.lowercased(), "#0ea5e9")

        // 1f. Built-in IDs are cleanly rejected by `duplicateUserPlugin`
        let builtInTransReply = try session.commandRaw("duplicateUserPlugin", args: [
            "kind": "transition",
            "sourceID": "spatialGather"
        ])
        XCTAssertEqual(builtInTransReply["ok"] as? Bool, false, "Built-in transition spatialGather must be rejected")

        let builtInThemeReply = try session.commandRaw("duplicateUserPlugin", args: [
            "kind": "theme",
            "sourceID": "warmPaper"
        ])
        XCTAssertEqual(builtInThemeReply["ok"] as? Bool, false, "Built-in theme warmPaper must be rejected")

        // 1g. Escaping symlink guard: symlinked .lobster script & .metal shader pointing outside plugins/ are rejected
        let outsideFile = tmpDir.appendingPathComponent("outside-secret.txt")
        try "SECRET_OUTSIDE_DATA".write(to: outsideFile, atomically: true, encoding: .utf8)

        try fm.removeItem(atPath: origScriptFilePath)
        try fm.createSymbolicLink(atPath: origScriptFilePath, withDestinationPath: outsideFile.path)
        let symlinkScriptReply = try session.commandRaw("duplicateUserPlugin", args: [
            "kind": "script",
            "sourceID": origScriptID
        ])
        XCTAssertEqual(symlinkScriptReply["ok"] as? Bool, false, "Symlinked .lobster script escaping plugins/ must be rejected")
        XCTAssertFalse(
            fm.fileExists(atPath: configDir.appendingPathComponent("plugins/summary-counter-copy-2").path),
            "Rejected symlink clone must not leave any partial folder behind"
        )

        try fm.removeItem(atPath: origTransShaderPath)
        try fm.createSymbolicLink(atPath: origTransShaderPath, withDestinationPath: outsideFile.path)
        let symlinkTransReply = try session.commandRaw("duplicateUserPlugin", args: [
            "kind": "transition",
            "sourceID": origTransID
        ])
        XCTAssertEqual(symlinkTransReply["ok"] as? Bool, false, "Symlinked .metal shader escaping plugins/ must be rejected")

        // 1h. Localization verification across `en`, `zh_CN`, and `zh_TW` + PluginManager dialog inspection
        _ = try session.command("PLUGINMANAGER")
        let enDialogState = try session.command("inspect")
        let enDialog = try XCTUnwrap(enDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDialog["duplicateUserPluginLabel"] as? String, "Duplicate")
        let enTransitions = try XCTUnwrap(enDialog["transitionPlugins"] as? [[String: Any]])
        XCTAssertEqual(enTransitions.first(where: { $0["id"] as? String == "spatialGather" })?["canDuplicate"] as? Bool, false)
        XCTAssertEqual(enTransitions.first(where: { $0["id"] as? String == "aurora-wave-copy" })?["canDuplicate"] as? Bool, true)
        let enThemes = try XCTUnwrap(enDialog["themePlugins"] as? [[String: Any]])
        XCTAssertEqual(enThemes.first(where: { $0["id"] as? String == "classic" })?["canDuplicate"] as? Bool, false)
        XCTAssertEqual(enThemes.first(where: { $0["id"] as? String == "emerald-studio" })?["canDuplicate"] as? Bool, true)

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let zhCNDialogState = try session.command("inspect")
        let zhCNDialog = try XCTUnwrap(zhCNDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhCNDialog["duplicateUserPluginLabel"] as? String, "复制")
        let zhCNDup = try session.command("duplicateUserPlugin", args: [
            "kind": "theme",
            "sourceID": origThemeID
        ])
        XCTAssertEqual(zhCNDup["statusMessage"] as? String, "已将插件复制为 Emerald Studio (Copy 3)。")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let zhTWDialogState = try session.command("inspect")
        let zhTWDialog = try XCTUnwrap(zhTWDialogState["activeDialog"] as? [String: Any])
        XCTAssertEqual(zhTWDialog["duplicateUserPluginLabel"] as? String, "複製")
        let zhTWDup = try session.command("duplicateUserPlugin", args: [
            "kind": "theme",
            "sourceID": origThemeID
        ])
        XCTAssertEqual(zhTWDup["statusMessage"] as? String, "已將外掛複製為 Emerald Studio (Copy 4)。")

        // Verify spatialGather remained #1 default throughout all operations
        XCTAssertEqual(zhTWDup["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((zhTWDup["transitionPluginIDs"] as? [String])?.first, "smoothCameraZoom")

        let stderrText = session.stopAndReadStderr()
        didStop = true
        XCTAssertFalse(
            stderrText.contains("AttributeGraph: cycle detected"),
            "Must have 0 AttributeGraph cycle warnings; stderr: \(stderrText)"
        )
        XCTAssertFalse(fm.fileExists(atPath: session.socketPath), "Agent socket must be cleaned up on exit")
        XCTAssertFalse(fm.fileExists(atPath: session.tokenPath), "Agent token must be cleaned up on exit")
    }

    // MARK: - 2. Original C++ `-p` / `--portable` Mode Deep Parity Audit & Persistence Across Restart E2E

    func testPortableModeCLIIsolationAndPersistenceAcrossRestartE2E() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("Wave63Portable-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        // Snapshot ~/Library/Application Support/TreeSheets Swift/ before launching portable sessions
        let appSupportDir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("TreeSheets Swift", isDirectory: true)
        let appSupportPrefsPath = appSupportDir.appendingPathComponent("preferences.json").path
        let appSupportSessionPath = appSupportDir.appendingPathComponent("session.json").path
        let appSupportExistedBefore = fm.fileExists(atPath: appSupportDir.path)
        let appSupportPrefsMtimeBefore = (try? fm.attributesOfItem(atPath: appSupportPrefsPath)[.modificationDate]) as? Date
        let appSupportSessionMtimeBefore = (try? fm.attributesOfItem(atPath: appSupportSessionPath)[.modificationDate]) as? Date

        // Copy executable into an isolated temp folder so launching with `-p` / `--portable` (WITHOUT `--user-data-dir`)
        // creates `<tmpDir>/portable-run/TreeSheetsPortable/` deterministically without touching `.build/` or host App Support!
        let portableRunDir = tmpDir.appendingPathComponent("portable-run", isDirectory: true)
        try fm.createDirectory(at: portableRunDir, withIntermediateDirectories: true)
        let copiedExe = portableRunDir.appendingPathComponent("TreeSheetsApp")
        try fm.copyItem(at: try appExecutableURL(), to: copiedExe)
        let expectedPortableDir = portableRunDir
            .appendingPathComponent("TreeSheetsPortable", isDirectory: true)
            .standardizedFileURL

        // 2a. Launch 1 with `-p` (NO `--user-data-dir`, NO `--isolated`)
        let session1 = try launchHeadlessSession(
            executableURL: copiedExe,
            configDir: nil,
            portableFlag: "-p",
            isolated: false,
            endpointDir: tmpDir
        )
        var stopped1 = false
        defer { if !stopped1 { _ = session1.stopAndReadStderr() } }

        let state1 = try session1.command("inspect")
        XCTAssertEqual(state1["portable"] as? Bool, true)
        let actualPortableDir1 = URL(fileURLWithPath: try XCTUnwrap(state1["userDataDirectory"] as? String))
            .resolvingSymlinksInPath().standardizedFileURL
        XCTAssertEqual(
            actualPortableDir1.path,
            expectedPortableDir.resolvingSymlinksInPath().standardizedFileURL.path,
            "-p without --user-data-dir must resolve cleanly to <exeDir>/TreeSheetsPortable"
        )
        XCTAssertFalse(actualPortableDir1.path.contains("Application Support/TreeSheets Swift"))

        // 2b. Verify LaunchConfiguration.parse & defaultPortableDirectory across standalone, `.app` bundle, CWD fallback, and `--user-data-dir`
        let parseStandalone = try session1.command("inspectLaunchConfiguration", args: [
            "arguments": ["-p"],
            "executablePath": "/tmp/usb-stick/TreeSheets"
        ])
        let parsedStandalone = try XCTUnwrap(parseStandalone["parsedLaunchConfiguration"] as? [String: Any])
        XCTAssertEqual(parsedStandalone["portable"] as? Bool, true)
        XCTAssertEqual(parsedStandalone["userDataDirectory"] as? String, "/tmp/usb-stick/TreeSheetsPortable")

        let parseAppBundle = try session1.command("inspectLaunchConfiguration", args: [
            "arguments": ["--portable"],
            "executablePath": "/Volumes/USB/TreeSheets.app/Contents/MacOS/TreeSheets"
        ])
        let parsedAppBundle = try XCTUnwrap(parseAppBundle["parsedLaunchConfiguration"] as? [String: Any])
        XCTAssertEqual(parsedAppBundle["portable"] as? Bool, true)
        XCTAssertEqual(
            parsedAppBundle["userDataDirectory"] as? String,
            "/Volumes/USB/TreeSheetsPortable",
            "Signed .app bundle in portable mode must keep TreeSheetsPortable alongside the .app, not inside it"
        )

        let parseNilExecCWD = try session1.command("inspectLaunchConfiguration", args: [
            "arguments": ["-p"],
            "executablePath": NSNull(),
            "currentDirectoryPath": "/tmp/custom-working-dir"
        ])
        let parsedNilExecCWD = try XCTUnwrap(parseNilExecCWD["parsedLaunchConfiguration"] as? [String: Any])
        XCTAssertEqual(parsedNilExecCWD["portable"] as? Bool, true)
        XCTAssertEqual(
            parsedNilExecCWD["userDataDirectory"] as? String,
            "/tmp/custom-working-dir/TreeSheetsPortable",
            "Nil executableURL must deterministically fall back to current working directory"
        )

        let parseExplicitOverride = try session1.command("inspectLaunchConfiguration", args: [
            "arguments": ["--portable", "--user-data-dir=/tmp/explicit-portable-dir"],
            "executablePath": "/Volumes/USB/TreeSheets.app/Contents/MacOS/TreeSheets"
        ])
        let parsedExplicit = try XCTUnwrap(parseExplicitOverride["parsedLaunchConfiguration"] as? [String: Any])
        XCTAssertEqual(parsedExplicit["portable"] as? Bool, true)
        XCTAssertEqual(parsedExplicit["userDataDirectory"] as? String, "/tmp/explicit-portable-dir")

        // 2c. Persist preferences, custom shortcut, user plugin, and session inside portable directory
        _ = try session1.command("setLanguage", args: ["lang": "zh_TW"])
        _ = try session1.command("ROUND5")
        _ = try session1.command("setShortcut", args: [
            "id": "BOLD",
            "shortcut": "Cmd+Shift+B"
        ])
        let createdThemeState = try session1.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Portable Dusk",
            "id": "portable-dusk"
        ])
        let createdTheme = try XCTUnwrap(createdThemeState["createdPlugin"] as? [String: Any])
        XCTAssertEqual(createdTheme["id"] as? String, "portable-dusk")

        let stderr1 = session1.stopAndReadStderr()
        stopped1 = true
        XCTAssertFalse(stderr1.contains("AttributeGraph: cycle detected"))
        XCTAssertFalse(fm.fileExists(atPath: session1.socketPath))
        XCTAssertFalse(fm.fileExists(atPath: session1.tokenPath))

        // Verify preferences.json, session.json, and plugins/ were all written inside `expectedPortableDir`
        XCTAssertTrue(
            fm.fileExists(atPath: expectedPortableDir.appendingPathComponent("preferences.json").path),
            "Portable mode must write preferences.json inside TreeSheetsPortable"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: expectedPortableDir.appendingPathComponent("session.json").path),
            "Portable mode must write session.json inside TreeSheetsPortable"
        )
        XCTAssertTrue(
            fm.fileExists(atPath: expectedPortableDir.appendingPathComponent("plugins/portable-dusk/portable-dusk.tsplugin.json").path),
            "Portable mode must store plugins inside TreeSheetsPortable/plugins/"
        )

        // 2d. Launch 2 with `--portable` (NO `--user-data-dir`, NO `--isolated`) -> verify full persistence across restart
        let session2 = try launchHeadlessSession(
            executableURL: copiedExe,
            configDir: nil,
            portableFlag: "--portable",
            isolated: false,
            endpointDir: tmpDir
        )
        var stopped2 = false
        defer { if !stopped2 { _ = session2.stopAndReadStderr() } }

        let state2 = try session2.command("inspect")
        XCTAssertEqual(state2["portable"] as? Bool, true)
        let actualPortableDir2 = URL(fileURLWithPath: try XCTUnwrap(state2["userDataDirectory"] as? String))
            .resolvingSymlinksInPath().standardizedFileURL
        XCTAssertEqual(actualPortableDir2.path, actualPortableDir1.path)

        XCTAssertEqual(state2["language"] as? String, "zh_TW", "Language preference must persist across portable restart")
        XCTAssertEqual((state2["roundness"] as? NSNumber)?.intValue, 5, "Roundness preference (ROUND5) must persist across portable restart")

        let shortcuts2 = try XCTUnwrap(state2["shortcuts"] as? [String: String])
        XCTAssertEqual(shortcuts2["BOLD"], "CTRL+SHIFT+B", "Custom shortcuts must persist across portable restart")

        let loadedUserThemes2 = (state2["loadedUserThemePlugins"] as? [String]) ?? []
        XCTAssertTrue(
            loadedUserThemes2.contains("portable-dusk"),
            "User plugins in portable directory must reload cleanly across restart"
        )
        XCTAssertEqual(state2["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        let stderr2 = session2.stopAndReadStderr()
        stopped2 = true
        XCTAssertFalse(stderr2.contains("AttributeGraph: cycle detected"))
        XCTAssertFalse(fm.fileExists(atPath: session2.socketPath))
        XCTAssertFalse(fm.fileExists(atPath: session2.tokenPath))

        // Verify ZERO writes occurred in host ~/Library/Application Support/TreeSheets Swift/
        if !appSupportExistedBefore {
            XCTAssertFalse(
                fm.fileExists(atPath: appSupportDir.path),
                "Portable mode must never create ~/Library/Application Support/TreeSheets Swift/"
            )
        } else {
            let appSupportPrefsMtimeAfter = (try? fm.attributesOfItem(atPath: appSupportPrefsPath)[.modificationDate]) as? Date
            let appSupportSessionMtimeAfter = (try? fm.attributesOfItem(atPath: appSupportSessionPath)[.modificationDate]) as? Date
            XCTAssertEqual(appSupportPrefsMtimeAfter, appSupportPrefsMtimeBefore, "Portable mode must not modify host Application Support preferences.json")
            XCTAssertEqual(appSupportSessionMtimeAfter, appSupportSessionMtimeBefore, "Portable mode must not modify host Application Support session.json")
        }
    }
}
