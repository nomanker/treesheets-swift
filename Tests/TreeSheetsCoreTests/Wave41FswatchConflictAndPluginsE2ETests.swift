import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 41 E2E regression tests covering:
/// 1. Original C++ `fswatch` external file modification auto-reload on clean documents,
///    `.tmp` cleanup (`tsframe.h:2213`), and exact localized status strings (`en`, `zh_CN`, `zh_TW`).
/// 2. Original C++ `fswatch` dirty conflict prompt (`"File modification conflict!"`, exact message,
///    re-entrancy guard `isWaitingForExternalReloadConflictChoice`, headless queue `queueExternalConflictChoice`,
///    `No` preserving local edits without infinite re-prompting, `Yes` discarding local edits & deleting `.tmp`,
///    and `FSWATCH` toggle hygiene).
/// 3. Drop-in `TreeSheetsPluginKit` `OPENPLUGINSFOLDER`, `RELOADPLUGINS`, dynamic `View > Hierarchy Transition`
///    submenu (including 0-document enablement, `spatialGather` #1 default, `radialIris` 6th built-in, and
///    switching to/unloading custom user `.tsplugin.json` + `.metal` plugins).
final class Wave41FswatchConflictAndPluginsE2ETests: XCTestCase {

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

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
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
            let reply = try sendRaw(dict)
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
            throw NSError(domain: "Wave41Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for agent socket"])
        }
        let token = try String(contentsOfFile: sock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return RunningWorkbenchSession(process: proc, socketPath: sock, tokenPath: sock + ".token", token: token)
    }

    private func makeSingleCellCTS(_ text: String) throws -> Data {
        var sheet = Sheet.makeEmpty(cols: 1, rows: 1)
        sheet.root.grid?.cells[0].text = text
        return try TreeSheetsCTS.writeCTS(sheet)
    }

    private func atomicReplaceFile(at url: URL, with data: Data) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(6)).atomic")
        try data.write(to: tmp, options: .atomic)
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
    }

    private func findSubmenuItems(in menus: [[String: Any]], topTitleContains: String, subTitleContains: String) -> [[String: Any]]? {
        for top in menus {
            let title = (top["title"] as? String) ?? ""
            guard title == topTitleContains || title.contains(topTitleContains) else { continue }
            guard let items = top["items"] as? [[String: Any]] else { continue }
            for item in items {
                let itemTitle = (item["title"] as? String) ?? ""
                if itemTitle == subTitleContains || itemTitle.contains(subTitleContains) {
                    return item["items"] as? [[String: Any]]
                }
            }
        }
        return nil
    }

    // MARK: - 1. Clean External Disk Edit -> Auto-Reload, `.tmp` Cleanup & Exact Localized C++ Status

    func testFswatchCleanExternalReloadDeletesTmpAndEmitsLocalizedCppStatus() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave41-fswatch-clean-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let docURL = tempDir.appendingPathComponent("clean_watch.cts").standardizedFileURL
        let tmpURL = tempDir.appendingPathComponent("clean_watch.tmp").standardizedFileURL
        try makeSingleCellCTS("Initial Clean").write(to: docURL)

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")
        _ = try session.command("openFile", args: ["path": docURL.path])

        // 1. English clean reload + stale .tmp deletion
        try Data("stale recovery bytes".utf8).write(to: tmpURL)
        XCTAssertTrue(fm.fileExists(atPath: tmpURL.path))
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Updated Clean EN"))

        let afterEn = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(afterEn["cellText"] as? String, "Updated Clean EN")
        XCTAssertEqual(afterEn["dirty"] as? Bool, false)
        XCTAssertFalse(fm.fileExists(atPath: tmpURL.path), "Clean external reload must delete stale .tmp recovery file (tsframe.h:2213)")
        XCTAssertEqual(
            afterEn["statusMessage"] as? String,
            "File has been re-loaded because of modifications of another program / computer"
        )

        // 2. Simplified Chinese exact upstream C++ translation (`zh_CN/ts.po:998-1000`)
        _ = try session.command("lang:zh_CN")
        try Data("stale recovery zh_CN".utf8).write(to: tmpURL)
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Updated Clean ZH_CN"))

        let afterCN = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(afterCN["cellText"] as? String, "Updated Clean ZH_CN")
        XCTAssertFalse(fm.fileExists(atPath: tmpURL.path))
        XCTAssertEqual(
            afterCN["statusMessage"] as? String,
            "由于其他程序/计算机的修改，文件已重新加载"
        )

        // 3. Traditional Chinese exact upstream C++ translation (`zh_TW/ts.po:998-1000`)
        _ = try session.command("lang:zh_TW")
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Updated Clean ZH_TW"))

        let afterTW = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(afterTW["cellText"] as? String, "Updated Clean ZH_TW")
        XCTAssertEqual(
            afterTW["statusMessage"] as? String,
            "由於其他程式或電腦的修改，檔案已重新載入"
        )
    }

    // MARK: - 2. Dirty External Conflict Prompt (Yes/No, Re-entrancy, Queue & FSWATCH Toggle)

    func testFswatchDirtyConflictPromptYesNoReentrancyAndFswatchToggle() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave41-fswatch-dirty-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let docURL = tempDir.appendingPathComponent("dirty_watch.cts").standardizedFileURL
        let tmpURL = tempDir.appendingPathComponent("dirty_watch.tmp").standardizedFileURL
        try makeSingleCellCTS("Disk v1").write(to: docURL)

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")
        _ = try session.command("openFile", args: ["path": docURL.path])

        // Make local dirty edit
        _ = try session.command("setCellText", args: ["path": [0], "text": "Local Dirty Edit"])
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Disk v2"))

        // 1. Dialog prompt presents exact C++ title & message and sets re-entrancy guard
        let promptState = try session.command("checkAutoReload", args: ["path": [0]])
        let dlg = try XCTUnwrap(promptState["activeDialog"] as? [String: Any])
        XCTAssertEqual(dlg["kind"] as? String, "dirtyReloadConflict")
        XCTAssertEqual(dlg["title"] as? String, "File modification conflict!")
        let expectedMsg = "\(docURL.path)\nhas been modified on disk by another program / computer:\nWould you like to discard your changes and re-load from disk?"
        XCTAssertEqual(dlg["message"] as? String, expectedMsg)
        XCTAssertEqual(promptState["isWaitingForExternalReloadConflictChoice"] as? Bool, true)

        // Re-entrancy check: polling while waiting for user choice must remain guarded
        let reentrantPoll = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(reentrantPoll["isWaitingForExternalReloadConflictChoice"] as? Bool, true)
        XCTAssertEqual((reentrantPoll["activeDialog"] as? [String: Any])?["kind"] as? String, "dirtyReloadConflict")

        // Choose NO: preserves local dirty edits and advances tracked digest so same disk version doesn't re-prompt
        let afterNo = try session.command("resolveReloadConflict", args: ["reloadFromDisk": false, "path": [0]])
        XCTAssertEqual(afterNo["cellText"] as? String, "Local Dirty Edit")
        XCTAssertEqual(afterNo["dirty"] as? Bool, true)
        XCTAssertEqual(afterNo["isWaitingForExternalReloadConflictChoice"] as? Bool, false)
        XCTAssertTrue(afterNo["activeDialog"] is NSNull)

        let noReprompt = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertTrue(noReprompt["activeDialog"] is NSNull, "Choosing No must advance tracked external digest to prevent infinite re-prompting")
        XCTAssertEqual(noReprompt["cellText"] as? String, "Local Dirty Edit")

        // 2. Headless queue `queueExternalConflictChoice(reload: false)` in zh_CN verifies exact upstream zh_CN conflict text
        _ = try session.command("lang:zh_CN")
        _ = try session.command("queueExternalConflictChoice", args: ["reload": false])
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Disk v3"))

        let queuedNoCN = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(queuedNoCN["cellText"] as? String, "Local Dirty Edit")
        XCTAssertEqual(queuedNoCN["dirty"] as? Bool, true)
        XCTAssertEqual(queuedNoCN["isWaitingForExternalReloadConflictChoice"] as? Bool, false)
        XCTAssertEqual(queuedNoCN["lastExternalConflictTitle"] as? String, "文件修改冲突！")
        XCTAssertEqual(
            queuedNoCN["lastExternalConflictMessage"] as? String,
            "\(docURL.path)\n已被另一个程序/计算机在磁盘上修改：\n您想放弃您的更改并从磁盘重新加载吗？"
        )
        // Must not re-prompt on same disk v3
        let pollAgainV3 = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertTrue(pollAgainV3["activeDialog"] is NSNull)

        // 3. Headless queue `queueExternalConflictChoice(reload: true)` in zh_TW -> reloads disk, purges .tmp, emits exact zh_TW status
        _ = try session.command("lang:zh_TW")
        try Data("obsolete recovery".utf8).write(to: tmpURL)
        XCTAssertTrue(fm.fileExists(atPath: tmpURL.path))
        _ = try session.command("queueExternalConflictChoice", args: ["reload": true])
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Disk v4 Accepted"))

        let queuedYesTW = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(queuedYesTW["cellText"] as? String, "Disk v4 Accepted")
        XCTAssertEqual(queuedYesTW["dirty"] as? Bool, false)
        XCTAssertEqual(queuedYesTW["isWaitingForExternalReloadConflictChoice"] as? Bool, false)
        XCTAssertEqual(queuedYesTW["lastExternalConflictTitle"] as? String, "檔案修改衝突！")
        XCTAssertEqual(
            queuedYesTW["lastExternalConflictMessage"] as? String,
            "\(docURL.path)\n已被其他程式或電腦修改：\n是否要捨棄變更並從磁碟重新載入？"
        )
        XCTAssertFalse(fm.fileExists(atPath: tmpURL.path), "Accepting disk reload must purge stale .tmp recovery file")
        XCTAssertEqual(
            queuedYesTW["statusMessage"] as? String,
            "由於其他程式或電腦的修改，檔案已重新載入"
        )

        // 4. `FSWATCH` toggle immediately disables & re-enables external change watching
        let disabled = try session.command("FSWATCH")
        XCTAssertEqual((disabled["preferences"] as? [String: Bool])?["FSWATCH"], false)
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Disk v5 Ignored While Off"))
        let pollOff = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(pollOff["cellText"] as? String, "Disk v4 Accepted")

        let reenabled = try session.command("FSWATCH")
        XCTAssertEqual((reenabled["preferences"] as? [String: Bool])?["FSWATCH"], true)
        try atomicReplaceFile(at: docURL, with: makeSingleCellCTS("Disk v6 After Re-enable"))
        let pollOn = try session.command("checkAutoReload", args: ["path": [0]])
        XCTAssertEqual(pollOn["cellText"] as? String, "Disk v6 After Re-enable")
    }

    // MARK: - 3. Drop-In `RELOADPLUGINS`, `OPENPLUGINSFOLDER`, Dynamic Menu & `transition:<customID>` E2E

    func testReloadPluginsOpenPluginsFolderAndCustomTransitionSwitchE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave41-plugins-e2e-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(userDataDir: profileDir)
        defer { session.stop() }

        _ = try session.command("lang:en")

        // Verify default #1 plugin is spatialGather and all 6 built-ins are present
        let initial = try session.command("inspect")
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "spatialGather")
        XCTAssertEqual(
            initial["transitionPluginIDs"] as? [String],
            ["spatialGather", "heroZoom", "spatialDepth", "radialIris", "crossfade", "none"]
        )

        // Close the default tab to verify 0-open-document enablement for `RELOADPLUGINS` & `OPENPLUGINSFOLDER`!
        _ = try session.command("CLOSE")
        let zeroDocMenus = try session.getMenus()
        let zeroDocTransItems = try XCTUnwrap(
            findSubmenuItems(in: zeroDocMenus, topTitleContains: "View", subTitleContains: "Hierarchy Transition"),
            "Expected View > Hierarchy Transition submenu"
        )
        let reloadItem0 = try XCTUnwrap(zeroDocTransItems.first { ($0["id"] as? String) == "RELOADPLUGINS" })
        let openFolderItem0 = try XCTUnwrap(zeroDocTransItems.first { ($0["id"] as? String) == "OPENPLUGINSFOLDER" })
        XCTAssertEqual(reloadItem0["enabled"] as? Bool, true, "RELOADPLUGINS must be enabled even with 0 open documents")
        XCTAssertEqual(openFolderItem0["enabled"] as? Bool, true, "OPENPLUGINSFOLDER must be enabled even with 0 open documents")

        // Run OPENPLUGINSFOLDER -> creates `<userDataDir>/plugins/` with README.txt template
        let afterOpenFolder = try session.command("OPENPLUGINSFOLDER")
        let pluginsPath = try XCTUnwrap(afterOpenFolder["pluginsDirectory"] as? String)
        let pluginsDir = URL(fileURLWithPath: pluginsPath, isDirectory: true)
        let readmeURL = pluginsDir.appendingPathComponent("README.txt")
        XCTAssertTrue(fm.fileExists(atPath: readmeURL.path), "OPENPLUGINSFOLDER must create plugins/README.txt template")
        let readmeText = try String(contentsOf: readmeURL, encoding: .utf8)
        XCTAssertTrue(readmeText.contains("tsplugin.json"))

        // Drop a brand-new `.tsplugin.json` + `.metal` shader into `plugins/`
        let customShader = """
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
        try customShader.write(
            to: pluginsDir.appendingPathComponent("aurora_wipe.metal"),
            atomically: true,
            encoding: .utf8
        )
        let manifestURL = pluginsDir.appendingPathComponent("aurora_wipe.tsplugin.json")
        let manifestJSON = """
        {
          "id": "auroraWipe",
          "displayName": "Aurora Wipe",
          "description": "Custom E2E transition plugin",
          "duration": 0.31,
          "basePreset": "spatialGather",
          "shaderFile": "aurora_wipe.metal",
          "fragmentFunction": "ts_custom_transition_fragment"
        }
        """
        try manifestJSON.write(to: manifestURL, atomically: true, encoding: .utf8)

        // Run RELOADPLUGINS and verify discovery + dynamic menu + switching `transition:auroraWipe`
        let afterReload = try session.command("RELOADPLUGINS")
        XCTAssertEqual(afterReload["loadedUserTransitionPlugins"] as? [String], ["auroraWipe"])
        XCTAssertEqual(afterReload["pluginLoadErrors"] as? [String], [])

        let switched = try session.command("transition:auroraWipe")
        XCTAssertEqual(switched["hierarchyTransitionPluginID"] as? String, "auroraWipe")

        let menusAfterReload = try session.getMenus()
        let transItems = try XCTUnwrap(
            findSubmenuItems(in: menusAfterReload, topTitleContains: "View", subTitleContains: "Hierarchy Transition")
        )
        let auroraMenuItem = try XCTUnwrap(transItems.first { ($0["id"] as? String) == "transition:auroraWipe" })
        XCTAssertEqual(auroraMenuItem["title"] as? String, "Aurora Wipe")
        XCTAssertEqual(auroraMenuItem["checked"] as? Bool, true)
        XCTAssertEqual(auroraMenuItem["enabled"] as? Bool, true)

        // Verify `radialIris` and zh_CN menu localization
        _ = try session.command("lang:zh_CN")
        let switchedIris = try session.command("transition:radialIris")
        XCTAssertEqual(switchedIris["hierarchyTransitionPluginID"] as? String, "radialIris")
        let cnMenus = try session.getMenus()
        let cnTransItems = try XCTUnwrap(
            findSubmenuItems(in: cnMenus, topTitleContains: "视图", subTitleContains: "层级切换动画")
        )
        XCTAssertEqual(
            cnTransItems.first { ($0["id"] as? String) == "transition:radialIris" }?["title"] as? String,
            "光圈聚焦穿透"
        )
        XCTAssertEqual(
            cnTransItems.first { ($0["id"] as? String) == "RELOADPLUGINS" }?["title"] as? String,
            "重新加载插件"
        )
        XCTAssertEqual(
            cnTransItems.first { ($0["id"] as? String) == "OPENPLUGINSFOLDER" }?["title"] as? String,
            "打开插件文件夹…"
        )

        // Delete manifest & reload -> unloads `auroraWipe` cleanly
        try fm.removeItem(at: manifestURL)
        let afterUnload = try session.command("RELOADPLUGINS")
        XCTAssertEqual(afterUnload["loadedUserTransitionPlugins"] as? [String], [])
        let idsAfterUnload = (afterUnload["transitionPluginIDs"] as? [String]) ?? []
        XCTAssertFalse(idsAfterUnload.contains("auroraWipe"))
        XCTAssertEqual(idsAfterUnload.first, "spatialGather")
    }
}
