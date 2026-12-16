import AppKit
import Darwin
import Foundation
import XCTest
import TreeSheetsCore

/// Wave 32 regression suite verifying 1:1 parity against original C++ TreeSheets `v2.24.14`:
/// 1. Templates lifecycle (`A_OPENTEMPLATE` multi-file open, `A_ADDTEMPLATE` canonical symlink dedup,
///    `A_ADDCURTEMPLATE` unsaved guard vs `SAVETEMPLATE`, `A_DETTEMPLATE` canonical removal) &
///    `TSFrame::TemplateDir()` (`upstream/src/tsframe.h:1766-1804, 2475-2510`).
/// 2. `A_AGENTSERVER` localized start/stop statuses & menu checkmark, `A_DEFAULTMAXCOLWIDTH` full
///    `1...1000` range, and `A_CUSTKEY` localized `"Keybinding cancelled."` (`upstream/src/tsframe.h:1758-1763, 1806-1812`,
///    `upstream/src/document.h:2981-3006`).
/// 3. `A_EXPXML` exact C++ XML declaration + internal `<!DOCTYPE cell [...]>` DTD header with seamless
///    `XMLParser` & `TreeSheetsExchange.fromXML` round-trip (`upstream/src/document.h:2197-2206`).
/// 4. Cross-feature `AppMenus` `validateMenuItem` audit for `ADDCURTEMPLATE`, `DETTEMPLATE`,
///    `DETSCRIPT`, `AGENTSERVER` (both with active doc and zero open docs) and `DYNAMIC_TEMPLATES` rebuilds.
final class Wave32UpstreamCppParityTests: XCTestCase {

    // MARK: - Headless Agent Harness

    private final class RunningWorkbenchSession {
        let process: Process
        var socketPath: String
        var tokenPath: String
        var token: String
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
        throw XCTSkip("TreeSheetsApp executable not found in \(buildDir.path)")
    }

    private func launchHeadlessSession(
        userDataDir: URL,
        openFiles: [URL] = [],
        isolated: Bool = false
    ) throws -> RunningWorkbenchSession {
        let appURL = try builtAppBinaryURL()
        let endpointFile = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")

        let proc = Process()
        proc.executableURL = appURL
        var args: [String] = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointFile.path)"
        ]
        if isolated {
            args.insert("--isolated", at: 0)
        }
        for f in openFiles {
            args.append(f.path)
        }
        proc.arguments = args

        let stderrPipe = Pipe()
        proc.standardError = stderrPipe
        proc.standardOutput = Pipe()
        try proc.run()

        let deadline = Date().addingTimeInterval(15.0)
        var resolvedSockPath: String? = nil
        while Date() < deadline {
            if !proc.isRunning {
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                let errStr = String(decoding: errData, as: UTF8.self)
                XCTFail("TreeSheetsApp exited prematurely (\(proc.terminationStatus)): \(errStr)")
                break
            }
            if let s = try? String(contentsOf: endpointFile, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               FileManager.default.fileExists(atPath: s),
               FileManager.default.fileExists(atPath: s + ".token") {
                resolvedSockPath = s
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        let sockPath = try XCTUnwrap(resolvedSockPath, "Agent socket did not appear within timeout")
        let tokPath = sockPath + ".token"
        let tok = try String(contentsOfFile: tokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let session = RunningWorkbenchSession(process: proc, socketPath: sockPath, tokenPath: tokPath, token: tok)
        _ = try session.request(cmd: "ping")
        return session
    }

    private func makeSheetFile(at url: URL, title: String, childText: String? = nil) throws {
        var sheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 80)
        sheet.root.grid!.cells[0].text = title
        sheet.root.grid!.cells[1].text = childText ?? "\(title)-Detail"
        let bytes = try TreeSheetsCTS.writeCTS(sheet)
        try bytes.write(to: url)
    }

    private func findMenuItem(in menus: [[String: Any]], id targetID: String) -> [String: Any]? {
        for entry in menus {
            if (entry["id"] as? String) == targetID {
                return entry
            }
            if let children = entry["items"] as? [[String: Any]],
               let found = findMenuItem(in: children, id: targetID) {
                return found
            }
        }
        return nil
    }

    private func findSubmenu(in menus: [[String: Any]], title targetTitle: String) -> [[String: Any]]? {
        for entry in menus {
            if (entry["title"] as? String) == targetTitle, let children = entry["items"] as? [[String: Any]] {
                return children
            }
            if let children = entry["items"] as? [[String: Any]],
               let found = findSubmenu(in: children, title: targetTitle) {
                return found
            }
        }
        return nil
    }

    // MARK: - 1. `A_EXPXML` Exact C++ `<!DOCTYPE cell [...]>` DTD Header & Round-Trip

    func testExpXMLExactCppDTDHeaderAndRoundTrip() throws {
        let expectedHeader =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
            + "<!DOCTYPE cell [\n"
            + "<!ELEMENT cell (grid)>\n"
            + "<!ELEMENT grid (row*)>\n"
            + "<!ELEMENT row (cell*)>\n"
            + "]>\n"
        XCTAssertEqual(TreeSheetsExchange.xmlDocumentHeader, expectedHeader)

        var sheet = Sheet.makeEmpty(cols: 2, rows: 1, defaultWidth: 80)
        sheet.root.grid!.cells[0].text = "  Alpha & <Beta>  "
        sheet.root.grid!.cells[0].color = 0x112233
        sheet.root.grid!.cells[0].background = 0xffeecc
        sheet.root.grid!.cells[1].text = "RichStyled"
        sheet.root.grid!.cells[1].runs = [TextRun(start: 0, length: 4, style: 1, color: 0x0088ff)]
        var sub = try Grid(cols: 1, rows: 1, defaultWidth: 60)
        sub.cells[0].text = "NestedChild"
        sheet.root.grid!.cells[1].grid = sub

        // Without header (`includeHeader == false`): starts directly with `<cell`
        let fragmentXML = TreeSheetsExchange.xml(sheet.root, includeHeader: false)
        XCTAssertTrue(fragmentXML.hasPrefix("<cell"))
        XCTAssertFalse(fragmentXML.contains("<!DOCTYPE"))

        // With header (`includeHeader == true`, used by `A_EXPXML`): exact C++ header + DTD
        let fullXML = TreeSheetsExchange.xml(sheet.root, includeHeader: true)
        XCTAssertTrue(fullXML.hasPrefix(expectedHeader + "<cell"))
        XCTAssertTrue(fullXML.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"))

        // macOS `Foundation.XMLParser` parses the internal DTD without any parse error
        let parser = XMLParser(data: Data(fullXML.utf8))
        parser.shouldResolveExternalEntities = false
        XCTAssertTrue(parser.parse(), "Foundation.XMLParser failed on C++ DTD XML: \(String(describing: parser.parserError))")
        XCTAssertNil(parser.parserError)

        // Seamless round-trip through `TreeSheetsExchange.fromXML`
        let reparsed = try TreeSheetsExchange.fromXML(fullXML)
        XCTAssertEqual(reparsed.root.grid?.cells[0].text, "  Alpha & <Beta>  ")
        XCTAssertEqual(reparsed.root.grid?.cells[0].color, 0x112233)
        XCTAssertEqual(reparsed.root.grid?.cells[0].background, 0xffeecc)
        XCTAssertEqual(reparsed.root.grid?.cells[1].text, "RichStyled")
        XCTAssertEqual(reparsed.root.grid?.cells[1].runs, [TextRun(start: 0, length: 4, style: 1, color: 0x0088ff)])
        XCTAssertEqual(reparsed.root.grid?.cells[1].grid?.cells[0].text, "NestedChild")
    }

    // MARK: - 2. Templates Lifecycle, Canonical Symlink Dedup, `TemplateDir()`, `ADDCURTEMPLATE` vs `SAVETEMPLATE`, & Multi-Open E2E

    func testTemplatesLifecycleCanonicalDedupTemplateDirAndMultiOpenE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave32-templates-\(UUID().uuidString)")
        let userDataDir = tempDir.appendingPathComponent("profile")
        let docsDir = tempDir.appendingPathComponent("docs")
        let tplDirA = tempDir.appendingPathComponent("templates-A")
        let tplDirB = tempDir.appendingPathComponent("templates-B")
        let aliasDir = tempDir.appendingPathComponent("aliases")
        try fm.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: tplDirA, withIntermediateDirectories: true)
        try fm.createDirectory(at: tplDirB, withIntermediateDirectories: true)
        try fm.createDirectory(at: aliasDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let savedDocURL = docsDir.appendingPathComponent("SavedSheet.cts")
        let tplAURL = tplDirA.appendingPathComponent("AlphaTemplate.cts")
        let tplBURL = tplDirB.appendingPathComponent("BetaTemplate.cts")
        try makeSheetFile(at: savedDocURL, title: "SavedDocTitle")
        try makeSheetFile(at: tplAURL, title: "AlphaBody")
        try makeSheetFile(at: tplBURL, title: "BetaBody")

        let canonicalSavedDocPath = savedDocURL.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalTplAPath = tplAURL.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalTplBPath = tplBURL.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalDocsDirPath = docsDir.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalTplDirAPath = tplDirA.standardizedFileURL.resolvingSymlinksInPath().path
        let canonicalTplDirBPath = tplDirB.standardizedFileURL.resolvingSymlinksInPath().path

        // Create symlink aliases pointing to AlphaTemplate.cts and BetaTemplate.cts
        let tplASymlinkURL = aliasDir.appendingPathComponent("AlphaLink.cts")
        let tplBSymlinkURL = aliasDir.appendingPathComponent("BetaLink.cts")
        try fm.createSymbolicLink(at: tplASymlinkURL, withDestinationURL: tplAURL)
        try fm.createSymbolicLink(at: tplBSymlinkURL, withDestinationURL: tplBURL)

        let session = try launchHeadlessSession(userDataDir: userDataDir)
        defer { session.stop() }

        // 2A. Untitled document: `ADDCURTEMPLATE` must emit localized "Please save the document first."
        //     without adding anything to `settings.templates` (`upstream/src/tsframe.h:1787-1792`).
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let untitledAddEn = try session.command("ADDCURTEMPLATE")
        XCTAssertEqual(untitledAddEn["statusMessage"] as? String, "Please save the document first.")
        XCTAssertEqual(untitledAddEn["templates"] as? [String], [])

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        let untitledAddCN = try session.command("ADDCURTEMPLATE")
        XCTAssertEqual(untitledAddCN["statusMessage"] as? String, "请先保存文档。")
        XCTAssertEqual(untitledAddCN["templates"] as? [String], [])

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        let untitledAddTW = try session.command("ADDCURTEMPLATE")
        XCTAssertEqual(untitledAddTW["statusMessage"] as? String, "請先儲存文件。")
        XCTAssertEqual(untitledAddTW["templates"] as? [String], [])
        _ = try session.command("setLanguage", args: ["lang": "en"])

        // 2B. `SAVETEMPLATE` still works cleanly on an untitled document (saves into templatesDirectoryURL)
        let savedUntitledTpl = try session.command("SAVETEMPLATE")
        let untitledSavedTemplates = try XCTUnwrap(savedUntitledTpl["templates"] as? [String])
        XCTAssertEqual(untitledSavedTemplates.count, 1, "SAVETEMPLATE must still save untitled sheets cleanly")
        _ = try session.command("removeTemplate", args: ["path": untitledSavedTemplates[0]])

        // 2C. Open a saved document -> `openPanelInitialDirectory` becomes `docsDir`,
        //     and with no templates yet, `templatePickerInitialDirectory` falls back to `openPanelInitialDirectory`.
        let openedSaved = try session.command("openFile", args: ["path": savedDocURL.path])
        XCTAssertEqual(openedSaved["templatePickerInitialDirectory"] as? String, canonicalDocsDirPath)

        // 2D. `ADDCURTEMPLATE` on saved document adds canonical path & rebuilds `Templates` submenu cleanly
        let afterAddCur = try session.command("ADDCURTEMPLATE")
        XCTAssertEqual(afterAddCur["templates"] as? [String], [canonicalSavedDocPath])
        let afterAddCurAgain = try session.command("ADDCURTEMPLATE")
        XCTAssertEqual(afterAddCurAgain["templates"] as? [String], [canonicalSavedDocPath], "ADDCURTEMPLATE must deduplicate repeated calls")

        // 2E. `ADDTEMPLATE` (`addTemplates`) with real paths + symlink aliases deduplicates canonically,
        //     and `templatePickerInitialDirectory` resolves to the most recently added template's directory (`TemplateDir()`).
        let afterAddBatch = try session.command("addTemplates", args: [
            "paths": [tplAURL.path, tplASymlinkURL.path, tplBSymlinkURL.path, tplBURL.path]
        ])
        XCTAssertEqual(afterAddBatch["addedCount"] as? Int, 2, "Symlink duplicates must collapse to 2 unique templates")
        XCTAssertEqual(
            afterAddBatch["templates"] as? [String],
            [canonicalSavedDocPath, canonicalTplAPath, canonicalTplBPath]
        )
        XCTAssertEqual(
            afterAddBatch["templatePickerInitialDirectory"] as? String,
            canonicalTplDirBPath,
            "TemplateDir() must return the directory of the most recently added template"
        )

        // Verify `File -> Templates` submenu contains all 3 added template entries
        let menusAfterAdd = try XCTUnwrap((try session.command("getMenus"))["menus"] as? [[String: Any]])
        let tplSubAfterAdd = try XCTUnwrap(findSubmenu(in: menusAfterAdd, title: "Templates"))
        let tplCmdIDsAfterAdd = tplSubAfterAdd.compactMap { $0["id"] as? String }
        XCTAssertTrue(tplCmdIDsAfterAdd.contains("template:\(canonicalSavedDocPath)"))
        XCTAssertTrue(tplCmdIDsAfterAdd.contains("template:\(canonicalTplAPath)"))
        XCTAssertTrue(tplCmdIDsAfterAdd.contains("template:\(canonicalTplBPath)"))

        // 2F. `DETTEMPLATE` (`removeTemplate`) via symlink alias removes the canonical entry and updates `TemplateDir()`
        let afterRemoveViaSymlink = try session.command("removeTemplate", args: ["path": tplBSymlinkURL.path])
        XCTAssertEqual(
            afterRemoveViaSymlink["templates"] as? [String],
            [canonicalSavedDocPath, canonicalTplAPath],
            "Removing a template via symlink alias must remove the canonical path"
        )
        XCTAssertEqual(
            afterRemoveViaSymlink["templatePickerInitialDirectory"] as? String,
            canonicalTplDirAPath,
            "TemplateDir() must move back to the previous template directory once the latest is removed"
        )

        let menusAfterRemove = try XCTUnwrap((try session.command("getMenus"))["menus"] as? [[String: Any]])
        let tplSubAfterRemove = try XCTUnwrap(findSubmenu(in: menusAfterRemove, title: "Templates"))
        let tplCmdIDsAfterRemove = tplSubAfterRemove.compactMap { $0["id"] as? String }
        XCTAssertFalse(tplCmdIDsAfterRemove.contains("template:\(canonicalTplBPath)"))
        XCTAssertTrue(tplCmdIDsAfterRemove.contains("template:\(canonicalTplAPath)"))

        // 2G. `OPENTEMPLATE` multi-selection (`openTemplates`): opens EVERY selected `.cts` as an untitled copy!
        let beforeMultiOpenCount = (try session.command("getState"))["openCount"] as? Int ?? 0
        let afterMultiOpen = try session.command("openTemplates", args: [
            "paths": [tplAURL.path, tplBURL.path]
        ])
        XCTAssertEqual(afterMultiOpen["openedTemplateCount"] as? Int, 2)
        XCTAssertEqual(afterMultiOpen["openCount"] as? Int, beforeMultiOpenCount + 2)
        XCTAssertEqual(afterMultiOpen["filePath"] as? String, "", "Second opened template must be untitled")
        let activeTplCell = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(activeTplCell["cellText"] as? String, "BetaBody")

        // Switch to previous tab -> must be the first opened template copy ("AlphaBody") and also untitled!
        let prevTabState = try session.command("PREVFILE")
        XCTAssertEqual(prevTabState["filePath"] as? String, "", "First opened template must also be untitled")
        let firstTplCell = try session.command("getState", args: ["path": "0"])
        XCTAssertEqual(firstTplCell["cellText"] as? String, "AlphaBody")
    }

    // MARK: - 3. `AGENTSERVER` Statuses & Checkmark, `DEFAULTMAXCOLWIDTH` `1...1000`, `CUSTKEY` Cancel, `EXPXML` E2E & Menu Audit

    func testAgentServerColWidthCustKeyCancelAndMenuValidationAuditE2E() throws {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory.appendingPathComponent("ts-wave32-audit-\(UUID().uuidString)")
        let userDataDir = tempDir.appendingPathComponent("profile")
        try fm.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempDir) }

        let sampleScriptURL = tempDir.appendingPathComponent("hello.lobster")
        try "ts_set_text(\"hi\")\n".write(to: sampleScriptURL, atomically: true, encoding: .utf8)
        let sampleTplURL = tempDir.appendingPathComponent("SampleTpl.cts")
        try makeSheetFile(at: sampleTplURL, title: "XMLRootText", childText: "XMLSecondCell")

        let session = try launchHeadlessSession(userDataDir: userDataDir, openFiles: [sampleTplURL])
        defer { session.stop() }

        // 3A. `DEFAULTMAXCOLWIDTH` full `1...1000` range (`upstream/src/tsframe.h:1806-1812`)
        let w1 = try session.command("setDefaultColumnWidth", args: ["width": 1])
        XCTAssertEqual(w1["defaultColumnWidth"] as? Int, 1, "Minimum defaultColumnWidth must allow 1 (not 5)")
        let w3 = try session.command("setDefaultColumnWidth", args: ["width": 3])
        XCTAssertEqual(w3["defaultColumnWidth"] as? Int, 3)
        let wZero = try session.command("setDefaultColumnWidth", args: ["width": 0])
        XCTAssertEqual(wZero["defaultColumnWidth"] as? Int, 1, "Values < 1 must clamp to 1")
        let w1000 = try session.command("setDefaultColumnWidth", args: ["width": 1000])
        XCTAssertEqual(w1000["defaultColumnWidth"] as? Int, 1000)
        let wTooLarge = try session.command("setDefaultColumnWidth", args: ["width": 2500])
        XCTAssertEqual(wTooLarge["defaultColumnWidth"] as? Int, 1000, "Values > 1000 must clamp to 1000")
        let wPersist = try session.command("setDefaultColumnWidth", args: ["width": 2])
        XCTAssertEqual(wPersist["defaultColumnWidth"] as? Int, 2)

        // 3B. `CUSTKEY` cancel localized status (`upstream/src/document.h:3005`)
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let custOpen = try session.command("CUSTKEY")
        let custDlg = try XCTUnwrap(custOpen["activeDialog"] as? [String: Any])
        XCTAssertEqual(custDlg["kind"] as? String, "customizeShortcuts")
        let custCancelEn = try session.command("cancelCustomizeShortcuts")
        XCTAssertTrue(custCancelEn["activeDialog"] is NSNull)
        XCTAssertEqual(custCancelEn["statusMessage"] as? String, "Keybinding cancelled.")

        _ = try session.command("setLanguage", args: ["lang": "zh_CN"])
        _ = try session.command("CUSTKEY")
        let custCancelCN = try session.command("cancelCustomizeShortcuts")
        XCTAssertEqual(custCancelCN["statusMessage"] as? String, "已取消快捷键设置。")

        _ = try session.command("setLanguage", args: ["lang": "zh_TW"])
        _ = try session.command("CUSTKEY")
        let custCancelTW = try session.command("cancelCustomizeShortcuts")
        XCTAssertEqual(custCancelTW["statusMessage"] as? String, "已取消快捷鍵設定。")

        // 3C. `EXPXML` E2E file export carries exact C++ DTD header and round-trips via `IMPXML`
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let exportedXMLURL = tempDir.appendingPathComponent("wave32_export.xml")
        _ = try session.command("exportFile", args: ["format": "EXPXML", "path": exportedXMLURL.path])
        let exportedXMLText = try String(contentsOf: exportedXMLURL, encoding: .utf8)
        XCTAssertTrue(
            exportedXMLText.hasPrefix(TreeSheetsExchange.xmlDocumentHeader + "<cell"),
            "EXPXML file must begin with exact C++ v2.24.14 XML declaration + <!DOCTYPE cell [...]>"
        )
        _ = try session.command("importFile", args: ["path": exportedXMLURL.path, "commandID": "IMPXML"])
        let importedCell0 = try session.command("inspect", args: ["path": [0]])
        XCTAssertEqual(importedCell0["cellText"] as? String, "XMLRootText")
        _ = try session.command("closeTab") // close imported XML tab -> back to SampleTpl.cts

        // 3D. `AGENTSERVER` localized start/stop statuses & live menu checkmark (`upstream/src/tsframe.h:1758-1763`)
        let langExpectations: [(lang: String, closedStatus: String, openPrefix: String)] = [
            ("en", "Agent socket closed", "Agent socket: "),
            ("zh_CN", "Agent 套接字已关闭", "Agent 套接字："),
            ("zh_TW", "Agent 通訊端已關閉", "Agent 通訊端：")
        ]
        for (lang, expectedClosed, expectedOpenPrefix) in langExpectations {
            _ = try session.command("setLanguage", args: ["lang": lang])
            let toggleReply = try session.command("testAgentServerToggleCycle")
            let audit = try XCTUnwrap(toggleReply["agentToggleAudit"] as? [String: Any])
            XCTAssertEqual(audit["beforeRunning"] as? Bool, true)
            XCTAssertEqual(audit["beforeChecked"] as? Bool, true, "AGENTSERVER menu checkmark must be ON while running (\(lang))")
            XCTAssertEqual(audit["afterStopRunning"] as? Bool, false)
            XCTAssertEqual(audit["afterStopChecked"] as? Bool, false, "AGENTSERVER menu checkmark must be OFF after stop (\(lang))")
            XCTAssertEqual(audit["afterStopStatus"] as? String, expectedClosed)
            XCTAssertEqual(audit["afterStartRunning"] as? Bool, true)
            XCTAssertEqual(audit["afterStartChecked"] as? Bool, true, "AGENTSERVER menu checkmark must be ON after restart (\(lang))")
            let restartedSock = try XCTUnwrap(audit["socketPath"] as? String)
            XCTAssertFalse(restartedSock.isEmpty)
            XCTAssertEqual(audit["afterStartStatus"] as? String, "\(expectedOpenPrefix)\(restartedSock)")

            // Rebind our harness to the freshly started socket & token and verify it is live!
            session.socketPath = restartedSock
            session.tokenPath = try XCTUnwrap(audit["tokenPath"] as? String)
            session.token = try String(contentsOfFile: session.tokenPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try session.request(cmd: "ping")
        }

        // 3E. Cross-feature `AppMenus` `validateMenuItem` audit WITH active document AND WITH zero open documents!
        _ = try session.command("setLanguage", args: ["lang": "en"])
        let menusDocEmptyLists = try XCTUnwrap((try session.command("getMenus"))["menus"] as? [[String: Any]])
        XCTAssertEqual(findMenuItem(in: menusDocEmptyLists, id: "ADDCURTEMPLATE")?["enabled"] as? Bool, true)
        XCTAssertEqual(findMenuItem(in: menusDocEmptyLists, id: "DETTEMPLATE")?["enabled"] as? Bool, false)
        XCTAssertEqual(findMenuItem(in: menusDocEmptyLists, id: "DETSCRIPT")?["enabled"] as? Bool, false)
        XCTAssertEqual(findMenuItem(in: menusDocEmptyLists, id: "AGENTSERVER")?["enabled"] as? Bool, true)
        XCTAssertEqual(findMenuItem(in: menusDocEmptyLists, id: "AGENTSERVER")?["checked"] as? Bool, true)

        // Close all tabs -> verify zero-document `validateMenuItem` disables `ADDCURTEMPLATE`, `DETTEMPLATE`, `DETSCRIPT`
        // while keeping `AGENTSERVER` enabled & checked!
        let closedState = try session.command("closeTab", args: ["allowFallback": false])
        XCTAssertEqual(closedState["openCount"] as? Int, 0)
        let menusNoDocEmptyLists = try XCTUnwrap((try session.command("getMenus"))["menus"] as? [[String: Any]])
        XCTAssertEqual(findMenuItem(in: menusNoDocEmptyLists, id: "ADDCURTEMPLATE")?["enabled"] as? Bool, false, "ADDCURTEMPLATE must be disabled with no active document")
        XCTAssertEqual(findMenuItem(in: menusNoDocEmptyLists, id: "DETTEMPLATE")?["enabled"] as? Bool, false, "DETTEMPLATE must be disabled with 0 templates even when no document is open")
        XCTAssertEqual(findMenuItem(in: menusNoDocEmptyLists, id: "DETSCRIPT")?["enabled"] as? Bool, false, "DETSCRIPT must be disabled with 0 scripts even when no document is open")
        XCTAssertEqual(findMenuItem(in: menusNoDocEmptyLists, id: "AGENTSERVER")?["enabled"] as? Bool, true)
        XCTAssertEqual(findMenuItem(in: menusNoDocEmptyLists, id: "AGENTSERVER")?["checked"] as? Bool, true)

        // Add a template & a user script while 0 documents are open -> `DETTEMPLATE` & `DETSCRIPT` immediately enable!
        _ = try session.command("addTemplates", args: ["path": sampleTplURL.path])
        _ = try session.command("addScript", args: ["path": sampleScriptURL.path])
        let menusNoDocPopulated = try XCTUnwrap((try session.command("getMenus"))["menus"] as? [[String: Any]])
        XCTAssertEqual(findMenuItem(in: menusNoDocPopulated, id: "ADDCURTEMPLATE")?["enabled"] as? Bool, false)
        XCTAssertEqual(findMenuItem(in: menusNoDocPopulated, id: "DETTEMPLATE")?["enabled"] as? Bool, true)
        XCTAssertEqual(findMenuItem(in: menusNoDocPopulated, id: "DETSCRIPT")?["enabled"] as? Bool, true)

        // Restart session using the same `userDataDir` and confirm `defaultColumnWidth == 2` persisted via `preferences.json`!
        session.stop()
        let reloadedSession = try launchHeadlessSession(userDataDir: userDataDir)
        defer { reloadedSession.stop() }
        let reloadedState = try reloadedSession.command("getState")
        XCTAssertEqual(
            reloadedState["defaultColumnWidth"] as? Int,
            2,
            "Persisted defaultColumnWidth=2 in preferences.json must reload without clamping up to 5"
        )
    }
}
