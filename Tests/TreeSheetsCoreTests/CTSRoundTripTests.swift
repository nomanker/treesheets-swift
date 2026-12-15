import XCTest
import CryptoKit
@testable import TreeSheetsCore

private typealias Picture = TreeSheetsCore.Picture

final class CTSRoundTripTests: XCTestCase {
    private static let tsProjectRoot = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet"
    private static let examplesDirectory = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples"

    // MARK: - Helpers

    /// Normalizes non-persisted fields on a `Sheet` (garbage-collecting unused images and zeroing `edited` on cells without persisted text payload) so full `Equatable` comparison on `Sheet` checks every persisted property identically.
    private func normalizedForPersistenceComparison(_ doc: Sheet) -> Sheet {
        var copy = doc
        var used = Set<Int>()
        copy.root.walk { c, _ in
            if c.image >= 0 && c.image < copy.images.count {
                used.insert(c.image)
            }
        }
        var remap: [Int: Int] = [:]
        var compactedImages: [Picture] = []
        for (idx, pic) in copy.images.enumerated() where used.contains(idx) {
            remap[idx] = compactedImages.count
            compactedImages.append(pic)
        }
        copy.images = compactedImages

        func normalizeCell(_ c: inout Cell) {
            if c.image >= 0 {
                c.image = remap[c.image] ?? -1
            }
            let hasPersistedTextPayload = !c.text.isEmpty
                || !c.note.isEmpty
                || c.style != 0
                || c.size != 0
                || c.image >= 0
                || c.type == 6
            if !hasPersistedTextPayload {
                c.edited = 0
            }
            if c.type == 6 {
                c.runs = []
                c.links = []
            }
            if c.grid != nil {
                for i in 0..<c.grid!.cells.count {
                    normalizeCell(&c.grid!.cells[i])
                }
            }
        }

        normalizeCell(&copy.root)
        return copy
    }

    private func discoverGoldenCTSFiles() throws -> [URL] {
        let baseURL = URL(fileURLWithPath: Self.examplesDirectory, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: baseURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            XCTFail("Failed to enumerate \(Self.examplesDirectory)")
            return []
        }

        var urls: [URL] = []
        for case let fileURL as URL in enumerator {
            if fileURL.pathExtension.lowercased() == "cts" {
                urls.append(fileURL)
            }
        }
        return urls.sorted { $0.path < $1.path }
    }

    @discardableResult
    private func runTypeScript(_ script: String, env: [String: String] = [:]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "npx",
            "--prefix",
            Self.tsProjectRoot,
            "tsx",
            "-e",
            script
        ]
        var environment = ProcessInfo.processInfo.environment
        for (k, v) in env {
            environment[k] = v
        }
        process.environment = environment

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        XCTAssertEqual(
            process.terminationStatus,
            0,
            "TypeScript tsx execution failed (exit \(process.terminationStatus)):\nSTDOUT:\n\(stdout)\nSTDERR:\n\(stderr)"
        )
        return stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sha256Hex(_ bytes: [UInt8]) -> String {
        let digest = SHA256.hash(data: Data(bytes))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func makeSolidColorImage(
        width: Int,
        height: Int,
        format: PictureFormat,
        pixelAt: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8) = { _, _ in (60, 120, 200, 255) }
    ) throws -> Picture {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixelAt(x, y)
                let idx = (y * width + x) * 4
                rgba[idx] = r
                rgba[idx + 1] = g
                rgba[idx + 2] = b
                rgba[idx + 3] = a
            }
        }
        let buffer = try RGBAPixelBuffer(width: width, height: height, data: rgba)
        let encoded = try TreeSheetsImageResampler.encode(buffer, format: format, jpegQuality: 0.9)
        return Picture(format: format, scale: 1.0, bytes: encoded)
    }

    // MARK: - 1. Golden 37 Upstream .cts Round-Trip Suite

    func testAll37UpstreamGoldenCTSFilesRoundTrip() throws {
        let files = try discoverGoldenCTSFiles()
        XCTAssertGreaterThanOrEqual(files.count, 35, "Expected at least 35 upstream golden .cts files")
        XCTAssertEqual(files.count, 37, "Expected all 37 upstream golden .cts files")

        for fileURL in files {
            let relativeName = fileURL.path.replacingOccurrences(of: Self.examplesDirectory + "/", with: "")
            let rawData = try Data(contentsOf: fileURL)
            let hdr = try TreeSheetsCTS.header(rawData)
            XCTAssertFalse(hdr.encrypted, "Golden file should not be encrypted: \(relativeName)")
            XCTAssertTrue((1...31).contains(hdr.version), "Unexpected version \(hdr.version) in \(relativeName)")

            let before = try TreeSheetsCTS.readCTS(rawData)
            let written1 = try TreeSheetsCTS.writeCTS(before)
            let after = try TreeSheetsCTS.readCTS(written1)

            let normBefore = normalizedForPersistenceComparison(before)
            let normAfter = normalizedForPersistenceComparison(after)

            XCTAssertEqual(normAfter.root, normBefore.root, "Root mismatch in \(relativeName)")
            XCTAssertEqual(normAfter.images, normBefore.images, "Images mismatch in \(relativeName)")
            XCTAssertEqual(after.tags, before.tags, "Tags mismatch in \(relativeName)")
            XCTAssertEqual(after.selection, before.selection, "Selection mismatch in \(relativeName)")
            XCTAssertEqual(after.view, before.view, "View mismatch in \(relativeName)")
            XCTAssertEqual(after.autoExport, before.autoExport, "AutoExport mismatch in \(relativeName)")

            // Verify second write is byte-for-byte idempotent and full Sheet equality holds.
            let written2 = try TreeSheetsCTS.writeCTS(after)
            XCTAssertEqual(written2, written1, "Non-idempotent second writeCTS in \(relativeName)")
            let after2 = try TreeSheetsCTS.readCTS(written2)
            XCTAssertEqual(normalizedForPersistenceComparison(after2), normAfter, "Second readCTS mismatch in \(relativeName)")
        }
    }

    // MARK: - 2. Swift <-> TypeScript Reference Interoperability Tests

    func testComplexCTSInteropBetweenSwiftAndTypeScript() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-cts-interop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let swiftOutURL = tempDir.appendingPathComponent("swift_written.cts")
        let tsOutURL = tempDir.appendingPathComponent("ts_rewritten.cts")

        // Build a comprehensive Sheet exercising TS-PICS1, TS-VIEW1, Unicode runs, links, tags, notes/markdown, and GC of unused images.
        var doc = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 110)
        doc.autoExport = 1

        let unusedPic = try makeSolidColorImage(width: 8, height: 8, format: .png)
        var usedPic = try makeSolidColorImage(width: 40, height: 24, format: .png)
        usedPic.scale = 1.5
        usedPic.levels = PictureLevels(base: 1.5, scales: [0: 4.25, 2: 0.875])
        doc.images = [unusedPic, usedPic]

        // Cell [0]: container with subgrid (will be zoomed view = [0])
        var subGrid = try Grid(cols: 2, rows: 1, defaultWidth: 95, border: 0x336699, spacing: 5, folded: false)
        subGrid.cells[0].text = "中文🦊 Link & Style"
        subGrid.cells[0].color = 0x112233
        subGrid.cells[0].background = 0xfefefe
        subGrid.cells[0].align = 2
        subGrid.cells[0].valign = 1
        subGrid.cells[0].draw = 3
        subGrid.cells[0].size = -1
        subGrid.cells[0].style = TextStyleFlags.bold.rawValue
        subGrid.cells[0].edited = 1_700_000_123_456
        subGrid.cells[0].image = 1 // points to usedPic (remapped to 0 after GC!)
        subGrid.cells[0].note = "Note line\n<!-- treesheets-ts:body/0 -->\nafter divider"
        subGrid.cells[0].markdown = "### 标题\n\nParagraph with **markdown**."
        subGrid.cells[0].nodeId = "12345678-1234-4321-8765-abcdef012345"
        subGrid.cells[0].runs = [
            TextRun(start: 0, length: 3, style: 3, color: 0xff0080),
            TextRun(start: 4, length: 4, style: 8, color: nil)
        ]
        subGrid.cells[0].links = [
            TextLink(start: 0, length: 2, internalLink: true, target: "TargetHeading"),
            TextLink(start: 4, length: 4, internalLink: false, target: "https://strlen.com/treesheets/")
        ]

        subGrid.cells[1].type = CellType.formula.rawValue
        subGrid.cells[1].text = "=20+22"
        subGrid.cells[1].edited = 1_700_000_999_000

        doc.root.grid!.cells[0].text = "ZoomedSection"
        doc.root.grid!.cells[0].edited = 1_700_000_000_001
        doc.root.grid!.cells[0].vertical = false
        doc.root.grid!.cells[0].grid = subGrid

        doc.root.grid!.cells[1].text = "TargetHeading"
        doc.root.grid!.cells[1].edited = 1_700_000_000_002

        doc.setTag("Urgent", background: 0xffdddd, foreground: 0x990000)
        doc.setTag("重要", background: 0xddffdd, foreground: 0x006600)

        // Zoomed into [0] while selection is on top-level cell (1, 0) -> triggers TS-VIEW1!
        doc.view = [0]
        doc.selection = GridSelection(grid: [], x: 1, y: 0, w: 1, h: 2)

        let swiftCTS = try TreeSheetsCTS.writeCTS(doc)
        try swiftCTS.write(to: swiftOutURL)

        let tsScript = """
        import assert from 'node:assert/strict';
        import { readFileSync, writeFileSync } from 'node:fs';
        import { readCTS, writeCTS } from '\(Self.tsProjectRoot)/src/core/cts';

        const bytes = new Uint8Array(readFileSync(process.env.SWIFT_CTS_PATH!));
        const doc = readCTS(bytes);

        assert.equal(doc.autoExport, 1);
        assert.deepEqual(doc.view, [0]);
        assert.deepEqual(doc.selection, { grid: [], x: 1, y: 0, w: 1, h: 2 });
        assert.equal(doc.images.length, 1);
        assert.equal(doc.images[0].type, 'I');
        assert.equal(doc.images[0].scale, 1.5);
        assert.deepEqual(doc.images[0].levels, { base: 1.5, scales: { 0: 4.25, 2: 0.875 } });

        assert.deepEqual(Array.from(doc.tags.entries()), [
          ['Urgent', [0xffdddd, 0x990000]],
          ['重要', [0xddffdd, 0x006600]],
        ]);

        const section = doc.root.grid!.cells[0];
        assert.equal(section.text, 'ZoomedSection');
        assert.equal(section.vertical, false);
        const rich = section.grid!.cells[0];
        assert.equal(rich.text, '中文🦊 Link & Style');
        assert.equal(rich.image, 0);
        assert.equal(rich.align, 2);
        assert.equal(rich.valign, 1);
        assert.equal(rich.draw, 3);
        assert.equal(rich.size, -1);
        assert.equal(rich.nodeId, '12345678-1234-4321-8765-abcdef012345');
        assert.equal(rich.note, 'Note line\\n<!-- treesheets-ts:body/0 -->\\nafter divider');
        assert.equal(rich.markdown, '### 标题\\n\\nParagraph with **markdown**.');
        assert.deepEqual(rich.runs, [
          { start: 0, length: 3, style: 3, color: 0xff0080 },
          { start: 4, length: 4, style: 8, color: null },
        ]);
        assert.deepEqual(rich.links, [
          { start: 0, length: 2, internal: true, target: 'TargetHeading' },
          { start: 4, length: 4, internal: false, target: 'https://strlen.com/treesheets/' },
        ]);

        const formula = section.grid!.cells[1];
        assert.equal(formula.type, 6);
        assert.equal(formula.text, '=20+22');

        writeFileSync(process.env.TS_CTS_PATH!, writeCTS(doc));
        console.log('CTS_INTEROP_OK');
        """

        let out = try runTypeScript(
            tsScript,
            env: [
                "SWIFT_CTS_PATH": swiftOutURL.path,
                "TS_CTS_PATH": tsOutURL.path
            ]
        )
        XCTAssertEqual(out, "CTS_INTEROP_OK")

        // Verify TS-rewritten .cts reads cleanly in Swift and matches Swift's readCTS(swiftCTS) identically!
        let tsRewrittenData = try Data(contentsOf: tsOutURL)
        let fromSwift = normalizedForPersistenceComparison(try TreeSheetsCTS.readCTS(swiftCTS))
        let fromTS = normalizedForPersistenceComparison(try TreeSheetsCTS.readCTS(tsRewrittenData))
        XCTAssertEqual(fromTS, fromSwift)
    }

    func testArgon2idAndXChaCha20Poly1305InteropBetweenSwiftAndTypeScript() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-crypto-interop-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let plainURL = tempDir.appendingPathComponent("plain.cts")
        let swiftEncURL = tempDir.appendingPathComponent("swift_encrypted.cts")
        let tsEncURL = tempDir.appendingPathComponent("ts_encrypted.cts")

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.root.grid!.cells[0].text = "Top Secret 机密 🦊"
        sheet.root.grid!.cells[0].edited = 1_700_111_222_333
        let plainCTS = try TreeSheetsCTS.writeCTS(sheet)
        try plainCTS.write(to: plainURL)

        let password = "密码🔑TreeSheets-v31!"
        let fixedSalt = Data((0..<16).map { UInt8($0 * 13 + 7) })
        let swiftProt = try TreeSheetsEncryption.deriveProtection(
            password: password,
            salt: fixedSalt,
            memory: 256,
            passes: 3
        )
        let swiftEncrypted = try TreeSheetsEncryption.protect(ctsData: plainCTS, protection: swiftProt)
        try swiftEncrypted.write(to: swiftEncURL)

        let hdr = try TreeSheetsCTS.header(swiftEncrypted)
        XCTAssertEqual(hdr.version, 31)
        XCTAssertTrue(hdr.encrypted)
        XCTAssertThrowsError(try TreeSheetsCTS.readCTS(swiftEncrypted)) { err in
            XCTAssertEqual(err as? TreeSheetsError, .passwordRequired)
        }

        let swiftKeyHex = swiftProt.key.map { String(format: "%02x", $0) }.joined()
        let saltHex = fixedSalt.map { String(format: "%02x", $0) }.joined()

        let tsScript = """
        import assert from 'node:assert/strict';
        import { readFileSync, writeFileSync } from 'node:fs';
        import { protect, protection, unprotect } from '\(Self.tsProjectRoot)/src/core/encryption';

        (async () => {
          const password = process.env.TEST_PASSWORD!;
          const plain = new Uint8Array(readFileSync(process.env.PLAIN_CTS_PATH!));
          const swiftEnc = new Uint8Array(readFileSync(process.env.SWIFT_ENC_PATH!));
          const salt = Uint8Array.from(Buffer.from(process.env.SALT_HEX!, 'hex'));

          // 1. Verify byte-for-byte Argon2id key match
          const derived = await protection(password, salt, 256, 3);
          assert.equal(Buffer.from(derived.key).toString('hex'), process.env.SWIFT_KEY_HEX!);

          // 2. Decrypt Swift-encrypted CTS in TypeScript
          const unprotectedFromSwift = await unprotect(swiftEnc, password);
          assert.deepEqual(unprotectedFromSwift.data, plain);

          // 3. Encrypt CTS in TypeScript for Swift to decrypt
          const tsProt = await protection(password, undefined, 512, 2);
          const tsEnc = protect(plain, tsProt);
          writeFileSync(process.env.TS_ENC_PATH!, tsEnc);
          console.log('CRYPTO_INTEROP_OK');
        })().catch((err) => {
          console.error(err);
          process.exit(1);
        });
        """

        let out = try runTypeScript(
            tsScript,
            env: [
                "TEST_PASSWORD": password,
                "PLAIN_CTS_PATH": plainURL.path,
                "SWIFT_ENC_PATH": swiftEncURL.path,
                "TS_ENC_PATH": tsEncURL.path,
                "SALT_HEX": saltHex,
                "SWIFT_KEY_HEX": swiftKeyHex
            ]
        )
        XCTAssertEqual(out, "CRYPTO_INTEROP_OK")

        // Decrypt TypeScript-encrypted CTS in Swift
        let tsEncrypted = try Data(contentsOf: tsEncURL)
        let decryptedFromTS = try TreeSheetsEncryption.unprotect(encryptedData: tsEncrypted, password: password)
        XCTAssertEqual(decryptedFromTS.data, plainCTS)
        XCTAssertEqual(decryptedFromTS.protection.memory, 512)
        XCTAssertEqual(decryptedFromTS.protection.passes, 2)

        let reopened = try TreeSheetsCTS.readCTS(decryptedFromTS.data)
        XCTAssertEqual(reopened.root.grid?.cells[0].text, "Top Secret 机密 🦊")

        // Wrong password and tampered ciphertext/AAD/tag must fail authentication
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: tsEncrypted, password: "wrong")) { err in
            XCTAssertEqual(err as? TreeSheetsError, .incorrectPasswordOrDamagedFile)
        }
        for tamperOffset in [10, 54, tsEncrypted.count - 1] {
            var tampered = tsEncrypted
            tampered[tamperOffset] ^= 0x01
            XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: tampered, password: password))
        }
    }

    // MARK: - 3. Unit Tests: BinaryIO.extended, TS-PICS1, TS-VIEW1 (R042, R043), ImageResampler (R072, R082, R083)

    func testBinaryIOExtendedRoundTripAndSpecialValues() throws {
        let testValues: [Double] = [
            1.0,
            2.0,
            0.5,
            0.0625,
            100.0,
            507.0 / 65.0,
            507.0 / 550.0,
            Double.pi,
            1.0 / 3.0,
            1e-200,
            1e200,
            Double.greatestFiniteMagnitude,
            Double.leastNormalMagnitude,
            Double.leastNonzeroMagnitude
        ]

        let writer = CTSWriter()
        for v in testValues {
            try writer.extended(v)
        }
        XCTAssertEqual(writer.length, testValues.count * 10)

        // Verify exact Apple/IEEE 80-bit big-endian encoding of 1.0 and 2.0
        let rawBytes = writer.bytes()
        XCTAssertEqual(Array(rawBytes[0..<10]), [0x3f, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(Array(rawBytes[10..<20]), [0x40, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])

        let reader = CTSReader(writer.data())
        for expected in testValues {
            let decoded = try reader.extended()
            XCTAssertEqual(decoded, expected, "80-bit extended round-trip failed for \(expected)")
        }

        // Special IEEE 80-bit values on read: -2.5, 0.0, +Inf, -Inf, NaN
        let specialBytes: [UInt8] = [
            0xc0, 0x00, 0xa0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // -2.5
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // +0.0
            0x7f, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // +Inf
            0xff, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // -Inf
            0x7f, 0xff, 0xc0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00  // NaN
        ]
        let specialReader = CTSReader(specialBytes)
        XCTAssertEqual(try specialReader.extended(), -2.5)
        XCTAssertEqual(try specialReader.extended(), 0.0)
        XCTAssertEqual(try specialReader.extended(), Double.infinity)
        XCTAssertEqual(try specialReader.extended(), -Double.infinity)
        XCTAssertTrue((try specialReader.extended()).isNaN)

        // Writer rejects <= 0 or non-finite display scales
        for invalid in [0.0, -1.0, Double.infinity, -Double.infinity, Double.nan] {
            XCTAssertThrowsError(try CTSWriter().extended(invalid))
        }
    }

    func testTSPICS1NestedPhotoLevelsAndCompaction() throws {
        // 1. Scale clamping limits on CTS save/reload
        var limitDoc = Sheet.makeEmpty(cols: 1, rows: 1)
        let dummyPic = Picture(format: .png, scale: 1.0, bytes: Data([1]))
        for (stored, expected) in [(128.0, 100.0), (0.03125, 0.0625)] {
            limitDoc.images = [Picture(format: dummyPic.format, scale: stored, bytes: dummyPic.bytes)]
            limitDoc.root.grid!.cells[0].image = 0
            let reloaded = try TreeSheetsCTS.readCTS(try TreeSheetsCTS.writeCTS(limitDoc))
            XCTAssertEqual(reloaded.images[0].scale, expected)
        }

        // 2. Nested photo keeps independent detail and overview sizes through CTS compaction (matching pictures.test.ts)
        let logoPath = "\(Self.tsProjectRoot)/upstream/TS/docs/images/treesheets_logo.png"
        let logoBytes = try Data(contentsOf: URL(fileURLWithPath: logoPath))
        let photo = Picture(format: .png, scale: 1.0, bytes: logoBytes)

        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        var card = Cell()
        card.grid = try Grid(cols: 2, rows: 1)
        var group = Cell()
        group.grid = try Grid(cols: 1, rows: 1, cells: [card])
        doc.root.grid!.cells[0] = group

        // Unused index 0 will be compacted away; index 1 is used
        doc.images = [Picture(format: .png, scale: 3.0, bytes: logoBytes), photo]
        doc.root.grid!.cells[0].grid!.cells[0].grid!.cells[0].image = 1
        doc.root.grid!.cells[0].grid!.cells[0].grid!.cells[1].image = 1

        func widths(_ p: Picture) -> [Double] {
            [0, 1, 2].map { viewDepth in
                507.0 / TreeSheetsPictures.pictureViewScale(p, pathDepth: 3, viewDepth: viewDepth)
            }
        }
        XCTAssertEqual(widths(photo), [80.0, 160.0, 507.0])

        let detail = TreeSheetsPictures.resizePictureInView(photo, pathDepth: 3, viewDepth: 2, next: 507.0 / 550.0)
        let both = TreeSheetsPictures.resizePictureInView(detail, pathDepth: 3, viewDepth: 0, next: 507.0 / 65.0)
        let bothIdx = TreeSheetsPictures.pictureIndex(in: &doc, picture: both)
        doc.root.grid!.cells[0].grid!.cells[0].grid!.cells[0].image = bothIdx

        let copy = try TreeSheetsCTS.readCTS(try TreeSheetsCTS.writeCTS(doc))
        XCTAssertEqual(copy.images.count, 2)
        let copyCells = copy.root.grid!.cells[0].grid!.cells[0].grid!.cells
        let leftWidths = widths(copy.images[copyCells[0].image])
        let rightWidths = widths(copy.images[copyCells[1].image])
        for (actual, expected) in zip(leftWidths, [65.0, 160.0, 550.0]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9)
        }
        for (actual, expected) in zip(rightWidths, [80.0, 160.0, 507.0]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9)
        }
        XCTAssertEqual(copy.images[copyCells[0].image].bytes, logoBytes)
    }

    func testTSVIEW1LargeSelectionR042AndDeselectedZoomedViewR043() throws {
        // R042: reopening a selection that spans >255 rows (300 rows) preserves its full extent
        var tallDoc = Sheet.makeEmpty(cols: 1, rows: 310)
        tallDoc.selection = GridSelection(grid: [], x: 0, y: 2, w: 1, h: 300)
        let reopenedTall = try TreeSheetsCTS.readCTS(try TreeSheetsCTS.writeCTS(tallDoc))
        XCTAssertEqual(reopenedTall.selection, tallDoc.selection)

        // Also test >255 columns
        var wideDoc = Sheet.makeEmpty(cols: 280, rows: 2)
        wideDoc.selection = GridSelection(grid: [], x: 5, y: 0, w: 270, h: 2)
        let reopenedWide = try TreeSheetsCTS.readCTS(try TreeSheetsCTS.writeCTS(wideDoc))
        XCTAssertEqual(reopenedWide.selection, wideDoc.selection)

        // R043: saving after deselecting in a zoomed view reopens that view with selection == nil
        var zoomedDoc = Sheet.makeEmpty(cols: 1, rows: 1)
        zoomedDoc.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
        zoomedDoc.view = [0]
        zoomedDoc.selection = nil
        let reopenedZoomed = try TreeSheetsCTS.readCTS(try TreeSheetsCTS.writeCTS(zoomedDoc))
        XCTAssertEqual(reopenedZoomed.view, [0])
        XCTAssertNil(reopenedZoomed.selection)
    }

    func testImageResamplerWxImageGoldenHashes() throws {
        let width = 17
        let height = 11
        var data = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = 4 * (y * width + x)
                data[idx] = UInt8((x * 33 + y * 3) % 256)
                data[idx + 1] = UInt8((x * 9 + y * 29) % 256)
                data[idx + 2] = UInt8((x * 7 + y * 13) % 256)
                data[idx + 3] = UInt8((x * 5 + y * 19) % 256)
            }
        }
        let original = try RGBAPixelBuffer(width: width, height: height, data: data)
        XCTAssertEqual(try TreeSheetsImageResampler.resampleRGBA(original, width: width, height: height), original)

        let goldenVectors: [(Int, Int, String)] = [
            (8, 5, "4eca5dc9047f9abfbc7d9a2ca1b287bba33832c7ff16f6b51337f8fca9cdc341"),
            (13, 8, "4cd4c3e6cc01c288ddd5959dd813ed0a84f53f5f05a944dd19ee96239e13bc9c"),
            (34, 22, "4c50ff12b1c319b4bc04cbbb03c12b29f236d40354ff0a42b404ebe54194685c"),
            (6, 4, "e5bd85f1e01727b2d1caa12032a168b0338d372e56905a35712f4099cbca1cbe"),
            (1, 1, "33133833f0a9bbf70c1da7c9fc46ae566a1f8636d2efe52c145c149b3b6cb8c1"),
            (25, 16, "25f6b9728168e520882e4b1dbe6885d37d9611020057f7f6a240ee9a09c63f4b")
        ]

        for (targetW, targetH, expectedHash) in goldenVectors {
            let resampled = try TreeSheetsImageResampler.resampleRGBA(original, width: targetW, height: targetH)
            XCTAssertEqual(resampled.width, targetW)
            XCTAssertEqual(resampled.height, targetH)
            XCTAssertEqual(sha256Hex(resampled.data), expectedHash, "SHA-256 mismatch for \(targetW)x\(targetH)")
        }
    }

    func testImageResamplerExifOrientationR072SkipSameWidthR082AndExactTargetWidthR083() throws {
        // R072: phone JPEG with EXIF rotation=6 (raw 10x6 -> displayed 6x10)
        // Left half of raw 10x6 (x < 5) is bright red; right half (x >= 5) is bright blue.
        // After 90° CW rotation into 6x10, top half (y < 5) should be red and bottom half (y >= 5) should be blue!
        var rawJpeg = try makeSolidColorImage(width: 10, height: 6, format: .jpeg) { x, _ in
            x < 5 ? (240, 20, 20, 255) : (20, 40, 240, 255)
        }
        let exifOrientation6Segment: [UInt8] = [
            255, 225, 0, 34, 69, 120, 105, 102, 0, 0, 73, 73, 42, 0, 8, 0, 0, 0,
            1, 0, 18, 1, 3, 0, 1, 0, 0, 0, 6, 0, 0, 0, 0, 0, 0, 0
        ]
        var rotatedBytes = Data(rawJpeg.bytes.prefix(2))
        rotatedBytes.append(contentsOf: exifOrientation6Segment)
        rotatedBytes.append(rawJpeg.bytes.dropFirst(2))
        rawJpeg.bytes = rotatedBytes

        XCTAssertEqual(TreeSheetsPictures.pixels(rawJpeg).width, 6)
        XCTAssertEqual(TreeSheetsPictures.pixels(rawJpeg).height, 10)

        let decodedOriented = try TreeSheetsImageResampler.decodeRGBA(rawJpeg.bytes)
        XCTAssertEqual(decodedOriented.width, 6)
        XCTAssertEqual(decodedOriented.height, 10)
        // Check top pixel (x=3, y=1) is red-dominant and bottom pixel (x=3, y=8) is blue-dominant
        let topIdx = (1 * 6 + 3) * 4
        let botIdx = (8 * 6 + 3) * 4
        XCTAssertGreaterThan(Int(decodedOriented.data[topIdx]), Int(decodedOriented.data[topIdx + 2]) + 100)
        XCTAssertGreaterThan(Int(decodedOriented.data[botIdx + 2]), Int(decodedOriented.data[botIdx]) + 100)

        let resampledRotated = try TreeSheetsImageResampler.resamplePicture(rawJpeg, targetWidth: 3)
        XCTAssertEqual(TreeSheetsPictures.pixels(resampledRotated).width, 3)
        XCTAssertEqual(TreeSheetsPictures.pixels(resampledRotated).height, 5)

        // R082: requesting the current displayed pixel width skips re-encoding a JPEG byte-for-byte
        let jpeg72x40 = try makeSolidColorImage(width: 72, height: 40, format: .jpeg)
        let unchangedByWidth = try TreeSheetsImageResampler.resamplePicture(jpeg72x40, targetWidth: 72)
        XCTAssertEqual(unchangedByWidth.bytes, jpeg72x40.bytes)
        let unchangedByPercent = try TreeSheetsImageResampler.resamplePicture(jpeg72x40, percent: 100.0)
        XCTAssertEqual(unchangedByPercent.bytes, jpeg72x40.bytes)
        // Also verify EXIF-rotated 6x10 JPEG skips re-encoding when targetWidth == 6 (displayed width!)
        let unchangedRotated = try TreeSheetsImageResampler.resamplePicture(rawJpeg, targetWidth: 6)
        XCTAssertEqual(unchangedRotated.bytes, rawJpeg.bytes)

        // R083: explicit resampling width 22px -> 15px produces exact 15px width (and 13px height)
        let png22x20 = try makeSolidColorImage(width: 22, height: 20, format: .png)
        let resampled15 = try TreeSheetsImageResampler.resamplePicture(png22x20, targetWidth: 15)
        let (outW, outH) = TreeSheetsPictures.pixels(resampled15)
        XCTAssertEqual(outW, 15)
        XCTAssertEqual(outH, 13)
    }

    func testProductionCost64MiBArgon2idAndMultiBlockPayloadInteropWithTypeScript() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-prod-crypto-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let swiftEncURL = tempDir.appendingPathComponent("prod_swift_enc.cts")
        var doc = Sheet.makeEmpty(cols: 8, rows: 8)
        for i in 0..<64 {
            doc.root.grid!.cells[i].text = "Cell #\(i) — multi-block ChaCha20-Poly1305 payload verification! 🚀"
            doc.root.grid!.cells[i].edited = Int64(1_700_000_000_000 + i)
        }
        let plainCTS = try TreeSheetsCTS.writeCTS(doc)
        XCTAssertGreaterThan(plainCTS.count, 256)

        // Default production parameters: memory = 65536 KiB (64 MiB, 16384 blocks/segment -> exercises >128 address block regeneration!), passes = 3
        let fixedSalt = Data((0..<16).map { UInt8(255 - $0 * 11) })
        let prodProt = try TreeSheetsEncryption.deriveProtection(password: "", salt: fixedSalt, memory: 65536, passes: 3)
        let encrypted = try TreeSheetsEncryption.protect(ctsData: plainCTS, protection: prodProt)
        try encrypted.write(to: swiftEncURL)

        // Local Swift decrypt with empty password
        let localDec = try TreeSheetsEncryption.unprotect(encryptedData: encrypted, password: "")
        XCTAssertEqual(localDec.data, plainCTS)

        // Cross-verify 64 MiB Argon2id + empty password decryption in TypeScript @noble/hashes
        let tsScript = """
        import assert from 'node:assert/strict';
        import { readFileSync } from 'node:fs';
        import { unprotect } from '\(Self.tsProjectRoot)/src/core/encryption';

        (async () => {
          const enc = new Uint8Array(readFileSync(process.env.ENC_PATH!));
          const dec = await unprotect(enc, '');
          assert.equal(dec.data.length, Number(process.env.EXPECTED_LEN!));
          assert.equal(Buffer.from(dec.protection.key).toString('hex'), process.env.EXPECTED_KEY_HEX!);
          console.log('PROD_ARGON2_OK');
        })().catch((err) => {
          console.error(err);
          process.exit(1);
        });
        """

        let keyHex = prodProt.key.map { String(format: "%02x", $0) }.joined()
        let out = try runTypeScript(
            tsScript,
            env: [
                "ENC_PATH": swiftEncURL.path,
                "EXPECTED_LEN": "\(plainCTS.count)",
                "EXPECTED_KEY_HEX": keyHex
            ]
        )
        XCTAssertEqual(out, "PROD_ARGON2_OK")
    }

    func testAll37GoldenFilesMatchTypeScriptReferenceSemantics() throws {
        let files = try discoverGoldenCTSFiles()
        XCTAssertEqual(files.count, 37)

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-37-golden-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var pairs: [[String]] = []
        for (idx, fileURL) in files.enumerated() {
            let raw = try Data(contentsOf: fileURL)
            let sheet = try TreeSheetsCTS.readCTS(raw)
            let swiftBytes = try TreeSheetsCTS.writeCTS(sheet)
            let outURL = tempDir.appendingPathComponent("golden_\(idx).cts")
            try swiftBytes.write(to: outURL)
            pairs.append([fileURL.path, outURL.path])
        }

        let pairsJSONData = try JSONSerialization.data(withJSONObject: pairs)
        let pairsJSONPath = tempDir.appendingPathComponent("pairs.json")
        try pairsJSONData.write(to: pairsJSONPath)

        let tsScript = """
        import assert from 'node:assert/strict';
        import { createHash } from 'node:crypto';
        import { readFileSync } from 'node:fs';
        import { header, readCTS } from '\(Self.tsProjectRoot)/src/core/cts';
        import { walk, type Sheet } from '\(Self.tsProjectRoot)/src/core/model';

        function digest(bytes: Uint8Array) {
          return createHash('sha256').update(bytes).digest('hex');
        }
        function summary(doc: Sheet, hasStoredEdited: boolean) {
          const { root, images, ...other } = doc;
          let firstEdited: bigint | null = null;
          return {
            ...other,
            cells: Array.from(walk(root), ([c, p]) => {
              const { edited, grid: g, image, ...props } = c,
                pic = images[image],
                hasText = !!(c.text || c.note || c.style || c.size || c.image >= 0 || c.type === 6);
              let normalizedEdited: bigint | null = null;
              if (hasText) {
                if (hasStoredEdited) {
                  normalizedEdited = edited;
                } else {
                  if (firstEdited === null) firstEdited = edited;
                  normalizedEdited = edited - firstEdited;
                }
              }
              return {
                ...props,
                path: p,
                image: pic && [pic.type, pic.scale, digest(pic.bytes)],
                edited: normalizedEdited,
                grid: g && [g.cols, g.rows, g.widths, g.border, g.spacing, g.folded],
              };
            }),
          };
        }

        const pairs: [string, string][] = JSON.parse(readFileSync(process.env.PAIRS_JSON!, 'utf8'));
        for (const [origPath, swiftPath] of pairs) {
          const origBytes = readFileSync(origPath);
          const hasStoredEdited = header(origBytes).version >= 14;
          const origDoc = readCTS(origBytes);
          const swiftDoc = readCTS(readFileSync(swiftPath));
          assert.deepEqual(summary(swiftDoc, hasStoredEdited), summary(origDoc, hasStoredEdited), 'Mismatch for ' + origPath);
        }
        console.log('ALL_37_TS_MATCH:' + pairs.length);
        """

        let out = try runTypeScript(tsScript, env: ["PAIRS_JSON": pairsJSONPath.path])
        XCTAssertEqual(out, "ALL_37_TS_MATCH:37")
    }

    func testLegacyV21PNGAndJPEGOldImageScannerAndHeaderValidation() throws {
        // Test header validation errors
        XCTAssertThrowsError(try TreeSheetsCTS.header(Data([1, 2, 3]))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .invalidMagic)
        }
        XCTAssertThrowsError(try TreeSheetsCTS.header(Data([84, 83, 70, 70, 99, 0]))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .newerVersion(99))
        }
        XCTAssertThrowsError(try TreeSheetsCTS.header(Data([84, 83, 70, 70, 31, 7]))) { err in
            XCTAssertEqual(err as? TreeSheetsError, .unknownEncryptionMethod(7))
        }

        // Construct a synthetic v21 (< 22) CTS file with both a PNG ('I') and a JPEG ('J') without i64 byte lengths
        let pngPic = try makeSolidColorImage(width: 6, height: 4, format: .png)
        let jpegPic = try makeSolidColorImage(width: 8, height: 6, format: .jpeg)

        // Build a v31 CTS with those two images to extract a valid v21-compatible compressed body, or build a minimal v21 body
        let body = CTSWriter()
        body.u8(0) // root type
        body.u32(0xccdce2) // bg
        body.u32(0x000000) // color
        body.u8(0) // draw (v >= 15)
        body.u8(1) // flags: grid only
        body.i32(2) // cols
        body.i32(1) // rows
        body.u32(0xa0a0a0) // border
        body.i32(3) // spacing
        body.u8(1) // vertical
        body.u8(0) // folded
        body.i32(80)
        body.i32(80)

        // Child 0 referencing image 0 (PNG)
        for imgIdx in [Int32(0), Int32(1)] {
            body.u8(0)
            body.u32(0xffffff)
            body.u32(0x000000)
            body.u8(0)
            body.u8(imgIdx == 0 ? (0 | 128) : 0) // text/image payload
            body.text("img\(imgIdx)")
            body.i32(0) // size
            body.i32(imgIdx) // image
            body.u32(0) // style
            body.i64(1_700_000_000_000) // edited
        }
        body.text("") // tag terminator

        let v21 = CTSWriter()
        v21.raw([84, 83, 70, 70])
        v21.u8(21) // version 21 (< 22 -> uses oldImage PNG IEND and JPEG 0xff 0xd9 scanners!)
        v21.u8(1) // selW
        v21.u8(1) // selH
        v21.u8(PictureFormat.png.asciiByte)
        try v21.extended(1.0)
        v21.raw(pngPic.bytes)
        v21.u8(PictureFormat.jpeg.asciiByte)
        try v21.extended(2.0)
        v21.raw(jpegPic.bytes)
        v21.u8(68) // 'D'
        v21.raw(try CTSZlib.deflate(body.data(), level: 9))

        let parsedV21 = try TreeSheetsCTS.readCTS(v21.data())
        XCTAssertEqual(parsedV21.images.count, 2)
        XCTAssertEqual(parsedV21.images[0].format, .png)
        XCTAssertEqual(parsedV21.images[0].scale, 1.0)
        XCTAssertEqual(parsedV21.images[0].bytes, pngPic.bytes)
        XCTAssertEqual(parsedV21.images[1].format, .jpeg)
        XCTAssertEqual(parsedV21.images[1].scale, 2.0)
        XCTAssertEqual(parsedV21.images[1].bytes, jpegPic.bytes)
    }
}
