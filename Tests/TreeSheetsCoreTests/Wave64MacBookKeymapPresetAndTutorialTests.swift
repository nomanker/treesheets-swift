import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 64 Core & Headless E2E tests covering:
/// 1. `KeymapPreset.macbookModern` (`KEYMAP_MACBOOK` <-> `KEYMAP_CLASSIC`) 100% zero-collision & zero-`Fn`
///    audit across all 160 default shortcuts, live menu & Command Palette synchronization, `testShortcutEngine`
///    resolution, `CUSTKEY` dialog preset exposure, and persistence across process restarts.
/// 2. Interactive MacBook Modern 5-minute tutorial (`HELP_MACBOOK_TUTORIAL`) and live dynamic
///    Shortcut Cheat Sheet (`HELP_SHORTCUT_CHEATSHEET`) across `zh_CN` & `classic` vs `macbookModern`.
final class Wave64MacBookKeymapPresetAndTutorialTests: XCTestCase {

    private final class RunningWorkbenchSession {
        let process: Process
        let socketPath: String
        let token: String
        let stderrURL: URL
        private var nextRequestID: Int = 1

        init(process: Process, socketPath: String, token: String, stderrURL: URL) {
            self.process = process
            self.socketPath = socketPath
            self.token = token
            self.stderrURL = stderrURL
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave64KeymapClient")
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
                        throw NSError(domain: "Wave64KeymapClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave64KeymapClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                let errLog = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
                throw NSError(domain: "Wave64KeymapClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply for payload=\(payload["cmd"] ?? "")/\(payload["name"] ?? ""), running=\(process.isRunning), status=\(process.isRunning ? -1 : Int(process.terminationStatus)), stderr=\(errLog)"])
            }
            if let newlineIdx = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<newlineIdx])
            }
            let obj = try JSONSerialization.jsonObject(with: responseBytes)
            guard let dict = obj as? [String: Any] else {
                throw NSError(domain: "Wave64KeymapClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Non-dict JSON response"])
            }
            return dict
        }

        func request(cmd: String, extra: [String: Any] = [:]) throws -> [String: Any] {
            var payload: [String: Any] = [
                "id": "w64-\(nextRequestID)",
                "token": token,
                "cmd": cmd
            ]
            nextRequestID += 1
            for (k, v) in extra {
                payload[k] = v
            }
            let reply = try sendRaw(payload)
            guard (reply["ok"] as? Bool) == true else {
                let errMsg = (reply["error"] as? String) ?? "Unknown RPC error for \(cmd)"
                throw NSError(domain: "Wave64KeymapClient", code: -4, userInfo: [NSLocalizedDescriptionKey: errMsg])
            }
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func inspect() throws -> [String: Any] {
            try command("inspect")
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
        let bundleDir = Bundle(for: Wave64MacBookKeymapPresetAndTutorialTests.self).bundleURL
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

    private func launchHeadlessSession(configDir: URL, endpointDir: URL) throws -> RunningWorkbenchSession {
        let exe = try appExecutableURL()
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: endpointDir, withIntermediateDirectories: true)

        let endpointFile = endpointDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString.prefix(8)).txt")
        let stderrURL = endpointDir.appendingPathComponent("stderr-\(UUID().uuidString.prefix(8)).log")
        FileManager.default.createFile(atPath: stderrURL.path, contents: Data())
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)

        let proc = Process()
        proc.executableURL = exe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--agent-endpoint=\(endpointFile.path)",
            "--user-data-dir=\(configDir.path)"
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrHandle
        try proc.run()
        try? stderrHandle.close()

        let endpoint = try TestUnixSocketHelper.waitForAgentEndpoint(
            process: proc,
            endpointMarker: endpointFile,
            timeout: 12.0
        )
        return RunningWorkbenchSession(
            process: proc,
            socketPath: endpoint.socketPath,
            token: endpoint.token,
            stderrURL: stderrURL
        )
    }

    private func collectAllText(_ cell: Cell) -> String {
        var out = cell.text
        if let g = cell.grid {
            for c in g.cells {
                out += "\n" + collectAllText(c)
            }
        }
        return out
    }

    func testMacBookModernKeymapZeroCollisionsZeroFnKeysPersistenceAndTutorialsE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave64-keymap-\(UUID().uuidString)", isDirectory: true)
        let profileDir = tempDir.appendingPathComponent("profile", isDirectory: true)
        let endpointDir = tempDir.appendingPathComponent("endpoints", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var capturedStderr = ""
        do {
            let session = try launchHeadlessSession(configDir: profileDir, endpointDir: endpointDir)
            defer { capturedStderr = session.stopAndReadStderr() }

            // 1. Default profile preserves Classic TreeSheets for backward compatibility
            let initial = try session.inspect()
            XCTAssertEqual(initial["keymapPreset"] as? String, "classic")

            // 2. Switch to MacBook Modern (Zero-Fn) via `KEYMAP_MACBOOK`
            _ = try session.command("runCommand", args: ["id": "lang:zh_CN"])
            _ = try session.command("runCommand", args: ["id": "KEYMAP_MACBOOK"])
            let macState = try session.inspect()
            XCTAssertEqual(macState["keymapPreset"] as? String, "macbookModern")
            XCTAssertEqual(macState["statusMessage"] as? String, "键位方案：MacBook 现代版（零 Fn 键）")

            // 3. Verify 0 collisions & 0 MacBook pain-point keys across ALL 160 active preset shortcuts!
            let allShortcutsResp = try session.command("testShortcutEngine")
            XCTAssertEqual(allShortcutsResp["keymapPreset"] as? String, "macbookModern")
            let defaultShortcuts = try XCTUnwrap(allShortcutsResp["defaultShortcuts"] as? [String: String])
            XCTAssertEqual(defaultShortcuts.count, 160)

            var reverseMap: [String: String] = [:]
            let forbiddenTokens = [
                "PGUP", "PGDN", "HOME", "END", "DEL",
                "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12"
            ]
            for (cmdID, combo) in defaultShortcuts {
                XCTAssertNil(reverseMap[combo], "Duplicate shortcut \(combo) for \(cmdID) and \(reverseMap[combo] ?? "")")
                reverseMap[combo] = cmdID

                let tokens = combo.split(separator: "+").map(String.init)
                for bad in forbiddenTokens {
                    XCTAssertFalse(tokens.contains(bad), "MacBook Modern preset must contain zero \(bad) bindings, found \(cmdID)=\(combo)")
                }
            }

            // 4. Verify key MacBook Modern resolutions via `testShortcutEngine`
            let checks: [(key: String, code: String?, cmd: Bool, opt: Bool, shift: Bool, expected: String)] = [
                ("=", "Equal", true, false, false, "ZOOMIN"),
                ("-", "Minus", true, false, false, "ZOOMOUT"),
                ("d", "KeyD", true, false, false, "ENTERGRID"),
                ("/", "Slash", true, false, false, "FOLD"),
                ("?", "Slash", true, false, true, "FOLDALL"),
                ("÷", "Slash", true, true, false, "UNFOLDALL"),
                ("g", "KeyG", true, false, false, "SEARCHNEXT"),
                ("G", "KeyG", true, false, true, "SEARCHPREV"),
                ("k", "KeyK", true, false, false, "COMMANDPALETTE"),
                ("p", "KeyP", true, false, false, "QUICKJUMP"),
                ("=", "Equal", false, true, false, "INCSIZE"),
                ("-", "Minus", false, true, false, "DECSIZE"),
                ("RIGHT", nil, false, true, false, "INCWIDTH"),
                ("LEFT", nil, false, true, false, "DECWIDTH"),
                ("BACK", nil, true, false, false, "DELETE"),
                ("BACK", nil, false, false, true, "DELGRID"),
                ("ENTER", nil, false, false, true, "ENTERCELL_JUMPTOEND"),
                ("j", "KeyJ", true, false, false, "WRAP")
            ]
            for item in checks {
                var args: [String: Any] = [
                    "key": item.key,
                    "cmd": item.cmd,
                    "opt": item.opt,
                    "shift": item.shift
                ]
                if let code = item.code {
                    args["code"] = code
                }
                let res = try session.command("testShortcutEngine", args: args)
                XCTAssertEqual(
                    res["resolvedCommand"] as? String,
                    item.expected,
                    "Failed MacBook Modern resolution for key=\(item.key) code=\(item.code ?? "nil") cmd=\(item.cmd) opt=\(item.opt) shift=\(item.shift) -> computed=\(res["computedShortcut"] ?? "nil")"
                )
            }

            // 5. Open interactive MacBook Modern Chinese Tutorial (`HELP_MACBOOK_TUTORIAL`)
            _ = try session.command("runCommand", args: ["id": "HELP_MACBOOK_TUTORIAL"])
            let tutState = try session.inspect()
            XCTAssertEqual(tutState["documentName"] as? String, "MacBook 快捷键教程.cts")
            XCTAssertEqual(tutState["statusMessage"] as? String, "已打开 MacBook 现代快捷键互动教程。")
            let tutCTSURL = tempDir.appendingPathComponent("tutorial.cts")
            _ = try session.command("save", args: ["path": tutCTSURL.path])
            let tutSheet = try TreeSheetsCTS.readCTS(try Data(contentsOf: tutCTSURL))
            let tutText = collectAllText(tutSheet.root)
            XCTAssertTrue(tutText.contains("探索乐园"))
            XCTAssertTrue(tutText.contains("⌘D"))
            XCTAssertTrue(tutText.contains("⌘="))

            // 6. Open dynamic Shortcut Cheat Sheet (`HELP_SHORTCUT_CHEATSHEET`) and verify live MacBook Modern keys
            _ = try session.command("runCommand", args: ["id": "HELP_SHORTCUT_CHEATSHEET"])
            let cheatState = try session.inspect()
            XCTAssertEqual(cheatState["documentName"] as? String, "快捷键速查表.cts")
            let macCheatCTSURL = tempDir.appendingPathComponent("cheat-mac.cts")
            _ = try session.command("save", args: ["path": macCheatCTSURL.path])
            let macCheatSheet = try TreeSheetsCTS.readCTS(try Data(contentsOf: macCheatCTSURL))
            let cheatBody = collectAllText(macCheatSheet.root)
            XCTAssertTrue(cheatBody.contains("MacBook 现代版（零 Fn 键）"), "Cheat Sheet must show active MacBook preset title")
            XCTAssertTrue(cheatBody.contains("⌘="), "Cheat Sheet must show ⌘= for Zoom In")
            XCTAssertTrue(cheatBody.contains("⌘D"), "Cheat Sheet must show ⌘D for Add Subgrid")
            XCTAssertTrue(cheatBody.contains("⌘J"), "Cheat Sheet must show ⌘J for Wrap in Parent")
            XCTAssertTrue(cheatBody.contains("⌘/"), "Cheat Sheet must show ⌘/ for Fold")
            XCTAssertTrue(cheatBody.contains("⌘K"), "Cheat Sheet must show ⌘K for Command Palette")
            XCTAssertTrue(cheatBody.contains("⌘P"), "Cheat Sheet must show ⌘P for Quick Jump")
            XCTAssertTrue(cheatBody.contains("⌥→"), "Cheat Sheet must show ⌥→ for Increase Column Width")

            // 7. Switch back to Classic & refresh Cheat Sheet -> verify instant dynamic update, then back to MacBook Modern
            _ = try session.command("runCommand", args: ["id": "KEYMAP_CLASSIC"])
            _ = try session.command("runCommand", args: ["id": "HELP_SHORTCUT_CHEATSHEET"])
            let classicCheatCTSURL = tempDir.appendingPathComponent("cheat-classic.cts")
            _ = try session.command("save", args: ["path": classicCheatCTSURL.path])
            let classicCheatSheet = try TreeSheetsCTS.readCTS(try Data(contentsOf: classicCheatCTSURL))
            let classicCheatBody = collectAllText(classicCheatSheet.root)
            XCTAssertTrue(classicCheatBody.contains("经典 TreeSheets"))
            XCTAssertTrue(classicCheatBody.contains("⌘PGUP"))

            _ = try session.command("runCommand", args: ["id": "KEYMAP_MACBOOK"])

            // 8. Verify CUSTKEY dialog exposes `keymapPreset`
            _ = try session.command("runCommand", args: ["id": "CUSTKEY"])
            let custDialog = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
            XCTAssertEqual(custDialog["keymapPreset"] as? String, "macbookModern")
            _ = try session.command("dismissDialog")

            // 8B. Verify Herdr-style zero-bridge `CHECKUPDATES` dialog payload (`nomanker/treesheets-swift`)
            _ = try session.command("runCommand", args: ["id": "CHECKUPDATES"])
            let updateDialog = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
            XCTAssertEqual(updateDialog["kind"] as? String, "checkUpdates")
            XCTAssertEqual(updateDialog["repo"] as? String, "nomanker/treesheets-swift")
            XCTAssertEqual(updateDialog["currentVersion"] as? String, "0.1.0")
            XCTAssertTrue(((updateDialog["expectedAsset"] as? String) ?? "").hasPrefix("TreeSheets-macos-"))
            _ = try session.command("dismissDialog")
        }
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Unexpected AttributeGraph warning:\n\(capturedStderr)")

        // 9. Restart in a brand-new process and verify `keymapPreset == "macbookModern"` persisted cleanly!
        let session2 = try launchHeadlessSession(configDir: profileDir, endpointDir: endpointDir)
        defer { _ = session2.stopAndReadStderr() }
        let restarted = try session2.inspect()
        XCTAssertEqual(restarted["keymapPreset"] as? String, "macbookModern")
    }
}
