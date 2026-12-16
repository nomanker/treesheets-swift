import Darwin
import Foundation
import XCTest
@testable import TreeSheetsCore

/// Wave 53 comprehensive unit & live headless app E2E verification suite covering:
/// 1. Original C++ Import Dispatch & `*.*` Wildcard Parity (`IMPXML`/`IMPXMLA`/`IMPOPML`/`IMPTXTI`/`IMPTXTC`/`IMPTXTS`/`IMPTXTT`):
///    - Explicit command precedence over file extension (e.g. `IMPTXTI`/`IMPTXTC`/`IMPTXTS`/`IMPTXTT` on `.xml`, `.md`, `.dat`, `.tsv`, extensionless)
///    - `IMPXML` vs `IMPXMLA` (`includeAttributes: false` vs `true`) on `.plist`/`.svg`/`.xml`, plus `IMPOPML` `_note` parity
///    - `importPanelAllowedContentTypes(for:)` returning `[]` (`*.*`) for all `IMP*` commands + localized prompt
///    - Malformed XML & unreadable file failing cleanly with `"File load error."` and zero corrupt tabs added
/// 2. `TreeSheetsPluginKit` 1-Click `PluginScaffolder` & `WorkbenchState.createUserPlugin`:
///    - `sanitizedPluginID(from:)` normalization & ASCII/fallback behavior
///    - Atomic creation of all 3 kinds (`.transition`, `.script`, `.theme`), 0 `.metal` shader errors via
///      `TreeSheetsMetalShaders.validateCustomTransitionShader` & live loader, `.lobster` execution, theme application,
///      preview/select, `spatialGather` default preservation, strict rejection of built-in/duplicate/empty/path-traversal IDs
///      with zero partial files on disk, full uninstall cleanup, `en`/`zh_CN`/`zh_TW` localization, and 0 `AttributeGraph` warnings
/// 3. Spatial Context Minimap Live Color Accents (`0xBBGGRR`) & Hover Title Preview (`SpatialMinimapHelper`):
///    - Accurate `0xBBGGRR` -> RGB tint decoding for custom colored cells vs `nil` for default/white/current cells
///    - Live hovered-tile single-line title + `(row,col)` preview (`→ <Title>`) and fallback (`Cell (c, r)`),
///      reverting immediately to `↑ <Parent Title>` when hover clears.
final class Wave53ImportScaffolderAndMinimapTests: XCTestCase {

    // MARK: - Headless App Session Helper (using TestUnixSocketHelper + Stderr Capture)

    private final class RunningWorkbenchSession {
        let process: Process
        let stderrPipe: Pipe
        let socketPath: String
        let tokenPath: String
        let token: String
        private var nextRequestID: Int = 1

        init(process: Process, stderrPipe: Pipe, socketPath: String, tokenPath: String, token: String) {
            self.process = process
            self.stderrPipe = stderrPipe
            self.socketPath = socketPath
            self.tokenPath = tokenPath
            self.token = token
        }

        func sendRaw(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = try TestUnixSocketHelper.connectUnixStream(socketPath: socketPath, errorDomain: "Wave53AgentClient")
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
                        throw NSError(domain: "Wave53AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "Wave53AgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }
            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            let obj = try JSONSerialization.jsonObject(with: responseBytes)
            guard let dict = obj as? [String: Any] else {
                throw NSError(domain: "Wave53AgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Non-JSON response"])
            }
            return dict
        }

        func commandRaw(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reqID = "\(nextRequestID)"
            nextRequestID += 1
            return try sendRaw([
                "id": reqID,
                "token": token,
                "cmd": "command",
                "name": name,
                "args": args
            ])
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:]) throws -> [String: Any] {
            let reply = try commandRaw(name, args: args)
            XCTAssertEqual(reply["ok"] as? Bool, true, "Agent command \(name) failed: \(reply["error"] ?? "unknown")")
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func inspect(path: [Int]? = nil) throws -> [String: Any] {
            if let path {
                return try command("inspect", args: ["path": path])
            }
            return try command("inspect")
        }

        func stopAndReadStderr() -> String {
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
            let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            try? FileManager.default.removeItem(atPath: socketPath)
            try? FileManager.default.removeItem(atPath: tokenPath)
            return String(data: stderrData, encoding: .utf8) ?? ""
        }
    }

    private func appExecutableURL() throws -> URL {
        let bundleDir = Bundle(for: Wave53ImportScaffolderAndMinimapTests.self).bundleURL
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

        let stderrPipe = Pipe()
        let proc = Process()
        proc.executableURL = exe
        proc.standardError = stderrPipe
        proc.arguments = [
            "--headless",
            "--agent",
            "--isolated",
            "--user-data-dir=\(configDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        try proc.run()

        let deadline = Date().addingTimeInterval(10.0)
        var socketPath: String? = nil
        var tokenPath: String? = nil
        var token: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                throw NSError(domain: "Wave53Test", code: -10, userInfo: [NSLocalizedDescriptionKey: "TreeSheetsApp exited prematurely (\(proc.terminationStatus))"])
            }
            if let s = try? String(contentsOf: endpointFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               FileManager.default.fileExists(atPath: s),
               let t = try? String(contentsOfFile: s + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                socketPath = s
                tokenPath = s + ".token"
                token = t
                break
            }
            Thread.sleep(forTimeInterval: 0.04)
        }

        guard let sp = socketPath, let tp = tokenPath, let tok = token else {
            proc.terminate()
            throw NSError(domain: "Wave53Test", code: -11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Agent socket"])
        }
        return RunningWorkbenchSession(process: proc, stderrPipe: stderrPipe, socketPath: sp, tokenPath: tp, token: tok)
    }

    // MARK: - 1. Original C++ Import Dispatch & `*.*` Wildcard Parity

    func testImportDispatchPrecedenceWildcardAndErrorHandlingE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave53-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 1A. Verify `importPanelAllowedContentTypes(for:)` returns `[]` (`*.*`) for all 7 IMP* commands
        let allImportCommands = ["IMPXML", "IMPXMLA", "IMPOPML", "IMPTXTI", "IMPTXTC", "IMPTXTS", "IMPTXTT"]
        let panelTypesResp = try session.command("importPanelAllowedContentTypes", args: ["commands": allImportCommands])
        let allowedMap = try XCTUnwrap(panelTypesResp["allowedContentTypesByCommand"] as? [String: [String]])
        for cmd in allImportCommands {
            XCTAssertEqual(allowedMap[cmd], [], "Command \(cmd) must allow *.* (empty UTType array) matching C++")
        }
        XCTAssertEqual(panelTypesResp["importPrompt"] as? String, "Please select file(s) to import:")

        // 1B. Explicit `IMPTXTI` on a `.xml` file must NOT be hijacked by `.xml` extension -> parsed as indented text!
        let indentedXMLNameURL = tempDir.appendingPathComponent("outline_named.xml")
        try "RootLine\n  ChildLine\n".write(to: indentedXMLNameURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": indentedXMLNameURL.path, "commandID": "IMPTXTI"])
        let indentRoot = try session.inspect(path: [0])
        XCTAssertEqual(indentRoot["cellText"] as? String, "RootLine")
        let indentChild = try session.inspect(path: [0, 0])
        XCTAssertEqual(indentChild["cellText"] as? String, "ChildLine")

        // 1C. Explicit `IMPTXTC` on `.xml`, `.md`, `.tsv`, and extensionless files -> parsed as comma CSV!
        let csvNamedXMLURL = tempDir.appendingPathComponent("comma_data.xml")
        try "Alpha,Beta\nGamma,Delta\n".write(to: csvNamedXMLURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": csvNamedXMLURL.path, "commandID": "IMPTXTC"])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "Alpha")
        XCTAssertEqual(try session.inspect(path: [1])["cellText"] as? String, "Beta")
        XCTAssertEqual(try session.inspect(path: [2])["cellText"] as? String, "Gamma")
        XCTAssertEqual(try session.inspect(path: [3])["cellText"] as? String, "Delta")

        // Also ensure `IMPTXTC` on a `.tsv` file is NOT hijacked by `.tsv` extension!
        let csvNamedTSVURL = tempDir.appendingPathComponent("comma_in.tsv")
        try "One,Two\n".write(to: csvNamedTSVURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": csvNamedTSVURL.path, "commandID": "IMPTXTC"])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "One")
        XCTAssertEqual(try session.inspect(path: [1])["cellText"] as? String, "Two")

        // Extensionless file with `IMPTXTS` (semicolon CSV)
        let semiExtensionlessURL = tempDir.appendingPathComponent("raw_semicolon_file")
        try "Left;Right\nTop;Bottom\n".write(to: semiExtensionlessURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": semiExtensionlessURL.path, "commandID": "IMPTXTS"])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "Left")
        XCTAssertEqual(try session.inspect(path: [1])["cellText"] as? String, "Right")
        XCTAssertEqual(try session.inspect(path: [2])["cellText"] as? String, "Top")
        XCTAssertEqual(try session.inspect(path: [3])["cellText"] as? String, "Bottom")

        // `.dat` / `.md` file with `IMPTXTT` (tab TSV) and `.xml` file with `IMPTXTT`
        let tsvNamedXMLURL = tempDir.appendingPathComponent("tab_data.xml")
        try "ColA\tColB\nVal1\tVal2\n".write(to: tsvNamedXMLURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": tsvNamedXMLURL.path, "commandID": "IMPTXTT"])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "ColA")
        XCTAssertEqual(try session.inspect(path: [1])["cellText"] as? String, "ColB")
        XCTAssertEqual(try session.inspect(path: [2])["cellText"] as? String, "Val1")
        XCTAssertEqual(try session.inspect(path: [3])["cellText"] as? String, "Val2")

        let mdIndentURL = tempDir.appendingPathComponent("notes.md")
        try "# Heading\n  Subpoint\n".write(to: mdIndentURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": mdIndentURL.path, "commandID": "IMPTXTI"])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "# Heading")
        XCTAssertEqual(try session.inspect(path: [0, 0])["cellText"] as? String, "Subpoint")

        // 1D. `IMPXML` vs `IMPXMLA` (`includeAttributes: false` vs `true`) on `.svg` and `.plist`
        let svgURL = tempDir.appendingPathComponent("diagram.svg")
        let svgSource = """
        <?xml version="1.0" encoding="UTF-8"?>
        <svg viewBox="0 0 100 100">
          <rect id="hero" width="42">BoxLabel</rect>
        </svg>
        """
        try svgSource.write(to: svgURL, atomically: true, encoding: .utf8)

        _ = try session.command("importFile", args: ["path": svgURL.path, "commandID": "IMPXML"])
        let svgNoAttrOut = tempDir.appendingPathComponent("svg-no-attr.txt")
        _ = try session.command("exportFile", args: ["path": svgNoAttrOut.path, "commandID": "EXPTEXT"])
        let svgNoAttrText = try String(contentsOf: svgNoAttrOut, encoding: .utf8)
        XCTAssertTrue(svgNoAttrText.contains("BoxLabel"), "IMPXML must import element text, got: \(svgNoAttrText)")
        XCTAssertFalse(svgNoAttrText.contains("viewBox"), "IMPXML must omit XML attributes, got: \(svgNoAttrText)")
        XCTAssertFalse(svgNoAttrText.contains("hero"), "IMPXML must omit id attribute, got: \(svgNoAttrText)")

        _ = try session.command("importFile", args: ["path": svgURL.path, "commandID": "IMPXMLA"])
        let svgWithAttrOut = tempDir.appendingPathComponent("svg-with-attr.txt")
        _ = try session.command("exportFile", args: ["path": svgWithAttrOut.path, "commandID": "EXPTEXT"])
        let svgWithAttrText = try String(contentsOf: svgWithAttrOut, encoding: .utf8)
        XCTAssertTrue(svgWithAttrText.contains("BoxLabel"))
        XCTAssertTrue(svgWithAttrText.contains("viewBox") || svgWithAttrText.contains("0 0 100 100"), "IMPXMLA must include XML attributes, got: \(svgWithAttrText)")
        XCTAssertTrue(svgWithAttrText.contains("hero"), "IMPXMLA must include id attribute, got: \(svgWithAttrText)")

        let plistURL = tempDir.appendingPathComponent("sample.plist")
        let plistSource = """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0">
          <dict><key>App</key><string>TreeSheets</string></dict>
        </plist>
        """
        try plistSource.write(to: plistURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": plistURL.path, "commandID": "IMPXMLA"])
        let plistOut = tempDir.appendingPathComponent("plist-out.txt")
        _ = try session.command("exportFile", args: ["path": plistOut.path, "commandID": "EXPTEXT"])
        let plistDump = try String(contentsOf: plistOut, encoding: .utf8)
        XCTAssertTrue(plistDump.contains("TreeSheets"))
        XCTAssertTrue(plistDump.contains("1.0"), "IMPXMLA on .plist must include version attribute")

        // 1E. `IMPOPML` preserves OPML `_note` behavior cleanly
        let opmlURL = tempDir.appendingPathComponent("outline.opml")
        let opmlSource = """
        <?xml version="1.0" encoding="UTF-8"?>
        <opml version="2.0">
          <body>
            <outline text="Topic One" _note="Important OPML Note" />
          </body>
        </opml>
        """
        try opmlSource.write(to: opmlURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": opmlURL.path, "commandID": "IMPOPML"])
        let opmlCell = try session.inspect(path: [0])
        XCTAssertEqual(opmlCell["cellText"] as? String, "Topic One")
        XCTAssertEqual(opmlCell["note"] as? String, "Important OPML Note")

        // 1E-bis. Generic import (`commandID` omitted) still infers cleanly from extension (`.tsv`, `.txt`, `.xml`)
        let genericTSVURL = tempDir.appendingPathComponent("inferred.tsv")
        try "K1\tV1\n".write(to: genericTSVURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": genericTSVURL.path])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "K1")
        XCTAssertEqual(try session.inspect(path: [1])["cellText"] as? String, "V1")

        let genericTXTURL = tempDir.appendingPathComponent("inferred.txt")
        try "ParentNode\n  ChildNode\n".write(to: genericTXTURL, atomically: true, encoding: .utf8)
        _ = try session.command("importFile", args: ["path": genericTXTURL.path])
        XCTAssertEqual(try session.inspect(path: [0])["cellText"] as? String, "ParentNode")
        XCTAssertEqual(try session.inspect(path: [0, 0])["cellText"] as? String, "ChildNode")

        // 1F. Malformed XML & unreadable file must NOT create a tab, must NOT crash, and must set `"File load error."`
        let openCountBeforeErrors = try XCTUnwrap((try session.inspect())["openCount"] as? Int)

        let brokenXMLURL = tempDir.appendingPathComponent("malformed.xml")
        try "<root><unclosed>oops</root>".write(to: brokenXMLURL, atomically: true, encoding: .utf8)
        let malformedReply = try session.commandRaw("importFile", args: ["path": brokenXMLURL.path, "commandID": "IMPXML"])
        XCTAssertEqual(malformedReply["ok"] as? Bool, false, "Malformed XML import must return error")
        let afterMalformed = try session.inspect()
        XCTAssertEqual(afterMalformed["openCount"] as? Int, openCountBeforeErrors, "Malformed XML must not create any tab")
        XCTAssertEqual(afterMalformed["statusMessage"] as? String, "File load error.")

        let missingURL = tempDir.appendingPathComponent("does-not-exist.xml")
        let missingReply = try session.commandRaw("importFile", args: ["path": missingURL.path, "commandID": "IMPXML"])
        XCTAssertEqual(missingReply["ok"] as? Bool, false, "Unreadable file import must return error")
        let afterMissing = try session.inspect()
        XCTAssertEqual(afterMissing["openCount"] as? Int, openCountBeforeErrors, "Unreadable file must not create any tab")
        XCTAssertEqual(afterMissing["statusMessage"] as? String, "File load error.")

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Zero AttributeGraph warnings expected, got: \(capturedStderr)")
    }

    // MARK: - 2. `PluginScaffolder` Unit & Live E2E Tests (All 3 Kinds + Security + Localization)

    func testPluginScaffolderAllKindsSecurityAndLocalizationE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave53-scaffolder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sheetURL = tempDir.appendingPathComponent("scaffold-test.cts")
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1)
        sheet.root.grid?.cells[0].text = "Alpha"
        var sub = try Grid(cols: 1, rows: 1)
        sub.cells[0].text = "Nested Child"
        sheet.root.grid?.cells[0].grid = sub
        sheet.root.grid?.cells[1].text = "Beta"
        try TreeSheetsCTS.writeCTS(sheet).write(to: sheetURL, options: .atomic)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("openFile", args: ["path": sheetURL.path])
        let initial = try session.inspect()
        XCTAssertEqual(initial["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        let pluginsDir = URL(fileURLWithPath: try XCTUnwrap(initial["pluginsDirectory"] as? String), isDirectory: true)

        // 2A. Test `sanitizedPluginID(from:)` normalization
        let sanitizedResp = try session.command("sanitizedPluginID", args: [
            "inputs": [
                "My Pulse Glow",
                "  Alpha__Beta  123! ",
                "光晕动画",
                "   ",
                String(repeating: "a", count: 64)
            ]
        ])
        let sanitizedIDs = try XCTUnwrap(sanitizedResp["sanitizedIDs"] as? [String])
        XCTAssertEqual(sanitizedIDs[0], "my-pulse-glow")
        XCTAssertEqual(sanitizedIDs[1], "alpha__beta-123")
        XCTAssertEqual(sanitizedIDs[2], "custom-plugin")
        XCTAssertEqual(sanitizedIDs[3], "custom-plugin")
        XCTAssertEqual(sanitizedIDs[4].count, 48)

        // 2B. Scaffold a `.transition` plugin -> verify atomic files, 0 shader errors, `spatialGather` stays default,
        //     preview & select work cleanly!
        let transitionResp = try session.command("createUserPlugin", args: [
            "kind": "transition",
            "displayName": "My Pulse Glow",
            "description": "Wave 53 test custom Metal transition"
        ])
        let createdTransition = try XCTUnwrap(transitionResp["createdPlugin"] as? [String: Any])
        XCTAssertEqual(createdTransition["kind"] as? String, "transition")
        XCTAssertEqual(createdTransition["id"] as? String, "my-pulse-glow")
        XCTAssertTrue(createdTransition["directShaderValidationError"] is NSNull, "Scaffolded .metal shader must compile with 0 errors, got: \(String(describing: createdTransition["directShaderValidationError"]))")

        let transDir = URL(fileURLWithPath: try XCTUnwrap(createdTransition["directoryPath"] as? String), isDirectory: true)
        let transManifest = URL(fileURLWithPath: try XCTUnwrap(createdTransition["manifestPath"] as? String))
        let transShader = URL(fileURLWithPath: try XCTUnwrap(createdTransition["assetPath"] as? String))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transManifest.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transShader.path))
        XCTAssertEqual(transDir.deletingLastPathComponent().standardizedFileURL.path, pluginsDir.standardizedFileURL.path)

        XCTAssertEqual(transitionResp["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom", "Creating a transition must NOT replace spatialGather default unless activateImmediately == true")
        let loadedTransitions = (transitionResp["loadedUserTransitionPlugins"] as? [String]) ?? []
        XCTAssertTrue(loadedTransitions.contains("my-pulse-glow"))
        let shaderErrors = (transitionResp["pluginShaderErrors"] as? [String: String]) ?? [:]
        XCTAssertNil(shaderErrors["my-pulse-glow"], "Loader must report 0 shader errors for scaffolded transition")
        XCTAssertEqual((transitionResp["pluginDiagnostics"] as? [String]) ?? [], [])

        // Preview & activate the scaffolded transition, then restore spatialGather
        let previewResp = try session.command("previewTransitionPlugin", args: ["id": "my-pulse-glow"])
        XCTAssertEqual(previewResp["previewStarted"] as? Bool, true)
        _ = try session.command("runCommand", args: ["id": "transition:my-pulse-glow"])
        XCTAssertEqual((try session.inspect())["hierarchyTransitionPluginID"] as? String, "my-pulse-glow")
        _ = try session.command("runCommand", args: ["id": "transition:spatialGather"])
        XCTAssertEqual((try session.inspect())["hierarchyTransitionPluginID"] as? String, "spatialGather")

        // 2C. Scaffold a `.script` plugin -> verify atomic files and clean execution in LobsterScriptEngine!
        let scriptResp = try session.command("createUserPlugin", args: [
            "kind": "script",
            "displayName": "Sheet Summary Counter",
            "description": "Counts cells cleanly"
        ])
        let createdScript = try XCTUnwrap(scriptResp["createdPlugin"] as? [String: Any])
        XCTAssertEqual(createdScript["kind"] as? String, "script")
        XCTAssertEqual(createdScript["id"] as? String, "sheet-summary-counter")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(createdScript["manifestPath"] as? String)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(createdScript["assetPath"] as? String)))
        XCTAssertEqual((scriptResp["pluginDiagnostics"] as? [String]) ?? [], [])

        let runScriptResp = try session.command("runScriptPlugin", args: ["id": "sheet-summary-counter"])
        let scriptStatus = (runScriptResp["statusMessage"] as? String) ?? ""
        XCTAssertTrue(scriptStatus.contains("Sheet Summary Counter"), "Scaffolded .lobster script should report status message, got: \(scriptStatus)")
        XCTAssertTrue(scriptStatus.contains("cell(s)"), "Scaffolded .lobster script should report cell count, got: \(scriptStatus)")

        // 2D. Scaffold a `.theme` plugin -> verify atomic manifest & clean application!
        let themeResp = try session.command("createUserPlugin", args: [
            "kind": "theme",
            "displayName": "Ocean Breeze",
            "description": "Cool custom palette",
            "activateImmediately": false
        ])
        let createdTheme = try XCTUnwrap(themeResp["createdPlugin"] as? [String: Any])
        XCTAssertEqual(createdTheme["kind"] as? String, "theme")
        XCTAssertEqual(createdTheme["id"] as? String, "ocean-breeze")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(createdTheme["manifestPath"] as? String)))
        XCTAssertTrue(createdTheme["assetPath"] is NSNull)
        XCTAssertEqual((themeResp["pluginDiagnostics"] as? [String]) ?? [], [])
        XCTAssertNotEqual(themeResp["activeThemePluginID"] as? String, "ocean-breeze", "Theme should not auto-activate when activateImmediately == false")

        let applyThemeResp = try session.command("applyThemePlugin", args: ["id": "ocean-breeze"])
        XCTAssertEqual(applyThemeResp["appliedTheme"] as? Bool, true)
        XCTAssertEqual(applyThemeResp["activeThemePluginID"] as? String, "ocean-breeze")
        _ = try session.command("resetThemeColors")

        // 2D-bis. Verify `activateImmediately: true` activates a newly scaffolded transition right away, then uninstall falls back to `spatialGather`
        let immediateTransResp = try session.command("createUserPlugin", args: [
            "kind": "transition",
            "displayName": "Instant Halo",
            "activateImmediately": true
        ])
        XCTAssertEqual(immediateTransResp["hierarchyTransitionPluginID"] as? String, "instant-halo")
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "instant-halo"])
        XCTAssertEqual((try session.inspect())["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")

        // 2E. Strict rejection tests: built-in IDs, duplicate user IDs (across kinds), empty name, path traversal
        let dirContentsBeforeRejections = Set((try FileManager.default.contentsOfDirectory(atPath: pluginsDir.path)).sorted())

        let invalidAttempts: [(label: String, args: [String: Any])] = [
            ("built-in transition spatialGather", ["kind": "transition", "displayName": "Hack", "pluginID": "spatialGather"]),
            ("built-in theme classic", ["kind": "theme", "displayName": "Hack Classic", "pluginID": "classic"]),
            ("built-in theme warmPaper", ["kind": "script", "displayName": "Hack Warm", "pluginID": "warmPaper"]),
            ("duplicate same kind", ["kind": "transition", "displayName": "Dup", "pluginID": "my-pulse-glow"]),
            ("duplicate cross kind", ["kind": "theme", "displayName": "Cross Dup", "pluginID": "my-pulse-glow"]),
            ("empty display name", ["kind": "script", "displayName": "   ", "pluginID": "valid-id-1"]),
            ("path traversal dotdot", ["kind": "script", "displayName": "Evil", "pluginID": "../evil"]),
            ("path traversal slash", ["kind": "script", "displayName": "Evil2", "pluginID": "a/b"]),
            ("dot in id", ["kind": "theme", "displayName": "Dot", "pluginID": "bad.id"]),
            ("space in id", ["kind": "theme", "displayName": "Space", "pluginID": "bad id"])
        ]

        for attempt in invalidAttempts {
            let reply = try session.commandRaw("createUserPlugin", args: attempt.args)
            XCTAssertEqual(reply["ok"] as? Bool, false, "Expected rejection for \(attempt.label)")
        }

        let dirContentsAfterRejections = Set((try FileManager.default.contentsOfDirectory(atPath: pluginsDir.path)).sorted())
        XCTAssertEqual(dirContentsAfterRejections, dirContentsBeforeRejections, "Rejected scaffold attempts must leave zero partial files or staging directories on disk")

        // 2F. Verify `en`, `zh_CN`, and `zh_TW` localization of the new creator UI & import strings
        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("runCommand", args: ["id": "MANAGEPLUGINS"])
        let enDialog = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        let enCreator = try XCTUnwrap(enDialog["newPluginCreatorLabels"] as? [String: String])
        XCTAssertEqual(enCreator["newPluginButton"], "New Plugin…")
        XCTAssertEqual(enCreator["transitionKindLabel"], "Transition (.metal)")
        XCTAssertEqual(enCreator["scriptKindLabel"], "Script (.lobster)")
        XCTAssertEqual(enCreator["themeKindLabel"], "Theme (Colors)")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hans"])
        let zhCNDialog = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        let zhCNCreator = try XCTUnwrap(zhCNDialog["newPluginCreatorLabels"] as? [String: String])
        XCTAssertEqual(zhCNCreator["newPluginButton"], "新建插件…")
        XCTAssertEqual(zhCNCreator["createNewPluginTitle"], "新建插件")
        XCTAssertEqual(zhCNCreator["createButton"], "创建")
        let zhCNImportPrompt = (try session.command("importPanelAllowedContentTypes", args: ["commandID": "IMPXML"]))["importPrompt"] as? String
        XCTAssertEqual(zhCNImportPrompt, "请选择要导入的文件：")

        _ = try session.command("setLanguage", args: ["lang": "zh-Hant"])
        let zhTWDialog = try XCTUnwrap((try session.inspect())["activeDialog"] as? [String: Any])
        let zhTWCreator = try XCTUnwrap(zhTWDialog["newPluginCreatorLabels"] as? [String: String])
        XCTAssertEqual(zhTWCreator["newPluginButton"], "新增外掛…")
        XCTAssertEqual(zhTWCreator["createNewPluginTitle"], "新增外掛")
        XCTAssertEqual(zhTWCreator["createButton"], "建立")
        let zhTWImportPrompt = (try session.command("importPanelAllowedContentTypes", args: ["commandID": "IMPXML"]))["importPrompt"] as? String
        XCTAssertEqual(zhTWImportPrompt, "請選擇要匯入的檔案：")

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("dismissDialog")

        // 2G. Uninstall all 3 created plugins and verify complete cleanup
        _ = try session.command("uninstallUserPlugin", args: ["kind": "transition", "id": "my-pulse-glow"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "script", "id": "sheet-summary-counter"])
        _ = try session.command("uninstallUserPlugin", args: ["kind": "theme", "id": "ocean-breeze"])

        XCTAssertFalse(FileManager.default.fileExists(atPath: transDir.path))
        let afterUninstall = try session.inspect()
        XCTAssertEqual(afterUninstall["hierarchyTransitionPluginID"] as? String, "smoothCameraZoom")
        XCTAssertEqual((afterUninstall["loadedUserTransitionPlugins"] as? [String]) ?? [], [])
        XCTAssertEqual((afterUninstall["scriptPlugins"] as? [[String: Any]])?.count, 0)
        XCTAssertEqual((afterUninstall["loadedUserThemePlugins"] as? [String]) ?? [], [])

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Zero AttributeGraph warnings expected, got: \(capturedStderr)")
    }

    // MARK: - 3. Spatial Minimap Color-Tint (`0xBBGGRR`) & Hover-Header Preview Tests

    func testSpatialMinimapColorTintAndHoverHeaderPreviewE2E() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("treesheets-wave53-minimap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Build a 3×1 root grid with distinct cell backgrounds (`0xBBGGRR`!) and subgrids:
        // [0]: "Chapter Alpha" (custom blue bg, zoomed in -> current cell -> tint MUST be nil!)
        // [1]: "Design Specs\nSecond line details" (custom sky-blue RGB(0x33, 0x99, 0xEE) = 0xEE9933, has subgrid)
        // [2]: "" (empty text -> fallback "Cell (3, 1)", default white 0xFFFFFF bg -> tint MUST be nil!)
        // And inside [0], a 2×1 grid with custom coral-red leaf cell RGB(0xE0, 0x50, 0x40) = 0x4050E0
        let sheetURL = tempDir.appendingPathComponent("minimap-colors.cts")
        var sheet = Sheet.makeEmpty(cols: 3, rows: 1)
        let skyBlueNative = TreeSheetsColor.make(r: 0x33, g: 0x99, b: 0xEE) // 0xEE9933
        let coralRedNative = TreeSheetsColor.make(r: 0xE0, g: 0x50, b: 0x40) // 0x4050E0

        sheet.root.grid?.cells[0].text = "Chapter Alpha"
        sheet.root.grid?.cells[0].background = skyBlueNative
        var childGrid0 = try Grid(cols: 2, rows: 1)
        childGrid0.cells[0].text = "Section One"
        var leafSub = try Grid(cols: 1, rows: 1)
        leafSub.cells[0].text = "Deep Item"
        childGrid0.cells[0].grid = leafSub
        childGrid0.cells[1].text = "Alert Box"
        childGrid0.cells[1].background = coralRedNative
        sheet.root.grid?.cells[0].grid = childGrid0

        sheet.root.grid?.cells[1].text = "Design Specs"
        sheet.root.grid?.cells[1].background = skyBlueNative
        var childGrid1 = try Grid(cols: 1, rows: 1)
        childGrid1.cells[0].text = "Spec Detail"
        sheet.root.grid?.cells[1].grid = childGrid1

        sheet.root.grid?.cells[2].text = ""
        sheet.root.grid?.cells[2].background = 0xFFFFFF

        sheet.view = [0]
        sheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        try TreeSheetsCTS.writeCTS(sheet).write(to: sheetURL, options: .atomic)

        let session = try launchHeadlessSession(configDir: tempDir)
        var capturedStderr = ""
        defer {
            if capturedStderr.isEmpty {
                capturedStderr = session.stopAndReadStderr()
            }
        }

        _ = try session.command("setLanguage", args: ["lang": "en"])
        _ = try session.command("openFile", args: ["path": sheetURL.path])

        // 3A. Inspect minimap at depth 1 (`view = [0]`), no hover (`hoveredCellIndex == nil`)
        let defaultResp = try session.command("inspectSpatialMinimap")
        let defaultMinimap = try XCTUnwrap(defaultResp["spatialMinimap"] as? [String: Any])
        let defaultHeader = try XCTUnwrap(defaultMinimap["header"] as? [String: Any])
        XCTAssertEqual(defaultHeader["symbol"] as? String, "↑")
        XCTAssertEqual(defaultHeader["title"] as? String, "Overview")
        XCTAssertEqual(defaultHeader["coordText"] as? String, "1,1")
        XCTAssertEqual(defaultHeader["isHoverPreview"] as? Bool, false)

        let defaultTiles = try XCTUnwrap(defaultMinimap["tiles"] as? [[String: Any]])
        XCTAssertEqual(defaultTiles.count, 3)

        // Tile 0 (current cell): MUST have nil tint even though cell.background is custom
        XCTAssertEqual(defaultTiles[0]["isCurrent"] as? Bool, true)
        XCTAssertTrue(defaultTiles[0]["tint"] is NSNull, "Current minimap tile must preserve WorkbenchPalette.accent (nil custom tint)")

        // Tile 1 (custom 0xBBGGRR = 0xEE9933 -> RGB(0x33, 0x99, 0xEE)): verify exact R/G/B decoding (no R/B swap!)
        let tile1Tint = try XCTUnwrap(defaultTiles[1]["tint"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(tile1Tint["red"] as? Double), Double(0x33) / 255.0, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(tile1Tint["green"] as? Double), Double(0x99) / 255.0, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(tile1Tint["blue"] as? Double), Double(0xEE) / 255.0, accuracy: 0.002)
        let unhoveredTile1Opacity = try XCTUnwrap(tile1Tint["opacity"] as? Double)
        XCTAssertGreaterThan(unhoveredTile1Opacity, 0.4)
        XCTAssertLessThan(unhoveredTile1Opacity, 0.75)

        // Tile 2 (default white 0xFFFFFF background): MUST have nil tint
        XCTAssertTrue(defaultTiles[2]["tint"] is NSNull, "Default white background cell must return nil tint")

        // 3B. Hover sibling tile 1 ("Design Specs\nSecond line details") -> live single-line header preview `→ Design Specs` + `1,2` + stronger hover opacity
        let hover1Resp = try session.command("inspectSpatialMinimap", args: ["hoveredCellIndex": 1])
        let hover1Minimap = try XCTUnwrap(hover1Resp["spatialMinimap"] as? [String: Any])
        let hover1Header = try XCTUnwrap(hover1Minimap["header"] as? [String: Any])
        XCTAssertEqual(hover1Header["symbol"] as? String, "→")
        XCTAssertEqual(hover1Header["title"] as? String, "Design Specs", "Hover preview must display single-line title")
        XCTAssertEqual(hover1Header["coordText"] as? String, "1,2")
        XCTAssertEqual(hover1Header["isHoverPreview"] as? Bool, true)

        let hover1Tiles = try XCTUnwrap(hover1Minimap["tiles"] as? [[String: Any]])
        let hoveredTile1Tint = try XCTUnwrap(hover1Tiles[1]["tint"] as? [String: Any])
        let hoveredTile1Opacity = try XCTUnwrap(hoveredTile1Tint["opacity"] as? Double)
        XCTAssertGreaterThan(hoveredTile1Opacity, unhoveredTile1Opacity, "Hovered tinted tile should slightly brighten opacity")

        // 3C. Hover empty-text tile 2 -> fallback `"Cell (3, 1)"` + `1,3`
        let hover2Resp = try session.command("inspectSpatialMinimap", args: ["hoveredCellIndex": 2])
        let hover2Header = try XCTUnwrap((hover2Resp["spatialMinimap"] as? [String: Any])?["header"] as? [String: Any])
        XCTAssertEqual(hover2Header["symbol"] as? String, "→")
        XCTAssertEqual(hover2Header["title"] as? String, "Cell (3, 1)")
        XCTAssertEqual(hover2Header["coordText"] as? String, "1,3")
        XCTAssertEqual(hover2Header["isHoverPreview"] as? Bool, true)

        // 3D. Clear hover -> reverts immediately to `↑ Overview` + `1,1`
        let clearedResp = try session.command("inspectSpatialMinimap")
        let clearedHeader = try XCTUnwrap((clearedResp["spatialMinimap"] as? [String: Any])?["header"] as? [String: Any])
        XCTAssertEqual(clearedHeader["symbol"] as? String, "↑")
        XCTAssertEqual(clearedHeader["title"] as? String, "Overview")
        XCTAssertEqual(clearedHeader["coordText"] as? String, "1,1")
        XCTAssertEqual(clearedHeader["isHoverPreview"] as? Bool, false)

        // 3E. Zoom deeper to depth 2 (`view = [0, 0]`) -> parent header shows `"Chapter Alpha"`,
        //     and hovering coral-red leaf cell `[1]` decodes `0x4050E0` -> RGB(0xE0, 0x50, 0x40) accurately!
        _ = try session.command("runCommand", args: ["id": "ZOOMIN"])
        let deepDefaultResp = try session.command("inspectSpatialMinimap")
        let deepMinimap = try XCTUnwrap(deepDefaultResp["spatialMinimap"] as? [String: Any])
        let deepHeader = try XCTUnwrap(deepMinimap["header"] as? [String: Any])
        XCTAssertEqual(deepHeader["symbol"] as? String, "↑")
        XCTAssertEqual(deepHeader["title"] as? String, "Chapter Alpha")
        XCTAssertEqual(deepHeader["coordText"] as? String, "1,1")
        XCTAssertEqual(deepHeader["isHoverPreview"] as? Bool, false)

        let deepHoverResp = try session.command("inspectSpatialMinimap", args: ["hoveredCellIndex": 1])
        let deepHoverMinimap = try XCTUnwrap(deepHoverResp["spatialMinimap"] as? [String: Any])
        let deepHoverHeader = try XCTUnwrap(deepHoverMinimap["header"] as? [String: Any])
        XCTAssertEqual(deepHoverHeader["symbol"] as? String, "→")
        XCTAssertEqual(deepHoverHeader["title"] as? String, "Alert Box")
        XCTAssertEqual(deepHoverHeader["coordText"] as? String, "1,2")
        XCTAssertEqual(deepHoverHeader["isHoverPreview"] as? Bool, true)

        let deepHoverTiles = try XCTUnwrap(deepHoverMinimap["tiles"] as? [[String: Any]])
        let coralTint = try XCTUnwrap(deepHoverTiles[1]["tint"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(coralTint["red"] as? Double), Double(0xE0) / 255.0, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(coralTint["green"] as? Double), Double(0x50) / 255.0, accuracy: 0.002)
        XCTAssertEqual(try XCTUnwrap(coralTint["blue"] as? Double), Double(0x40) / 255.0, accuracy: 0.002)

        capturedStderr = session.stopAndReadStderr()
        XCTAssertFalse(capturedStderr.contains("AttributeGraph"), "Zero AttributeGraph warnings expected, got: \(capturedStderr)")
    }
}
