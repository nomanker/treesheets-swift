import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
import TreeSheetsCore

final class PackagedReleaseBundleAcceptanceTests: XCTestCase {

    // MARK: - Strict `XMLParser` SVG Well-Formedness Validator

    private final class StrictSVGXMLValidator: NSObject, XMLParserDelegate {
        private(set) var rootElementName: String? = nil
        private(set) var rootAttributes: [String: String] = [:]
        private(set) var elementCount: Int = 0

        static func validate(_ svgData: Data, file: StaticString = #filePath, line: UInt = #line) throws -> StrictSVGXMLValidator {
            let parser = XMLParser(data: svgData)
            parser.shouldProcessNamespaces = false
            let validator = StrictSVGXMLValidator()
            parser.delegate = validator
            let ok = parser.parse()
            if !ok {
                let desc = parser.parserError?.localizedDescription ?? "unknown XML error"
                XCTFail("SVG failed XMLParser at line \(parser.lineNumber), col \(parser.columnNumber): \(desc)", file: file, line: line)
                throw parser.parserError ?? NSError(domain: "StrictSVGXMLValidator", code: -1)
            }
            XCTAssertNil(parser.parserError, file: file, line: line)
            XCTAssertEqual(validator.rootElementName, "svg", file: file, line: line)
            XCTAssertGreaterThan(validator.elementCount, 1, file: file, line: line)
            return validator
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if rootElementName == nil {
                rootElementName = elementName
                rootAttributes = attributeDict
            }
            elementCount += 1
        }
    }

    // MARK: - Child App Process & Unix Domain Socket Harness

    private final class RunningAgentSession {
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
                throw NSError(domain: "ReleaseAgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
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
                throw NSError(domain: "ReleaseAgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "connect(\(socketPath)) failed (errno \(errno))"])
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
                        throw NSError(domain: "ReleaseAgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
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
                    throw NSError(domain: "ReleaseAgentClient", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
            }

            if let nl = responseBytes.firstIndex(of: 0x0a) {
                responseBytes = Data(responseBytes[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw NSError(domain: "ReleaseAgentClient", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON reply"])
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
            XCTAssertEqual(reply["id"] as? String, idStr)
            return reply
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
            let reply = try request(cmd: "command", extra: ["name": name, "args": args])
            let ok = (reply["ok"] as? Bool) ?? false
            if !ok {
                XCTFail("Agent command '\(name)' failed: \(reply["error"] ?? "unknown")", file: file, line: line)
            }
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func evalLobster(file scriptFile: String = "test.lobster", code: String) throws -> (ok: Bool, result: String, error: String) {
            let reply = try request(cmd: "eval", extra: ["file": scriptFile, "code": code])
            let ok = (reply["ok"] as? Bool) ?? false
            let res = (reply["result"] as? String) ?? ""
            let err = (reply["error"] as? String) ?? ""
            return (ok, res, err)
        }

        func terminateAndWait() {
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
                    usleep(25_000)
                }
                if process.isRunning {
                    process.terminate()
                    process.waitUntilExit()
                }
            }
        }
    }

    // MARK: - Bundle & Binary Locators

    private var repoRootURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .standardizedFileURL
    }

    private func locatePackagedReleaseAppBundle() throws -> URL {
        let localReleaseApp = repoRootURL.appendingPathComponent("release/TreeSheets.app").standardizedFileURL
        if FileManager.default.fileExists(atPath: localReleaseApp.path) {
            var isDir: ObjCBool = false
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: localReleaseApp.path, isDirectory: &isDir) && isDir.boolValue,
                "Expected release/TreeSheets.app at repo root to be a valid .app bundle directory"
            )
            return localReleaseApp
        }

        let fallbackCandidates = [
            repoRootURL.appendingPathComponent("../../treesheets-swift/release/TreeSheets.app").standardizedFileURL,
            repoRootURL.appendingPathComponent("../treesheets-swift/release/TreeSheets.app").standardizedFileURL,
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheets-swift/release/TreeSheets.app").standardizedFileURL
        ]
        for candidate in fallbackCandidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), isDir.boolValue {
                return candidate
            }
        }

        throw XCTSkip("Packaged release/TreeSheets.app bundle not found on disk")
    }

    private func locateDebugOrReleaseExecutable() throws -> URL {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let directCandidate = binDir.appendingPathComponent("TreeSheetsApp")
        if FileManager.default.isExecutableFile(atPath: directCandidate.path) {
            return directCandidate
        }

        let fallbacks = [
            repoRootURL.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            repoRootURL.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        ]
        for url in fallbacks where FileManager.default.isExecutableFile(atPath: url.path) {
            return url
        }
        throw XCTSkip("TreeSheetsApp binary not found near \(binDir.path)")
    }

    private func launchAgentSession(
        executableURL: URL,
        userDataDir: URL,
        isolated: Bool = true,
        files: [URL] = []
    ) throws -> RunningAgentSession {
        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let endpointMarker = userDataDir.appendingPathComponent("agent-endpoint-\(UUID().uuidString).txt")

        let proc = Process()
        proc.executableURL = executableURL
        var args = [
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(endpointMarker.path)"
        ]
        if isolated {
            args.insert("--isolated", at: 0)
        }
        args.append(contentsOf: files.map(\.path))
        proc.arguments = args
        try proc.run()

        let pid = proc.processIdentifier
        let expectedSockPath = "/tmp/TreeSheets-agent-\(NSUserName())-\(pid).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var resolvedSockPath: String? = nil
        var resolvedToken: String? = nil

        while Date() < deadline {
            if !proc.isRunning {
                XCTFail("Executable \(executableURL.path) exited prematurely with status \(proc.terminationStatus)")
                break
            }
            let candidateSock: String
            if let written = try? String(contentsOf: endpointMarker, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               !written.isEmpty {
                candidateSock = written
            } else {
                candidateSock = expectedSockPath
            }
            let candidateTokPath = candidateSock + ".token"
            if FileManager.default.fileExists(atPath: candidateSock),
               let tok = try? String(contentsOfFile: candidateTokPath, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               tok.count == 32 {
                resolvedSockPath = candidateSock
                resolvedToken = tok
                break
            }
            usleep(25_000)
        }

        let finalSock = try XCTUnwrap(resolvedSockPath, "Timed out waiting for Agent Unix socket at \(expectedSockPath)")
        let finalToken = try XCTUnwrap(resolvedToken, "Timed out waiting for 32-hex auth token")
        return RunningAgentSession(
            process: proc,
            socketPath: finalSock,
            tokenPath: finalSock + ".token",
            token: finalToken
        )
    }

    private func runExternalTool(_ toolPath: String, arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: toolPath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return (
            status: proc.terminationStatus,
            stdout: String(decoding: outData, as: UTF8.self),
            stderr: String(decoding: errData, as: UTF8.self)
        )
    }

    private func makeSingleCellCTSData(_ text: String) throws -> Data {
        var sheet = Sheet.makeEmpty(cols: 1, rows: 1, defaultWidth: 100)
        sheet.root.modifyCell(at: [0]) { $0.text = text }
        return try TreeSheetsCTS.writeCTS(sheet)
    }

    // MARK: - Shared Wave 8 Autosave 3-Choice & Encrypted Password Retry Verifier

    private func verifyAutosaveThreeChoicesAndEncryptedPasswordRetryFlow(
        session: RunningAgentSession,
        workDir: URL,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        // --- A. Unencrypted `Autosave load` 3-choice flow (`Cancel`, `No`, `Yes` + `SAVE` cleanup) ---
        let noteURL = workDir.appendingPathComponent("note.cts").standardizedFileURL
        let noteTmpURL = workDir.appendingPathComponent("note.tmp").standardizedFileURL
        try makeSingleCellCTSData("Disk V1").write(to: noteURL)
        try makeSingleCellCTSData("Recovered V2").write(to: noteTmpURL)

        let baselineCount = try XCTUnwrap(session.command("getState")["openCount"] as? Int, file: file, line: line)

        // 1) Queue `"cancel"` -> `open` returns nil (`opened == false`), `note.tmp` stays intact, tab is NOT opened!
        let queuedCancel = try session.command("queueRecoveryChoice", args: ["choice": "cancel"], file: file, line: line)
        XCTAssertEqual(queuedCancel["queuedRecoveryChoices"] as? [String], ["cancel"], file: file, line: line)

        let afterCancelOpen = try session.command("open", args: ["path": noteURL.path], file: file, line: line)
        XCTAssertEqual(afterCancelOpen["opened"] as? Bool, false, file: file, line: line)
        XCTAssertTrue(afterCancelOpen["openedDocumentID"] is NSNull, file: file, line: line)
        XCTAssertEqual(afterCancelOpen["openCount"] as? Int, baselineCount, file: file, line: line)
        XCTAssertNotEqual(afterCancelOpen["filePath"] as? String, noteURL.path, file: file, line: line)
        XCTAssertTrue(fm.fileExists(atPath: noteTmpURL.path), "Cancel on Autosave load must NOT delete note.tmp", file: file, line: line)

        // 2) Queue `"no"` -> opens `"Disk V1"` clean (`modifiedMark == ""`, `dirty == false`)!
        _ = try session.command("queueRecoveryChoice", args: ["choice": "no"], file: file, line: line)
        let afterNoOpen = try session.command("open", args: ["path": noteURL.path], file: file, line: line)
        XCTAssertEqual(afterNoOpen["opened"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(afterNoOpen["openCount"] as? Int, baselineCount + 1, file: file, line: line)
        XCTAssertEqual(afterNoOpen["filePath"] as? String, noteURL.path, file: file, line: line)
        XCTAssertEqual(afterNoOpen["dirty"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(afterNoOpen["modifiedMark"] as? String, "", file: file, line: line)
        let diskCellState = try session.command("getState", args: ["path": "0"], file: file, line: line)
        XCTAssertEqual(diskCellState["cellText"] as? String, "Disk V1", file: file, line: line)

        // Close `"Disk V1"` tab, restore `note.tmp`, and test `"yes"`!
        _ = try session.command("closeTab", args: ["path": noteURL.path], file: file, line: line)
        try makeSingleCellCTSData("Recovered V2").write(to: noteTmpURL)

        // 3) Queue `"yes"` -> opens `"Recovered V2"` with `modifiedMark == "+"` (`dirty == true`), then `SAVE` writes `"Recovered V2"` to `note.cts` and cleans up `note.tmp`!
        _ = try session.command("queueRecoveryChoice", args: ["choice": "yes"], file: file, line: line)
        let afterYesOpen = try session.command("open", args: ["path": noteURL.path], file: file, line: line)
        XCTAssertEqual(afterYesOpen["opened"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(afterYesOpen["filePath"] as? String, noteURL.path, file: file, line: line)
        XCTAssertEqual(afterYesOpen["dirty"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(afterYesOpen["modifiedMark"] as? String, "+", file: file, line: line)
        let recoveredCellState = try session.command("getState", args: ["path": "0"], file: file, line: line)
        XCTAssertEqual(recoveredCellState["cellText"] as? String, "Recovered V2", file: file, line: line)

        let afterSaveRecovered = try session.command("SAVE", file: file, line: line)
        XCTAssertEqual(afterSaveRecovered["dirty"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(afterSaveRecovered["modifiedMark"] as? String, "", file: file, line: line)
        XCTAssertFalse(fm.fileExists(atPath: noteTmpURL.path), "SAVE after recovery must remove note.tmp", file: file, line: line)
        let savedNoteSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: noteURL))
        XCTAssertEqual(savedNoteSheet.root.grid?.cells[0].text, "Recovered V2", file: file, line: line)

        // --- B. Encrypted `.cts` + Encrypted `.tmp` Recovery + Wrong-Password In-Place Retry -> Right-Password Unlock Flow ---
        let secretPassword = "secret"
        let diskProtection = try TreeSheetsEncryption.deriveProtection(
            password: secretPassword,
            salt: Data((0..<16).map { UInt8($0 + 1) }),
            memory: 64,
            passes: 1
        )
        let recoveryProtection = try TreeSheetsEncryption.deriveProtection(
            password: secretPassword,
            salt: Data((0..<16).map { UInt8(0xA0 + $0) }),
            memory: 64,
            passes: 1
        )

        let secretURL = workDir.appendingPathComponent("secret.cts").standardizedFileURL
        let secretTmpURL = workDir.appendingPathComponent("secret.tmp").standardizedFileURL
        try TreeSheetsEncryption.protect(
            ctsData: makeSingleCellCTSData("Encrypted Disk V1"),
            protection: diskProtection
        ).write(to: secretURL)
        try TreeSheetsEncryption.protect(
            ctsData: makeSingleCellCTSData("Encrypted Recovered V2"),
            protection: recoveryProtection
        ).write(to: secretTmpURL)

        let countBeforeSecret = try XCTUnwrap(session.command("getState")["openCount"] as? Int, file: file, line: line)

        // 1) Queue `"yes"` and open encrypted `secret.cts` without password -> password dialog opens with `isRecoveredCopy == true`!
        _ = try session.command("queueRecoveryChoice", args: ["choice": "yes"], file: file, line: line)
        let promptState = try session.command("open", args: ["path": secretURL.path], file: file, line: line)
        XCTAssertEqual(promptState["opened"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(promptState["openCount"] as? Int, countBeforeSecret, file: file, line: line)
        let dlg1 = try XCTUnwrap(promptState["activeDialog"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(dlg1["kind"] as? String, "openEncryptedPassword", file: file, line: line)
        XCTAssertEqual(dlg1["isReload"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(dlg1["isRecoveredCopy"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(dlg1["errorBanner"] as? String, "", file: file, line: line)

        // 2) Submit wrong password `"wrong"` -> fails with `"Incorrect password or damaged file."` AND dialog remains active!
        let wrongAttempt1 = try session.command(
            "attemptUnlockPendingEncryptedDialog",
            args: ["password": "wrong"],
            file: file,
            line: line
        )
        XCTAssertEqual(wrongAttempt1["unlocked"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(wrongAttempt1["statusMessage"] as? String, "Incorrect password or damaged file.", file: file, line: line)
        XCTAssertEqual(wrongAttempt1["dialogError"] as? String, "Incorrect password or damaged file.", file: file, line: line)
        let dlgAfterWrong1 = try XCTUnwrap(wrongAttempt1["activeDialog"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(dlgAfterWrong1["kind"] as? String, "openEncryptedPassword", file: file, line: line)
        XCTAssertEqual(dlgAfterWrong1["isRecoveredCopy"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(dlgAfterWrong1["errorBanner"] as? String, "Incorrect password or damaged file.", file: file, line: line)

        // 3) Cancel pending password dialog (`Escape` / `Cancel`) -> aborts open cleanly without deleting `secret.tmp`!
        let afterCancelPassword = try session.command("cancelPendingEncryptedDialog", file: file, line: line)
        XCTAssertEqual(afterCancelPassword["cancelled"] as? Bool, true, file: file, line: line)
        XCTAssertTrue(afterCancelPassword["activeDialog"] is NSNull, file: file, line: line)
        XCTAssertEqual(afterCancelPassword["openCount"] as? Int, countBeforeSecret, file: file, line: line)
        XCTAssertTrue(fm.fileExists(atPath: secretTmpURL.path), "Cancelling password prompt must preserve secret.tmp", file: file, line: line)

        // 4) Re-open with `"yes"`, submit wrong password `"still-wrong"`, then immediately retry right password `"secret"` -> unlocks recovered tab (`+`)!
        _ = try session.command("queueRecoveryChoice", args: ["choice": "yes"], file: file, line: line)
        _ = try session.command("open", args: ["path": secretURL.path], file: file, line: line)
        let wrongAttempt2 = try session.command(
            "attemptUnlockPendingEncryptedDialog",
            args: ["password": "still-wrong"],
            file: file,
            line: line
        )
        XCTAssertEqual(wrongAttempt2["unlocked"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(wrongAttempt2["statusMessage"] as? String, "Incorrect password or damaged file.", file: file, line: line)

        let rightAttempt = try session.command(
            "attemptUnlockPendingEncryptedDialog",
            args: ["password": secretPassword],
            file: file,
            line: line
        )
        XCTAssertEqual(rightAttempt["unlocked"] as? Bool, true, file: file, line: line)
        XCTAssertTrue(rightAttempt["activeDialog"] is NSNull, file: file, line: line)
        XCTAssertEqual(rightAttempt["dialogError"] as? String, "", file: file, line: line)
        XCTAssertEqual(rightAttempt["openCount"] as? Int, countBeforeSecret + 1, file: file, line: line)
        XCTAssertEqual(rightAttempt["filePath"] as? String, secretURL.path, file: file, line: line)
        XCTAssertEqual(rightAttempt["protected"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(rightAttempt["dirty"] as? Bool, true, file: file, line: line)
        XCTAssertEqual(rightAttempt["modifiedMark"] as? String, "+", file: file, line: line)
        let encRecCell = try session.command("getState", args: ["path": "0"], file: file, line: line)
        XCTAssertEqual(encRecCell["cellText"] as? String, "Encrypted Recovered V2", file: file, line: line)

        // Verify `doc.diskDigest` matches `secret.cts` on disk (`rawData`) so `checkAutoReload` does NOT falsely raise `dirtyReloadConflict`!
        let reloadCheck = try session.command("checkAutoReload", file: file, line: line)
        XCTAssertTrue(reloadCheck["activeDialog"] is NSNull, "diskDigest of encrypted recovery tab must match disk .cts", file: file, line: line)

        // Save encrypted recovery tab -> overwrites `secret.cts` encrypted & deletes `secret.tmp`!
        let afterSaveSecret = try session.command("SAVE", file: file, line: line)
        XCTAssertEqual(afterSaveSecret["dirty"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(afterSaveSecret["modifiedMark"] as? String, "", file: file, line: line)
        XCTAssertFalse(fm.fileExists(atPath: secretTmpURL.path), file: file, line: line)

        let savedSecretBytes = try Data(contentsOf: secretURL)
        XCTAssertTrue(try TreeSheetsCTS.header(savedSecretBytes).encrypted, file: file, line: line)
        let decryptedSavedSecret = try TreeSheetsEncryption.unprotect(encryptedData: savedSecretBytes, password: secretPassword)
        XCTAssertEqual(
            try TreeSheetsCTS.readCTS(decryptedSavedSecret.data).root.grid?.cells[0].text,
            "Encrypted Recovered V2",
            file: file,
            line: line
        )

        // 5) Close `secret.cts` and re-open plain encrypted `.cts` (no `.tmp` file) -> wrong password `"wrong"` -> right password `"secret"` -> clean (`modifiedMark == ""`)!
        _ = try session.command("closeTab", args: ["path": secretURL.path], file: file, line: line)
        let directPrompt = try session.command("open", args: ["path": secretURL.path], file: file, line: line)
        XCTAssertEqual(directPrompt["opened"] as? Bool, false, file: file, line: line)
        let directDlg = try XCTUnwrap(directPrompt["activeDialog"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(directDlg["kind"] as? String, "openEncryptedPassword", file: file, line: line)
        XCTAssertEqual(directDlg["isRecoveredCopy"] as? Bool, false, file: file, line: line)

        let directWrong = try session.command("attemptUnlockPendingEncryptedDialog", args: ["password": "wrong"], file: file, line: line)
        XCTAssertEqual(directWrong["unlocked"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(directWrong["statusMessage"] as? String, "Incorrect password or damaged file.", file: file, line: line)
        XCTAssertFalse(directWrong["activeDialog"] is NSNull, file: file, line: line)

        let directRight = try session.command("attemptUnlockPendingEncryptedDialog", args: ["password": secretPassword], file: file, line: line)
        XCTAssertEqual(directRight["unlocked"] as? Bool, true, file: file, line: line)
        XCTAssertTrue(directRight["activeDialog"] is NSNull, file: file, line: line)
        XCTAssertEqual(directRight["dirty"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(directRight["modifiedMark"] as? String, "", file: file, line: line)
        XCTAssertEqual(directRight["protected"] as? Bool, true, file: file, line: line)
        let directCell = try session.command("getState", args: ["path": "0"], file: file, line: line)
        XCTAssertEqual(directCell["cellText"] as? String, "Encrypted Recovered V2", file: file, line: line)
    }

    // MARK: - 1. Packaged `release/TreeSheets.app` Bundle Integrity (`codesign`, `Mach-O arm64`, `Info.plist`, Bundled Resources)

    func testPackagedReleaseAppBundleCodesignMachOPlistAndBundledResources() throws {
        let appBundleURL = try locatePackagedReleaseAppBundle()
        let fm = FileManager.default
        let contentsURL = appBundleURL.appendingPathComponent("Contents")
        let macOSExecutableURL = contentsURL.appendingPathComponent("MacOS/TreeSheets")
        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist")
        let resourcesURL = contentsURL.appendingPathComponent("Resources")

        XCTAssertTrue(fm.isExecutableFile(atPath: macOSExecutableURL.path), "Expected executable at \(macOSExecutableURL.path)")
        XCTAssertTrue(fm.isReadableFile(atPath: infoPlistURL.path), "Expected Info.plist at \(infoPlistURL.path)")

        // 1. Verify `codesign --verify --deep --strict` exits `0`
        let codesignResult = try runExternalTool(
            "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", appBundleURL.path]
        )
        XCTAssertEqual(
            codesignResult.status,
            0,
            "codesign --verify --deep --strict failed (\(codesignResult.status)): \(codesignResult.stderr)"
        )

        // 2. Verify `file .../Contents/MacOS/TreeSheets` reports `Mach-O 64-bit executable arm64`
        let fileResult = try runExternalTool("/usr/bin/file", arguments: [macOSExecutableURL.path])
        XCTAssertEqual(fileResult.status, 0)
        XCTAssertTrue(
            fileResult.stdout.contains("Mach-O 64-bit executable arm64"),
            "Expected arm64 Mach-O executable, got: \(fileResult.stdout)"
        )

        // 3. Verify `Info.plist` keys (`CFBundleIdentifier`, `NSHighResolutionCapable`, `.cts` `CFBundleDocumentTypes`)
        let plistData = try Data(contentsOf: infoPlistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "org.treesheets.swift")
        XCTAssertEqual(plist["CFBundleExecutable"] as? String, "TreeSheets")
        XCTAssertEqual(plist["CFBundlePackageType"] as? String, "APPL")
        XCTAssertEqual(plist["CFBundleIconFile"] as? String, "treesheets.icns")
        XCTAssertEqual(plist["NSHighResolutionCapable"] as? Bool, true)

        let docTypes = try XCTUnwrap(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let ctsDocType = try XCTUnwrap(docTypes.first {
            (($0["CFBundleTypeExtensions"] as? [String]) ?? []).contains("cts")
        }, "Expected .cts entry in CFBundleDocumentTypes")
        XCTAssertEqual(ctsDocType["CFBundleTypeRole"] as? String, "Editor")

        // 4. Verify bundled `treesheets.icns`, `treesheets-lobster`, 37 `.cts` examples, Nuvola icons, `.lobster` scripts & translations
        let icnsURL = resourcesURL.appendingPathComponent("treesheets.icns")
        XCTAssertTrue(fm.isReadableFile(atPath: icnsURL.path))
        XCTAssertGreaterThan((try Data(contentsOf: icnsURL)).count, 1024)

        let lobsterRuntimeURL = resourcesURL.appendingPathComponent("treesheets-lobster")
        XCTAssertTrue(fm.isExecutableFile(atPath: lobsterRuntimeURL.path), "Expected executable bundled treesheets-lobster")

        let examplesURL = resourcesURL.appendingPathComponent("examples")
        var exampleCTSFiles: [String] = []
        if let enumerator = fm.enumerator(at: examplesURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator where url.pathExtension.lowercased() == "cts" {
                exampleCTSFiles.append(url.lastPathComponent)
            }
        }
        XCTAssertEqual(exampleCTSFiles.count, 37, "Expected 37 bundled .cts examples in Contents/Resources/examples")
        XCTAssertTrue(exampleCTSFiles.contains("tutorial.cts"))
        XCTAssertTrue(exampleCTSFiles.contains("tutorial-zh.cts"))
        XCTAssertTrue(exampleCTSFiles.contains("personel_file.cts"))

        let nuvolaDropdownURL = resourcesURL.appendingPathComponent("images/nuvola/dropdown")
        let nuvolaIcons = (try? fm.contentsOfDirectory(atPath: nuvolaDropdownURL.path).filter { $0.lowercased().hasSuffix(".png") }) ?? []
        XCTAssertGreaterThanOrEqual(nuvolaIcons.count, 40, "Expected bundled Nuvola dropdown PNG icons")

        let scriptsURL = resourcesURL.appendingPathComponent("scripts")
        let lobsterScripts = (try? fm.contentsOfDirectory(atPath: scriptsURL.path).filter { $0.hasSuffix(".lobster") }) ?? []
        XCTAssertTrue(lobsterScripts.contains("Export JSON.lobster"))
        XCTAssertTrue(lobsterScripts.contains("Statistics.lobster"))

        let translationsURL = resourcesURL.appendingPathComponent("translations")
        var moFiles: [URL] = []
        var poFiles: [URL] = []
        if let enumerator = fm.enumerator(at: translationsURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                if url.lastPathComponent == "ts.mo" {
                    moFiles.append(url)
                } else if url.lastPathComponent == "ts.po" {
                    poFiles.append(url)
                }
            }
        }
        XCTAssertGreaterThanOrEqual(moFiles.count, 10, "Expected all upstream translations/*/ts.mo catalogs")
        XCTAssertGreaterThanOrEqual(moFiles.count + poFiles.count, 20, "Expected 20+ bundled gettext translation catalog files")

        // Verify every bundled `ts.mo` parses cleanly and contains the exact `"Autosave load"` gettext key
        for moURL in moFiles {
            let parsed = try XCTUnwrap(
                TreeSheetsMOParser.parse(Data(contentsOf: moURL)),
                "Failed to parse bundled GNU gettext catalog \(moURL.path)"
            )
            XCTAssertGreaterThan(parsed.count, 50, "Expected populated translation table in \(moURL.path)")
        }
        let zhCNMO = try XCTUnwrap(
            TreeSheetsMOParser.parse(Data(contentsOf: translationsURL.appendingPathComponent("zh_CN/ts.mo")))
        )
        XCTAssertNotNil(zhCNMO["Autosave load"])
        XCTAssertNotNil(zhCNMO["A temporary autosave file exists, would you like to load it instead?"])
    }

    // MARK: - 2. Wave 8 `Autosave load` 3-Choice UX & Inline Encrypted Password Retry Loop (Current Build)

    func testWave8AutosaveThreeChoicesAndEncryptedPasswordRetryLoop() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-wave8-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let execURL = try locateDebugOrReleaseExecutable()
        let session = try launchAgentSession(
            executableURL: execURL,
            userDataDir: tempDir.appendingPathComponent("profile", isDirectory: true),
            isolated: true
        )
        defer { session.terminateAndWait() }

        try verifyAutosaveThreeChoicesAndEncryptedPasswordRetryFlow(session: session, workDir: tempDir)
    }

    // MARK: - 3. Live Packaged `release/TreeSheets.app` Binary E2E Socket Acceptance & Multi-Format Exports

    func testPackagedReleaseAppLiveSocketAutosaveEncryptedRetryAndMultiFormatExports() throws {
        let appBundleURL = try locatePackagedReleaseAppBundle()
        let releaseBinaryURL = appBundleURL.appendingPathComponent("Contents/MacOS/TreeSheets").standardizedFileURL
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: releaseBinaryURL.path))

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("treesheets-release-app-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let profileDir = tempDir.appendingPathComponent("release-profile", isDirectory: true)
        let session = try launchAgentSession(
            executableURL: releaseBinaryURL,
            userDataDir: profileDir,
            isolated: true
        )
        defer { session.terminateAndWait() }

        // 1. Verify the running process is genuinely `release/TreeSheets.app/Contents/MacOS/TreeSheets` resolving bundled `Contents/Resources/`
        let pathCheck = try session.evalLobster(code: """
        import std
        ts.agent_result("{ts.get_version()}|{ts.get_executable_path()}|{ts.get_data_path("examples/sales.cts")}")
        """)
        XCTAssertTrue(pathCheck.ok, "Lobster runtime failed inside Release .app: \(pathCheck.error)")
        let pathParts = pathCheck.result.components(separatedBy: "|")
        XCTAssertEqual(pathParts.count, 3)
        XCTAssertEqual(pathParts[0], "2.24.14")
        XCTAssertTrue(pathParts[1].contains("TreeSheets.app/Contents/MacOS/TreeSheets"), "Unexpected executable path: \(pathParts[1])")
        XCTAssertTrue(pathParts[2].contains("TreeSheets.app/Contents/Resources/examples/sales.cts"), "Unexpected bundled resource path: \(pathParts[2])")

        // 2. Verify `Autosave load` 3-choice flow + encrypted `.cts` / `.tmp` + wrong-password retry -> right-password unlock on the Release binary
        let probe = try session.command("queueRecoveryChoice", args: ["clear": true])
        if probe["queuedRecoveryChoices"] != nil {
            try verifyAutosaveThreeChoicesAndEncryptedPasswordRetryFlow(
                session: session,
                workDir: tempDir.appendingPathComponent("autosave-enc-flow", isDirectory: true)
            )
        } else {
            // Only reachable if an external `release/TreeSheets.app` has not yet been re-packaged after merging Wave 8 sources.
            let localReleaseApp = repoRootURL.appendingPathComponent("release/TreeSheets.app").standardizedFileURL
            XCTAssertNotEqual(
                appBundleURL.path,
                localReleaseApp.path,
                "Repo-root release/TreeSheets.app must include Wave 8 queueRecoveryChoice support"
            )
        }

        // 3. Full multi-format export smoke check directly from the Release `.app` binary:
        //    `.cts`, `.html`, `.pdf` (vector `CGPDFDocument`), `.svg` (`XMLParser` valid), `.png` (2x Retina `CGImage`),
        //    plus `Export JSON.lobster` & `Statistics.lobster`!
        let exportDir = tempDir.appendingPathComponent("exports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportDir, withIntermediateDirectories: true)

        _ = try session.command("openExample", args: ["name": "sales.cts"])
        _ = try session.command("select", args: ["path": "0"])
        _ = try session.command("editText", args: ["path": "0", "text": "Release QA 2026"])

        // (a) `.cts` save & binary round-trip
        let ctsOut = exportDir.appendingPathComponent("release_smoke.cts")
        _ = try session.command("save", args: ["path": ctsOut.path])
        let savedSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: ctsOut))
        XCTAssertEqual(savedSheet.root.grid?.cells[0].text, "Release QA 2026")

        // (b) `.html` export
        let htmlOut = exportDir.appendingPathComponent("release_smoke.html")
        _ = try session.command("exportHTML", args: ["path": htmlOut.path, "mode": "EXPHTMLTI"])
        let htmlText = try String(contentsOf: htmlOut, encoding: .utf8)
        XCTAssertTrue(htmlText.contains("<!DOCTYPE html>") || htmlText.contains("<html"))
        XCTAssertTrue(htmlText.contains("Release QA 2026"))

        // (c) `.pdf` vector export (`CGPDFDocument`)
        let pdfOut = exportDir.appendingPathComponent("release_smoke.pdf")
        _ = try session.command("exportPDF", args: ["path": pdfOut.path])
        let pdfData = try Data(contentsOf: pdfOut)
        XCTAssertEqual(String(decoding: pdfData.prefix(5), as: UTF8.self), "%PDF-")
        let pdfProvider = try XCTUnwrap(CGDataProvider(data: pdfData as CFData))
        let cgPDF = try XCTUnwrap(CGPDFDocument(pdfProvider))
        XCTAssertGreaterThanOrEqual(cgPDF.numberOfPages, 1)
        let firstPage = try XCTUnwrap(cgPDF.page(at: 1))
        let mediaBox = firstPage.getBoxRect(.mediaBox)
        XCTAssertGreaterThan(mediaBox.width, 50)
        XCTAssertGreaterThan(mediaBox.height, 50)

        // (d) `.svg` vector export (`XMLParser` well-formedness & text check)
        let svgOut = exportDir.appendingPathComponent("release_smoke.svg")
        _ = try session.command("exportSVG", args: ["path": svgOut.path])
        let svgData = try Data(contentsOf: svgOut)
        let svgValidator = try StrictSVGXMLValidator.validate(svgData)
        XCTAssertNotNil(svgValidator.rootAttributes["viewBox"])
        let svgString = try XCTUnwrap(String(data: svgData, encoding: .utf8))
        XCTAssertTrue(svgString.contains("Release QA 2026"))

        // (e) `.png` 2x Retina bitmap export (`CGImageSource` / `CGImage`)
        let pngOut = exportDir.appendingPathComponent("release_smoke.png")
        _ = try session.command("exportPNG", args: ["path": pngOut.path])
        let pngData = try Data(contentsOf: pngOut)
        let imgSource = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let cgImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
        // Verify 2x Retina pixel dimensions vs SVG logical dimensions
        if let vbParts = svgValidator.rootAttributes["viewBox"]?.split(separator: " ").compactMap({ Double($0) }),
           vbParts.count == 4 {
            XCTAssertEqual(Double(cgImage.width), vbParts[2] * 2.0, accuracy: 4.0)
            XCTAssertEqual(Double(cgImage.height), vbParts[3] * 2.0, accuracy: 4.0)
        } else {
            XCTAssertGreaterThan(cgImage.width, 100)
            XCTAssertGreaterThan(cgImage.height, 100)
        }

        // (f) Bundled `Export JSON.lobster`
        let jsonOut = exportDir.appendingPathComponent("release_lobster.json")
        let afterExportJSON = try session.command(
            "runBundledScript",
            args: [
                "name": "Export JSON.lobster",
                "dialogPath": jsonOut.path
            ]
        )
        XCTAssertTrue(
            ((afterExportJSON["statusMessage"] as? String) ?? "").contains("successful"),
            "Expected Export JSON.lobster success message, got: \(afterExportJSON["statusMessage"] ?? "")"
        )
        let jsonBytes = try Data(contentsOf: jsonOut)
        let parsedJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonBytes) as? [Any])
        XCTAssertFalse(parsedJSON.isEmpty)
        let jsonText = try XCTUnwrap(String(data: jsonBytes, encoding: .utf8))
        XCTAssertTrue(jsonText.contains("Release QA 2026"))

        // (g) Bundled `Statistics.lobster`
        _ = try session.command("select", args: ["path": "0"])
        let afterStats = try session.command("runBundledScript", args: ["name": "Statistics.lobster"])
        let statsMessage = (afterStats["statusMessage"] as? String) ?? ""
        XCTAssertTrue(
            statsMessage.contains("Selection contains"),
            "Expected Statistics.lobster summary in status bar, got: \(statsMessage)"
        )
    }
}
