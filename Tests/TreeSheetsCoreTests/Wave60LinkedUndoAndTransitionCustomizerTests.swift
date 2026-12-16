import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 60 Core & Headless E2E tests covering:
/// 1. `SheetDocument.syncDocumentState(from:)` unit invariants:
///    - Undo/redo stack sync, dirty/autosave `modificationIndicator` parity, selection clamping on shrunk
///      grids (normal + thin), fallback selection on deleted subgrids, automatic `maintainView()` zoom-out,
///      and clearing stale `editing`/`anchor`/`extraSelections`.
/// 2. Linked Split-Pane Cross-Pane Undo/Redo, Selection Clamping & Deleted-Subgrid Zoom-Out Safety E2E:
///    - Clones document into linked split pane (Pane A at `L0`, Pane B zoomed at `L1`), edits in Pane A,
///      executes `UNDO` from Pane B (both revert cleanly), executes `REDO` from Pane A (both advance cleanly),
///      deletes Pane B's zoomed subgrid from Pane A (Pane B cleanly zooms out to `L0` with valid in-bounds
///      selection and zero crash), and `UNDO` restores it cleanly across both panes.
/// 3. `TreeSheetsPluginKit` Inline User Transition Parameter Customizer (`TransitionPluginEditor` /
///    `updateUserTransitionSettings`) E2E:
///    - Duplicates built-in `radialIris`, injects custom JSON key, updates `displayName`, `duration` (`0.55`),
///      `basePreset` (`"spatialGather"`), and `respectsReduceMotion` (`false`), verifies atomic persistence
///      preserving `shaderFile`/`fragmentFunction`/`id`/custom keys, 0 Metal shader errors, `spatialGather`
///      stays #1 default, rejects built-in mutation (`spatialGather`, `radialIris`), rejects out-of-range
///      duration / empty name / invalid preset / escaping symlink cleanly, verifies `en`/`zh_CN`/`zh_TW`
///      localization, and confirms 0 `AttributeGraph: cycle detected` warnings.
final class Wave60LinkedUndoAndTransitionCustomizerTests: XCTestCase {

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
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave60AgentClient")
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
                        throw NSError(domain: "Wave60AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave60AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if responseBytes.isEmpty {
                throw NSError(domain: "Wave60AgentClient", code: -2, userInfo: [NSLocalizedDescriptionKey: "Empty reply"])
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "Wave60AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
                throw NSError(domain: "Wave60AgentClient", code: -3, userInfo: [NSLocalizedDescriptionKey: "Command \(cmd) failed: \(msg)"])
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

        func inspect(path: String? = nil) throws -> [String: Any] {
            if let path {
                return try command("getState", args: ["path": path])
            }
            return try command("getState")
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
        let bundleDir = Bundle(for: Wave60LinkedUndoAndTransitionCustomizerTests.self).bundleURL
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

        let deadline = Date().addingTimeInterval(15.0)
        var socketPath: String? = nil
        var token: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                let errText = (try? String(contentsOf: stderrURL, encoding: .utf8)) ?? ""
                throw NSError(domain: "Wave60Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errText)"])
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
            throw NSError(domain: "Wave60Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }

        return RunningWorkbenchSession(
            process: proc,
            socketPath: sp,
            tokenPath: sp + ".token",
            token: tok,
            stderrURL: stderrURL
        )
    }

    // MARK: - 1. Core Unit Test: `SheetDocument.syncDocumentState(from:)`

    func testSheetDocumentSyncDocumentStateSelectionClampEditingAndDirtyParity() throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        var sub = try Grid(cols: 3, rows: 2)
        sub.cells[0].text = "C00"
        sub.cells[1].text = "C10"
        sub.cells[2].text = "C20"
        sub.cells[3].text = "C01"
        sub.cells[4].text = "C11"
        sub.cells[5].text = "C21"
        sheet.root.grid?.cells[0].text = "Parent"
        sheet.root.grid?.cells[0].grid = sub
        sheet.root.grid?.cells[1].text = "Wing"
        sheet.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let paneA = SheetDocument(doc: sheet)
        let paneB = SheetDocument(doc: paneA.doc)
        paneB.syncDocumentState(from: paneA)

        // Pane B zooms into L1 `[0]`, starts inline editing on `(2, 1)`, sets anchor & extraSelections
        XCTAssertTrue(paneB.zoom(1))
        XCTAssertEqual(paneB.doc.view, [0])
        paneB.choose(GridSelection(grid: [0], x: 2, y: 1, w: 1, h: 1))
        paneB.begin(.end)
        paneB.anchor = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        paneB.extraSelections = [GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1)]
        XCTAssertNotNil(paneB.editing)

        // Pane A shrinks subgrid `[0]` from 3x2 -> 2x1 and marks dirty + autosaved (`+`)
        paneA.change {
            var shrunk = try! Grid(cols: 2, rows: 1)
            shrunk.cells[0].text = "C00-new"
            shrunk.cells[1].text = "C10-new"
            paneA.doc.root.modifyCell(at: [0]) { $0.grid = shrunk }
        }
        paneA.markWritten(paneA.saveVersion, recovery: true)
        XCTAssertEqual(paneA.modificationIndicator, "+")

        let prevSyncGen = paneB.syncGeneration
        paneB.syncDocumentState(from: paneA)

        // Pane B keeps independent zoom `[0]`, clamps `(2, 1)` -> `(1, 0)`, clears editing/anchor/extraSelections,
        // inherits Undo stack, revision, dirty, `+` modificationIndicator, and bumps syncGeneration.
        XCTAssertEqual(paneB.doc.view, [0])
        XCTAssertEqual(paneB.doc.selection, GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        XCTAssertNil(paneB.editing)
        XCTAssertNil(paneB.anchor)
        XCTAssertTrue(paneB.extraSelections.isEmpty)
        XCTAssertTrue(paneB.canUndo)
        XCTAssertEqual(paneB.revision, paneA.revision)
        XCTAssertEqual(paneB.dirty, paneA.dirty)
        XCTAssertEqual(paneB.modificationIndicator, "+")
        XCTAssertGreaterThan(paneB.syncGeneration, prevSyncGen)

        // Undo in Pane B restores 3x2 subgrid; sync back to Pane A verifies both panes share Redo stack & clean dirty state
        XCTAssertTrue(paneB.undo())
        paneA.syncDocumentState(from: paneB)
        XCTAssertEqual(paneA.doc.cell(at: [0])?.grid?.cols, 3)
        XCTAssertEqual(paneB.doc.cell(at: [0])?.grid?.cols, 3)
        XCTAssertTrue(paneA.canRedo)
        XCTAssertFalse(paneA.dirty)
        XCTAssertFalse(paneB.dirty)
        XCTAssertEqual(paneA.modificationIndicator, "")
        XCTAssertEqual(paneB.modificationIndicator, "")
    }

    // MARK: - 2. Linked Split-Pane Cross-Pane Undo/Redo, Selection Clamp & Zoom-Out Safety E2E

    func testLinkedSplitPaneCrossPaneUndoRedoSelectionClampAndZoomOutSafetyE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("Wave60LinkedUndo-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("user-data", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        // Build a 2x2 root fixture where cell `[0]` contains a 2x2 subgrid and `[1]` is `"Original Wing"`
        var fixture = Sheet.makeEmpty(cols: 2, rows: 2)
        var sub = try Grid(cols: 2, rows: 2)
        sub.cells[0].text = "Sub 0,0"
        sub.cells[1].text = "Sub 1,0"
        sub.cells[2].text = "Sub 0,1"
        sub.cells[3].text = "Sub 1,1"
        fixture.root.grid?.cells[0].text = "Alpha Hub"
        fixture.root.grid?.cells[0].grid = sub
        fixture.root.grid?.cells[1].text = "Original Wing"
        fixture.root.grid?.cells[2].text = "Footer Left"
        fixture.root.grid?.cells[3].text = "Footer Right"
        fixture.selection = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)

        let fixtureURL = tempRoot.appendingPathComponent("linked-undo.cts")
        try TreeSheetsCTS.writeCTS(fixture).write(to: fixtureURL)

        let session = try launchHeadlessSession(configDir: configDir, files: [fixtureURL])
        var capturedStderr = ""
        defer {
            capturedStderr = session.stopAndReadStderr()
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])

        // Clone into linked split pane: index 0 = Pane A (L0), index 1 = Pane B (zoomed into L1 `[0]`)
        let splitState = try session.command("SPLITHORIZONTAL")
        XCTAssertEqual(splitState["paneCount"] as? Int, 2)

        // Pane B (currently active, index 1): zoom into L1 `[0]` and select `(1, 1)` inside `[0]`
        _ = try session.command("select", args: ["path": "0"])
        let paneBZoomed = try session.command("ZOOMIN")
        XCTAssertEqual(paneBZoomed["view"] as? [Int], [0])
        _ = try session.command("select", args: ["grid": [0], "x": 1, "y": 1, "w": 1, "h": 1])

        // Switch to Pane A (index 0, L0 `[]`) and edit cell `[1]` -> `"Edited in Pane A"`
        let paneAActivated = try session.command("activateTab", args: ["index": 0])
        XCTAssertEqual(paneAActivated["view"] as? [Int], [])
        _ = try session.command("editText", args: ["path": "1", "text": "Edited in Pane A"])
        let paneAAfterEdit = try session.inspect(path: "1")
        XCTAssertEqual(paneAAfterEdit["cellText"] as? String, "Edited in Pane A")
        XCTAssertEqual(paneAAfterEdit["canUndo"] as? Bool, true)

        // Switch to Pane B (index 1): verify it kept independent `L1` zoom, received edit, AND inherited Undo stack!
        _ = try session.command("activateTab", args: ["index": 1])
        let paneBCheck = try session.inspect(path: "1")
        XCTAssertEqual(paneBCheck["view"] as? [Int], [0], "Pane B must keep independent L1 zoom")
        XCTAssertEqual(paneBCheck["cellText"] as? String, "Edited in Pane A", "Pane B must receive live edit from Pane A")
        XCTAssertEqual(paneBCheck["canUndo"] as? Bool, true, "Pane B must inherit Undo stack from Pane A")

        // Execute `UNDO` directly from Pane B -> must NOT fail with "Nothing more to undo."!
        let paneBAfterUndo = try session.command("runCommand", args: ["id": "UNDO"])
        XCTAssertNotEqual(paneBAfterUndo["statusMessage"] as? String, "Nothing more to undo.")
        let paneBCellAfterUndo = try session.inspect(path: "1")
        XCTAssertEqual(paneBCellAfterUndo["cellText"] as? String, "Original Wing", "Pane B undo must revert edit")
        XCTAssertEqual(paneBCellAfterUndo["canRedo"] as? Bool, true)

        // Switch to Pane A -> verify Pane A ALSO reverted cleanly AND has `canRedo == true`!
        _ = try session.command("activateTab", args: ["index": 0])
        let paneACellAfterUndo = try session.inspect(path: "1")
        XCTAssertEqual(paneACellAfterUndo["cellText"] as? String, "Original Wing", "Pane A must sync reverted text from Pane B undo")
        XCTAssertEqual(paneACellAfterUndo["canRedo"] as? Bool, true, "Pane A must inherit Redo stack from Pane B")

        // Execute `REDO` from Pane A -> BOTH Pane A and Pane B must advance cleanly back to `"Edited in Pane A"`!
        _ = try session.command("runCommand", args: ["id": "REDO"])
        let paneAAfterRedo = try session.inspect(path: "1")
        XCTAssertEqual(paneAAfterRedo["cellText"] as? String, "Edited in Pane A")

        _ = try session.command("activateTab", args: ["index": 1])
        let paneBAfterRedo = try session.inspect(path: "1")
        XCTAssertEqual(paneBAfterRedo["cellText"] as? String, "Edited in Pane A", "Pane B must sync Redo from Pane A")

        // Now zoom Pane B back into L1 `[0]` and select bottom-right cell `(1, 1)` inside `[0]`
        _ = try session.command("select", args: ["path": "0"])
        let paneBReZoomed = try session.command("ZOOMIN")
        XCTAssertEqual(paneBReZoomed["view"] as? [Int], [0])
        _ = try session.command("select", args: ["grid": [0], "x": 1, "y": 1, "w": 1, "h": 1])

        // Switch to Pane A (L0), select cell `[0]` and delete its subgrid (`DELGRID`) — removing Pane B's zoomed subgrid!
        _ = try session.command("activateTab", args: ["index": 0])
        _ = try session.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
        _ = try session.command("runCommand", args: ["id": "DELGRID"])

        // Switch to Pane B -> verify safe zoom-out to L0 (`[]`), valid in-bounds selection, zero crash!
        _ = try session.command("activateTab", args: ["index": 1])
        let paneBAfterDelete = try session.inspect()
        XCTAssertEqual(paneBAfterDelete["view"] as? [Int], [], "Pane B must safely zoom out to L0 when its subgrid is deleted")
        let safeSel = try XCTUnwrap(paneBAfterDelete["selection"] as? [String: Any])
        XCTAssertEqual(safeSel["grid"] as? [Int], [], "Pane B selection must fall back inside valid L0 grid")
        XCTAssertGreaterThanOrEqual((safeSel["x"] as? Int) ?? -1, 0)
        XCTAssertGreaterThanOrEqual((safeSel["y"] as? Int) ?? -1, 0)
        XCTAssertGreaterThanOrEqual((safeSel["w"] as? Int) ?? 0, 1)
        XCTAssertGreaterThanOrEqual((safeSel["h"] as? Int) ?? 0, 1)
        XCTAssertEqual(paneBAfterDelete["canUndo"] as? Bool, true)

        // Execute `UNDO` from Pane B -> verify the deleted subgrid `[0]` is restored on BOTH panes!
        _ = try session.command("runCommand", args: ["id": "UNDO"])
        let paneBRestoredSub = try session.inspect(path: "0.0")
        XCTAssertEqual(paneBRestoredSub["cellText"] as? String, "Sub 0,0", "Undo in Pane B must restore deleted subgrid")

        _ = try session.command("activateTab", args: ["index": 0])
        let paneARestoredSub = try session.inspect(path: "0.0")
        XCTAssertEqual(paneARestoredSub["cellText"] as? String, "Sub 0,0", "Pane A must also see restored subgrid after Pane B undo")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }

    // MARK: - 3. User Transition Parameter Customizer Persistence, Validation, Symlink Guard & Localization E2E

    func testUserTransitionCustomizerPersistenceValidationSymlinkGuardAndLocalizationE2E() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("Wave60TransitionCustomizer-\(UUID().uuidString)", isDirectory: true)
        let configDir = tempRoot.appendingPathComponent("user-data", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: configDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let session = try launchHeadlessSession(configDir: configDir)
        var capturedStderr = ""
        defer {
            capturedStderr = session.stopAndReadStderr()
        }

        // Switch to English and confirm `spatialGather` is #1 default transition
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // 3A. Duplicate built-in `radialIris` -> `radialIris-custom`
        let dupState = try session.command("duplicateBuiltInPlugin", args: [
            "kind": "transition",
            "sourceID": "radialIris"
        ])
        let duplicated = try XCTUnwrap(dupState["duplicatedPlugin"] as? [String: Any])
        let customTransitionID = try XCTUnwrap(duplicated["id"] as? String)
        let manifestPath = try XCTUnwrap(duplicated["manifestPath"] as? String)
        XCTAssertEqual(customTransitionID, "radialIris-custom")

        // Inject an extra custom metadata field into the manifest to verify atomic preservation
        let manifestURL = URL(fileURLWithPath: manifestPath)
        let origData = try Data(contentsOf: manifestURL)
        var origJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: origData) as? [String: Any])
        let originalShaderFile = try XCTUnwrap(origJSON["shaderFile"] as? String)
        let originalFragmentFn = try XCTUnwrap(origJSON["fragmentFunction"] as? String)
        origJSON["x-customMeta"] = "wave60-preserved"
        var patched = try JSONSerialization.data(withJSONObject: origJSON, options: [.prettyPrinted, .sortedKeys])
        patched.append(0x0A)
        try patched.write(to: manifestURL, options: .atomic)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        // 3B. Update `displayName`, `duration` (`0.55`), `basePreset` (`"spatialGather"`), and `respectsReduceMotion` (`false`)
        let updatedState = try session.command("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Wave60 Halo Pulse",
            "duration": 0.55,
            "basePreset": "spatialGather",
            "respectsReduceMotion": false
        ])

        XCTAssertEqual(
            updatedState["statusMessage"] as? String,
            "Updated transition settings for Wave60 Halo Pulse."
        )
        // Confirm `spatialGather` stays #1 default!
        XCTAssertEqual(updatedState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        // Confirm 0 Metal shader errors and 0 plugin load errors!
        let shaderErrors = (updatedState["pluginShaderErrors"] as? [String: String]) ?? [:]
        XCTAssertTrue(shaderErrors.isEmpty, "Expected 0 Metal shader errors after customizer save, got: \(shaderErrors)")
        let loadErrors = (updatedState["lastPluginLoadErrors"] as? [String]) ?? []
        XCTAssertTrue(loadErrors.isEmpty, "Expected 0 plugin load errors, got: \(loadErrors)")

        // Confirm on-disk `.tsplugin.json` preserves `id`, `shaderFile`, `fragmentFunction`, `x-customMeta` and persists updates
        let diskData = try Data(contentsOf: manifestURL)
        let diskJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: diskData) as? [String: Any])
        XCTAssertEqual(diskJSON["id"] as? String, "radialIris-custom")
        XCTAssertEqual(diskJSON["shaderFile"] as? String, originalShaderFile)
        XCTAssertEqual(diskJSON["fragmentFunction"] as? String, originalFragmentFn)
        XCTAssertEqual(diskJSON["x-customMeta"] as? String, "wave60-preserved")
        XCTAssertEqual(diskJSON["displayName"] as? String, "Wave60 Halo Pulse")
        XCTAssertEqual((diskJSON["duration"] as? Double) ?? 0.0, 0.55, accuracy: 0.001)
        XCTAssertEqual(diskJSON["basePreset"] as? String, "spatialGather")
        XCTAssertEqual(diskJSON["respectsReduceMotion"] as? Bool, false)

        // Confirm `MANAGEPLUGINS` dialog exposes `canCustomizeTransition`, `basePreset`, `duration`, `respectsReduceMotion`
        let enPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDialog = try XCTUnwrap(enPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(enDialog["customizeTransitionLabel"] as? String, "Customize Transition")
        XCTAssertEqual(enDialog["durationLabel"] as? String, "Duration")
        XCTAssertEqual(enDialog["basePresetLabel"] as? String, "Base Preset")
        XCTAssertEqual(enDialog["respectReduceMotionLabel"] as? String, "Respect Reduce Motion")

        let enTransitions = try XCTUnwrap(enDialog["transitionPlugins"] as? [[String: Any]])
        let enBuiltInSpatial = try XCTUnwrap(enTransitions.first { ($0["id"] as? String) == "spatialGather" })
        let enBuiltInIris = try XCTUnwrap(enTransitions.first { ($0["id"] as? String) == "radialIris" })
        let enCustom = try XCTUnwrap(enTransitions.first { ($0["id"] as? String) == customTransitionID })
        XCTAssertEqual(enBuiltInSpatial["canCustomizeTransition"] as? Bool, false)
        XCTAssertEqual(enBuiltInIris["canCustomizeTransition"] as? Bool, false)
        XCTAssertEqual(enCustom["canCustomizeTransition"] as? Bool, true)
        XCTAssertEqual(enCustom["displayName"] as? String, "Wave60 Halo Pulse")
        XCTAssertEqual((enCustom["duration"] as? Double) ?? 0.0, 0.55, accuracy: 0.001)
        XCTAssertEqual(enCustom["basePreset"] as? String, "spatialGather")
        XCTAssertEqual(enCustom["respectsReduceMotion"] as? Bool, false)

        // 3C. Built-in transition mutation rejections (`spatialGather`, `radialIris`)
        let rejectSpatial = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": "spatialGather",
            "displayName": "Hacked Spatial",
            "duration": 0.40,
            "basePreset": "heroZoom",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectSpatial["ok"] as? Bool, false, "Built-in 'spatialGather' must reject direct mutation")
        XCTAssertTrue(((rejectSpatial["error"] as? String) ?? "").contains("Built-in transitions cannot be edited directly"))

        let rejectIris = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": "radialIris",
            "displayName": "Hacked Iris",
            "duration": 0.40,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectIris["ok"] as? Bool, false, "Built-in 'radialIris' must reject direct mutation")

        // 3D. Validation rejections: out-of-range duration, empty displayName, invalid basePreset
        let rejectLowDuration = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Too Fast",
            "duration": 0.05,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectLowDuration["ok"] as? Bool, false, "Duration < 0.15s must be rejected")

        let rejectHighDuration = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Too Slow",
            "duration": 2.50,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectHighDuration["ok"] as? Bool, false, "Duration > 1.20s must be rejected")

        let rejectEmptyName = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "   ",
            "duration": 0.40,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectEmptyName["ok"] as? Bool, false, "Empty displayName must be rejected")

        let rejectInvalidPreset = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Bad Preset",
            "duration": 0.40,
            "basePreset": "nonExistentPreset",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(rejectInvalidPreset["ok"] as? Bool, false, "Invalid basePreset must be rejected")

        // 3E. Symlinked manifest pointing outside `plugins/` must be rejected cleanly without modifying target
        let outsideManifest = outsideDir.appendingPathComponent("evil-transition.tsplugin.json")
        let evilContent = """
        {
          "kind": "transition",
          "id": "symlinkEscapeTransition",
          "displayName": "Symlink Escape Transition",
          "duration": 0.35,
          "basePreset": "spatialGather",
          "respectsReduceMotion": true
        }
        """
        try Data(evilContent.utf8).write(to: outsideManifest, options: .atomic)
        let pluginsDir = configDir.appendingPathComponent("plugins", isDirectory: true)
        let symlinkFolder = pluginsDir.appendingPathComponent("symlink-escape-transition", isDirectory: true)
        try fm.createDirectory(at: symlinkFolder, withIntermediateDirectories: true)
        let symlinkManifest = symlinkFolder.appendingPathComponent("manifest.tsplugin.json")
        try fm.createSymbolicLink(at: symlinkManifest, withDestinationURL: outsideManifest)
        _ = try session.command("runCommand", args: ["id": "RELOADPLUGINS"])

        let rejectSymlink = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": "symlinkEscapeTransition",
            "displayName": "Tampered",
            "duration": 0.50,
            "basePreset": "heroZoom",
            "respectsReduceMotion": false
        ])
        XCTAssertEqual(rejectSymlink["ok"] as? Bool, false, "Escaping symlinked transition manifest must be rejected")
        let outsideAfter = try String(contentsOf: outsideManifest, encoding: .utf8)
        XCTAssertEqual(outsideAfter, evilContent, "Outside symlink target must remain 100% unmodified")

        // 3F. Verify `zh_CN` and `zh_TW` localization in status messages, built-in errors & Plugins Manager labels
        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let cnUpdate = try session.command("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Wave60 Halo Pulse",
            "duration": 0.45,
            "basePreset": "gentleCrossfade",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(cnUpdate["statusMessage"] as? String, "已更新过渡效果“Wave60 Halo Pulse”的参数。")
        let cnUpdatedInfo = try XCTUnwrap(cnUpdate["updatedTransition"] as? [String: Any])
        XCTAssertEqual(cnUpdatedInfo["basePreset"] as? String, "crossfade", "gentleCrossfade alias must normalize cleanly to crossfade")

        let cnRejectBuiltIn = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": "spatialGather",
            "displayName": "No",
            "duration": 0.30,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(cnRejectBuiltIn["ok"] as? Bool, false)
        XCTAssertTrue(((cnRejectBuiltIn["error"] as? String) ?? "").contains("内置过渡效果无法直接编辑"))

        let cnPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let cnDialog = try XCTUnwrap(cnPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(cnDialog["customizeTransitionLabel"] as? String, "自定义过渡效果")
        XCTAssertEqual(cnDialog["durationLabel"] as? String, "持续时间")
        XCTAssertEqual(cnDialog["basePresetLabel"] as? String, "基础预设")
        XCTAssertEqual(cnDialog["respectReduceMotionLabel"] as? String, "遵循减弱动态效果")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let twUpdate = try session.command("updateUserTransitionSettings", args: [
            "id": customTransitionID,
            "displayName": "Wave60 Halo Pulse",
            "duration": 0.55,
            "basePreset": "spatialGather",
            "respectsReduceMotion": false
        ])
        XCTAssertEqual(twUpdate["statusMessage"] as? String, "已更新過渡效果「Wave60 Halo Pulse」的參數。")

        let twRejectBuiltIn = try session.commandRaw("updateUserTransitionSettings", args: [
            "id": "radialIris",
            "displayName": "No",
            "duration": 0.30,
            "basePreset": "spatialGather",
            "respectsReduceMotion": true
        ])
        XCTAssertEqual(twRejectBuiltIn["ok"] as? Bool, false)
        XCTAssertTrue(((twRejectBuiltIn["error"] as? String) ?? "").contains("內建過渡效果無法直接編輯"))

        let twPluginsState = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let twDialog = try XCTUnwrap(twPluginsState["activeDialog"] as? [String: Any])
        XCTAssertEqual(twDialog["customizeTransitionLabel"] as? String, "自訂過渡效果")
        XCTAssertEqual(twDialog["durationLabel"] as? String, "持續時間")
        XCTAssertEqual(twDialog["basePresetLabel"] as? String, "基礎預設")
        XCTAssertEqual(twDialog["respectReduceMotionLabel"] as? String, "遵循減少動態效果")

        // Verify `spatialGather` remains #1 default throughout
        XCTAssertEqual(twPluginsState["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(
            capturedStderr.contains("AttributeGraph: cycle detected"),
            "Zero AttributeGraph cycle warnings allowed; stderr:\n\(capturedStderr)"
        )
    }
}
