import Foundation
import XCTest
@testable import TreeSheetsCore

private typealias Picture = TreeSheetsCore.Picture

final class FuzzAndHardeningTests: XCTestCase {

    // MARK: - Deterministic Seeded SplitMix64 PRNG (0 Flakiness)

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9e3779b97f4a7c15
            var z = state
            z = (z ^ (z >> 30)) &* 0xbf58476d1ce4e5b9
            z = (z ^ (z >> 27)) &* 0x94d049bb133111eb
            return z ^ (z >> 31)
        }

        mutating func nextInt(_ upperBound: Int) -> Int {
            guard upperBound > 1 else { return 0 }
            return Int(next() % UInt64(upperBound))
        }

        mutating func nextByte() -> UInt8 {
            UInt8(truncatingIfNeeded: next())
        }

        mutating func nextBool() -> Bool {
            (next() & 1) == 1
        }
    }

    private func locateReferenceRepo(file: StaticString = #filePath) throws -> URL {
        let candidates: [URL] = [
            URL(fileURLWithPath: "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet"),
            URL(fileURLWithPath: "\(file)")
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("treesheet"),
            URL(fileURLWithPath: "\(file)")
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("treesheet")
        ]
        for candidate in candidates {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("upstream/TS/examples/personel_file.cts").path) {
                return candidate.standardizedFileURL
            }
        }
        throw XCTSkip("Reference TreeSheets repository not found.")
    }

    private func makeTestPNG(width: Int, height: Int) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 0x30
            pixels[i + 1] = 0x90
            pixels[i + 2] = 0xe0
            pixels[i + 3] = 0xff
        }
        let buf = try RGBAPixelBuffer(width: width, height: height, data: pixels)
        return try TreeSheetsImageResampler.encode(buf, format: .png)
    }

    private func makeTestJPEGWithExif(width: Int, height: Int, orientation: UInt16 = 6) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 0xd0
            pixels[i + 1] = 0x50
            pixels[i + 2] = 0x25
            pixels[i + 3] = 0xff
        }
        let buf = try RGBAPixelBuffer(width: width, height: height, data: pixels)
        let raw = try TreeSheetsImageResampler.encode(buf, format: .jpeg)
        let orientLo = UInt8(orientation & 0xff)
        let orientHi = UInt8((orientation >> 8) & 0xff)
        let app1: [UInt8] = [
            0xff, 0xe1, 0x00, 0x22,
            0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
            0x49, 0x49, 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00,
            0x01, 0x00,
            0x12, 0x01, 0x03, 0x00, 0x01, 0x00, 0x00, 0x00, orientLo, orientHi, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ]
        var out = Data([0xff, 0xd8])
        out.append(contentsOf: app1)
        out.append(raw.dropFirst(2))
        return out
    }

    /// Builds a rich v31 `.cts` document exercising `TS-PICS1`, `TS-VIEW1`, `TextRun`, `TextLink`, `TagEntry`, Notes, and Formulas.
    private func makeFeatureCompleteV31CTS() throws -> Data {
        let png = try makeTestPNG(width: 12, height: 8)
        let pic = Picture(
            format: .png,
            scale: 1.5,
            bytes: png,
            levels: PictureLevels(base: 1.5, scales: [0: 1.5, 1: 2.0, 2: 4.0])
        )
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2)
        sheet.images = [pic]
        sheet.setTag("Important", background: 0xffeeaa, foreground: 0x662200)
        sheet.root.grid?.cells[0].text = "Hello World"
        sheet.root.grid?.cells[0].note = "Detailed note"
        sheet.root.grid?.cells[0].image = 0
        sheet.root.grid?.cells[0].runs = [TextRun(start: 0, length: 5, style: 1, color: 0xff0000)]
        sheet.root.grid?.cells[0].links = [TextLink(start: 6, length: 5, internalLink: true, target: "Target")]
        sheet.root.grid?.cells[0].grid = try Grid(cols: 2, rows: 2)
        sheet.root.grid?.cells[0].grid?.cells[0].text = "=10+32"
        sheet.root.grid?.cells[0].grid?.cells[0].type = 6
        sheet.view = [0]
        sheet.selection = GridSelection(grid: [0], x: 0, y: 0, w: 2, h: 1)
        return try TreeSheetsCTS.writeCTS(sheet)
    }

    /// Mutates a byte array in-place with deterministic bit flips, boundary 32-bit/64-bit integer overwrites, or slice deletions.
    private func applyBinaryMutation(_ bytes: inout [UInt8], rng: inout SplitMix64, protectedRange: Range<Int>? = nil) {
        guard !bytes.isEmpty else { return }
        let opCount = 1 + rng.nextInt(4)
        let interestingU32: [[UInt8]] = [
            [0xff, 0xff, 0xff, 0xff],
            [0xff, 0xff, 0xff, 0x7f],
            [0x00, 0x00, 0x00, 0x80],
            [0x00, 0x00, 0x00, 0x00],
            [0x01, 0x00, 0x00, 0x80],
            [0x7f, 0xff, 0x00, 0x00]
        ]

        func isProtected(_ idx: Int) -> Bool {
            guard let r = protectedRange else { return false }
            return r.contains(idx)
        }

        for _ in 0..<opCount {
            guard !bytes.isEmpty else { break }
            let kind = rng.nextInt(4)
            switch kind {
            case 0: // Single bit flip
                let pos = rng.nextInt(bytes.count)
                if !isProtected(pos) {
                    bytes[pos] ^= UInt8(1 << rng.nextInt(8))
                }
            case 1: // Random byte replacement
                let pos = rng.nextInt(bytes.count)
                if !isProtected(pos) {
                    bytes[pos] = rng.nextByte()
                }
            case 2: // 4-byte boundary integer injection (`Int32.min`, `Int32.max`, `UInt32.max`, `0`)
                if bytes.count >= 4 {
                    let pos = rng.nextInt(bytes.count - 3)
                    let pattern = interestingU32[rng.nextInt(interestingU32.count)]
                    if !(0..<4).contains(where: { isProtected(pos + $0) }) {
                        for k in 0..<4 {
                            bytes[pos + k] = pattern[k]
                        }
                    }
                }
            default: // Delete or duplicate a small slice
                if protectedRange == nil && bytes.count > 8 {
                    let pos = rng.nextInt(bytes.count - 4)
                    let span = 1 + rng.nextInt(min(8, bytes.count - pos))
                    if rng.nextBool() {
                        bytes.removeSubrange(pos..<(pos + span))
                    } else if bytes.count < 131_072 {
                        let slice = Array(bytes[pos..<(pos + span)])
                        bytes.insert(contentsOf: slice, at: pos)
                    }
                } else {
                    let pos = rng.nextInt(bytes.count)
                    if !isProtected(pos) {
                        bytes[pos] = rng.nextByte()
                    }
                }
            }
        }
    }

    /// Locates the byte offset immediately after the `'D'` (`68`) image-table terminator in any valid unencrypted `.cts` file (v1...v31).
    private func findZlibBodyOffset(in ctsData: Data) throws -> Int {
        let (v, encrypted) = try TreeSheetsCTS.header(ctsData)
        XCTAssertFalse(encrypted)
        let r = CTSReader(ctsData)
        try r.take(v >= 30 ? 6 : 5)
        if v >= 21 { _ = try r.u8(); _ = try r.u8() }
        if v >= 23 { _ = try r.u8() }
        if v >= 30 { _ = try r.u8() }
        while true {
            let t = try r.u8()
            if t == 68 { break } // 'D'
            if v < 9 { _ = try r.text() }
            if v >= 19 { _ = try r.extended() }
            if v >= 22 {
                let len = Int(try r.i64())
                try r.take(len)
            } else if t == 73 { // Legacy PNG
                try r.take(8)
                var isEnd = false
                while !isEnd {
                    let chunkLen = Int(try r.u32(bigEndian: true))
                    let name = try r.take(4)
                    try r.take(chunkLen + 4)
                    isEnd = name.elementsEqual([73, 69, 78, 68])
                }
            } else if t == 74 { // Legacy JPEG
                _ = try r.take(2)
                while true {
                    if try r.u8() != 255 { continue }
                    var m = try r.u8()
                    while m == 255 { m = try r.u8() }
                    if m == 217 { break }
                    if m == 0 || m == 1 || (m >= 208 && m <= 215) { continue }
                    let hi = Int(try r.u8())
                    let lo = Int(try r.u8())
                    try r.take(256 * hi + lo - 2)
                }
            }
        }
        return r.pos
    }

    // MARK: - 1. `.cts` & Encrypted `.cts` Exhaustive Byte-Prefix Truncations + 1,000 Seeded Mutations

    func testCTSAndEncryptionBytePrefixTruncationsAnd1000MutationsNeverCrash() throws {
        let repo = try locateReferenceRepo()
        let tutorialZhBytes = try Data(contentsOf: repo.appendingPathComponent("upstream/TS/examples/tutorial-zh.cts"))
        let personelBytes = try Data(contentsOf: repo.appendingPathComponent("upstream/TS/examples/personel_file.cts"))
        let featureV31Bytes = try makeFeatureCompleteV31CTS()

        // Fast Argon2id parameters (`memory: 64 KiB, passes: 1`) so 3,000+ decryption fuzz checks run in < 0.25s
        let deterministicSalt = Data((0..<16).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ 3) })
        let deterministicNonce = Data((0..<24).map { UInt8(truncatingIfNeeded: $0 &* 13 &+ 7) })
        let fastProtection = try TreeSheetsEncryption.deriveProtection(
            password: "fuzz-secret-password",
            salt: deterministicSalt,
            memory: 64,
            passes: 1
        )
        let encryptedV31Bytes = try TreeSheetsEncryption.protect(
            ctsData: featureV31Bytes,
            protection: fastProtection,
            nonce: deterministicNonce
        )

        // Verify baseline inputs parse cleanly first
        XCTAssertNotNil(try TreeSheetsCTS.readCTS(tutorialZhBytes).root.grid)
        XCTAssertNotNil(try TreeSheetsCTS.readCTS(personelBytes).root.grid)
        let decryptedBaseline = try TreeSheetsEncryption.unprotect(
            encryptedData: encryptedV31Bytes,
            password: "fuzz-secret-password"
        )
        XCTAssertEqual(decryptedBaseline.data, featureV31Bytes)

        // 1A. Exhaustive byte-by-byte prefix truncation (`0, 1, 2, ..., min(2048, len)`)
        for corpus in [tutorialZhBytes, personelBytes, featureV31Bytes] {
            let maxPrefix = min(2048, corpus.count)
            for prefixLen in 0...maxPrefix {
                let truncated = corpus.prefix(prefixLen)
                if prefixLen < corpus.count {
                    XCTAssertThrowsError(try TreeSheetsCTS.readCTS(Data(truncated)), "Truncated CTS at \(prefixLen) bytes must throw")
                } else {
                    _ = try TreeSheetsCTS.readCTS(Data(truncated))
                }
            }
        }

        let maxEncPrefix = min(2048, encryptedV31Bytes.count)
        for prefixLen in 0...maxEncPrefix {
            let truncated = Data(encryptedV31Bytes.prefix(prefixLen))
            if prefixLen < encryptedV31Bytes.count {
                // Header throws `.passwordRequired` once >= 6 bytes, while `unprotect` throws `.invalidEncryptionHeader` or `.incorrectPasswordOrDamagedFile`
                _ = try? TreeSheetsCTS.readCTS(truncated)
                XCTAssertThrowsError(
                    try TreeSheetsEncryption.unprotect(encryptedData: truncated, password: "fuzz-secret-password"),
                    "Truncated encrypted CTS at \(prefixLen) bytes must fail authentication/header check"
                )
            }
        }

        // 1B. 1,000 deterministic random byte-flip / length-field mutations (500 outer binary + 500 inside decompressed zlib body!)
        var rng = SplitMix64(seed: 0x2026_1215_0007_0001)
        let plainCorpora = [tutorialZhBytes, personelBytes, featureV31Bytes]
        let decompressedParts: [(prefix: Data, body: [UInt8])] = try plainCorpora.map { data in
            let offset = try findZlibBodyOffset(in: data)
            let inflated = try CTSZlib.inflate(data.subdata(in: offset..<data.count))
            return (prefix: data.prefix(offset), body: [UInt8](inflated))
        }

        var parsedMutants = 0
        for iter in 0..<1000 {
            let corpusIdx = iter % plainCorpora.count
            let candidateData: Data
            if iter < 500 {
                // Outer `.cts` mutation (magic, version, image headers, extended floats, raw lengths, zlib bytes)
                var raw = [UInt8](plainCorpora[corpusIdx])
                applyBinaryMutation(&raw, rng: &rng)
                candidateData = Data(raw)
            } else {
                // Inner decompressed `.cts` cell/grid/runs/links/tags/TS-PICS1/TS-VIEW1 body mutation + re-deflate!
                let entry = decompressedParts[corpusIdx]
                var mutatedBody = entry.body
                applyBinaryMutation(&mutatedBody, rng: &rng)
                let recompressed = try CTSZlib.deflate(mutatedBody, level: 1)
                var combined = entry.prefix
                combined.append(recompressed)
                candidateData = combined
            }

            if let parsedSheet = try? TreeSheetsCTS.readCTS(candidateData) {
                parsedMutants += 1
                // Any mutated `.cts` accepted as valid MUST also survive serialization, XML export, formula evaluation, and resize!
                XCTAssertNotNil(parsedSheet.root.grid)
                _ = try? TreeSheetsCTS.writeCTS(parsedSheet)
                _ = TreeSheetsExchange.xml(parsedSheet.root)
                _ = TreeSheetsFormulas.evaluateAll(in: parsedSheet)
                let doc = SheetDocument(doc: parsedSheet)
                doc.resize(.text, steps: 1, recursive: false)
                doc.resize(.width, steps: 1, recursive: false)
            }
        }
        XCTAssertGreaterThan(parsedMutants, 0, "Inner body mutations should exercise valid-sheet downstream paths too")

        // 1C. Encrypted v31 `.cts` 1,000 mutations + Argon2id extreme parameter rejection
        let encBase = [UInt8](encryptedV31Bytes)
        for iter in 0..<1000 {
            var mutated = encBase
            // Protect bytes 6..<14 (`memory` & `passes`) on password-based iterations so random mutations don't request 2 GiB Argon2id
            applyBinaryMutation(&mutated, rng: &rng, protectedRange: 6..<14)
            let data = Data(mutated)
            _ = try? TreeSheetsCTS.readCTS(data)
            if iter % 4 == 0 {
                _ = try? TreeSheetsEncryption.unprotect(encryptedData: data, password: "fuzz-secret-password")
            } else {
                _ = try? TreeSheetsEncryption.unprotect(encryptedData: data, protection: fastProtection)
            }
        }

        // Explicit out-of-bounds Argon2id `memory` & `passes` headers must throw `.invalidEncryptionHeader` immediately
        for (badMem, badPasses) in [(UInt32(0), UInt32(1)), (7, 1), ((1 << 21) + 1, 1), (UInt32.max, 1), (64, 0), (64, 65), (64, UInt32.max)] {
            var hdr = encBase
            hdr[6] = UInt8(truncatingIfNeeded: badMem)
            hdr[7] = UInt8(truncatingIfNeeded: badMem >> 8)
            hdr[8] = UInt8(truncatingIfNeeded: badMem >> 16)
            hdr[9] = UInt8(truncatingIfNeeded: badMem >> 24)
            hdr[10] = UInt8(truncatingIfNeeded: badPasses)
            hdr[11] = UInt8(truncatingIfNeeded: badPasses >> 8)
            hdr[12] = UInt8(truncatingIfNeeded: badPasses >> 16)
            hdr[13] = UInt8(truncatingIfNeeded: badPasses >> 24)
            XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: Data(hdr), password: "fuzz-secret-password"))
        }

        // 1D. Legacy v21 embedded PNG/JPEG chunk boundary & 80-bit `extended()` subnormal/non-finite hardening
        for subnormal in [Double.leastNonzeroMagnitude, Double.leastNormalMagnitude * 0.25, 1e-310, 1.0, 100.0] {
            let w = CTSWriter()
            try w.extended(subnormal)
            let r = CTSReader(w.data())
            let roundTripped = try r.extended()
            XCTAssertEqual(roundTripped, subnormal, accuracy: subnormal * 1e-12)
        }
        for invalidScale in [0.0, -0.0, -1.0, Double.nan, Double.infinity, -Double.infinity] {
            let w = CTSWriter()
            XCTAssertThrowsError(try w.extended(invalidScale))
        }

        // Legacy v21 PNG with `0xFFFFFFFF` chunk length and legacy v21 JPEG with `0xFF` flood + `< 2` marker length
        var badV21PNG: [UInt8] = [84, 83, 70, 70, 21, 1, 1, 73] // TSFF v21, sel 1x1, 'I'
        let scaleWriter = CTSWriter()
        try scaleWriter.extended(1.0)
        badV21PNG.append(contentsOf: scaleWriter.bytes())
        badV21PNG.append(contentsOf: [137, 80, 78, 71, 13, 10, 26, 10])
        badV21PNG.append(contentsOf: [0xff, 0xff, 0xff, 0xff, 73, 72, 68, 82]) // huge chunk len
        XCTAssertThrowsError(try TreeSheetsCTS.readCTS(Data(badV21PNG)))

        var badV21JPEG: [UInt8] = [84, 83, 70, 70, 21, 1, 1, 74] // TSFF v21, sel 1x1, 'J'
        badV21JPEG.append(contentsOf: scaleWriter.bytes())
        badV21JPEG.append(contentsOf: [0xff, 0xd8, 0xff, 0xff, 0xff, 0xe1, 0x00, 0x01]) // len = 1 (< 2)
        XCTAssertThrowsError(try TreeSheetsCTS.readCTS(Data(badV21JPEG)))
    }

    // MARK: - 2. `TreeSheetsPictures`, `TreeSheetsImageResampler` & `.mo` Catalog Parser (500+ Corrupted Buffers)

    func testPicturesImageResamplerAndMOParser500CorruptedBuffersNeverCrash() throws {
        let validPNG = try makeTestPNG(width: 16, height: 12)
        let validJPEG = try makeTestJPEGWithExif(width: 14, height: 10, orientation: 6)
        XCTAssertEqual(TreeSheetsPictures.pixels(Picture(format: .png, bytes: validPNG)).width, 16)
        XCTAssertEqual(TreeSheetsPictures.pixels(Picture(format: .jpeg, bytes: validJPEG)).width, 10)
        XCTAssertEqual(TreeSheetsPictures.pixels(Picture(format: .jpeg, bytes: validJPEG)).height, 14)

        // Targeted EXIF cyclic / `0xFFFFFFFF` / `0x7FFFFFFF` TIFF directory offset & `0xFF` flood inputs
        let maliciousExifOffsets: [[UInt8]] = [
            [0xff, 0xff, 0xff, 0xff],
            [0xff, 0xff, 0xff, 0x7f],
            [0x00, 0x00, 0x00, 0x80],
            [0x00, 0x00, 0x00, 0x00], // cyclic self-offset (< 8)
            [0x04, 0x00, 0x00, 0x00]
        ]
        for badDirOffset in maliciousExifOffsets {
            var crafted: [UInt8] = [
                0xff, 0xd8,
                0xff, 0xff, 0xff, 0x00, 0xff, 0xd0, // padding 0xff + standalone markers
                0xff, 0xe1, 0x00, 0x22,
                0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
                0x49, 0x49, 0x2a, 0x00
            ]
            crafted.append(contentsOf: badDirOffset)
            crafted.append(contentsOf: [UInt8](repeating: 0xff, count: 24))
            crafted.append(contentsOf: [0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x0a, 0x00, 0x0e, 0x01, 0x01, 0x11, 0x00, 0xff, 0xd9])
            let data = Data(crafted)
            let dims = TreeSheetsPictures.pixels(Picture(format: .jpeg, bytes: data))
            XCTAssertGreaterThanOrEqual(dims.width, 0)
            XCTAssertGreaterThanOrEqual(dims.height, 0)
            _ = TreeSheetsImageResampler.jpegExifOrientation(data)
        }

        // Targeted `RGBAPixelBuffer` & `targetDimensions` integer overflow guards
        XCTAssertThrowsError(try RGBAPixelBuffer(width: Int.max, height: 2, data: []))
        XCTAssertThrowsError(try RGBAPixelBuffer(width: 100_000, height: 100_000, data: []))
        XCTAssertThrowsError(try TreeSheetsImageResampler.targetDimensions(currentWidth: 100, currentHeight: 100, percent: 1e40))
        XCTAssertThrowsError(try TreeSheetsImageResampler.targetDimensions(currentWidth: 1, currentHeight: 50_000, targetWidth: 10_000))

        // 500 deterministic truncated & mutated PNG and JPEG EXIF buffers
        var rng = SplitMix64(seed: 0x2026_1215_0007_0002)
        for iter in 0..<500 {
            let isPNG = (iter % 2 == 0)
            let format: PictureFormat = isPNG ? .png : .jpeg
            var buf: [UInt8]
            if iter < 64 {
                // Every short truncation length 0..<32 on both PNG and JPEG
                let src = isPNG ? validPNG : validJPEG
                buf = Array(src.prefix(iter / 2))
            } else if iter % 5 == 0 {
                // Pure random byte soup with occasional 0xFF markers
                let len = rng.nextInt(192)
                buf = (0..<len).map { _ in rng.nextInt(4) == 0 ? 0xff : rng.nextByte() }
            } else {
                buf = [UInt8](isPNG ? validPNG : validJPEG)
                applyBinaryMutation(&buf, rng: &rng)
            }

            let data = Data(buf)
            let pic = Picture(format: format, scale: 1.0, bytes: data)
            let (w, h) = TreeSheetsPictures.pixels(pic)
            XCTAssertGreaterThanOrEqual(w, 0)
            XCTAssertGreaterThanOrEqual(h, 0)
            _ = TreeSheetsPictures.maximumPictureScale(pic, pathDepth: 2, viewDepth: 0)
            _ = TreeSheetsPictures.pictureViewScale(pic, pathDepth: 3, viewDepth: 1)
            _ = TreeSheetsImageResampler.jpegExifOrientation(data)
            _ = try? TreeSheetsImageResampler.decodeRGBA(data)
            _ = try? TreeSheetsImageResampler.resamplePicture(pic, targetWidth: 8)
            _ = try? TreeSheetsImageResampler.resamplePicture(pic, percent: 50.0)
        }

        // `.mo` binary catalog parser fuzzing (valid `.mo` + 500 truncated/overflow-mutated `.mo` buffers)
        let repo = try locateReferenceRepo()
        let moURL = repo.appendingPathComponent("upstream/TS/translations/zh_CN/ts.mo")
        if let realMO = try? Data(contentsOf: moURL) {
            let parsedMO = TreeSheetsMOParser.parse(realMO)
            XCTAssertNotNil(parsedMO)
            XCTAssertFalse(parsedMO?.isEmpty ?? true)

            for prefix in 0...min(256, realMO.count) {
                _ = TreeSheetsMOParser.parse(Data(realMO.prefix(prefix)))
            }
            for _ in 0..<500 {
                var moBytes = [UInt8](realMO)
                applyBinaryMutation(&moBytes, rng: &rng)
                _ = TreeSheetsMOParser.parse(Data(moBytes))
            }
        }
        // Crafted `.mo` with `count = 0x7fffffff`, `originalsOffset = 0x7fffffff`
        let overflowMO = Data([
            0xde, 0x12, 0x04, 0x95, 0x00, 0x00, 0x00, 0x00,
            0xff, 0xff, 0xff, 0x7f, 0xff, 0xff, 0xff, 0x7f,
            0x1c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00
        ])
        XCTAssertNil(TreeSheetsMOParser.parse(overflowMO))
    }

    // MARK: - 3. `TreeSheetsExchange` (XML, OPML, CSV, TSV, UTF-16 BOM, Indented Text) 500+ Adversarial Inputs

    func testExchangeXMLOPMLCSVUTF16AndIndented500MalformedAndDeepInputsNeverCrash() throws {
        // 3A. Deeply nested XML & OPML (> 1,200 levels) must reject cleanly without ARC/recursion stack overflow!
        let deepDepth = 1_200
        let deepXML = String(repeating: "<a>", count: deepDepth) + "leaf" + String(repeating: "</a>", count: deepDepth)
        XCTAssertThrowsError(try TreeSheetsExchange.fromXML(deepXML))

        let deepOPML = "<opml><body>"
            + String(repeating: "<outline text=\"n\">", count: deepDepth)
            + String(repeating: "</outline>", count: deepDepth)
            + "</body></opml>"
        XCTAssertThrowsError(try TreeSheetsExchange.fromXML(deepOPML))

        let deepIndented = (0..<700).map { String(repeating: " ", count: $0) + "item\($0)" }.joined(separator: "\n")
        XCTAssertThrowsError(try TreeSheetsExchange.indented(deepIndented))

        // 3B. XML numeric attribute overflow boundaries (`Int64.min`, `1e100`, `UInt32.max * 100`, `-0xffffffffffffffff`)
        let extremeAttrsXML = """
        <cell relsize="-9223372036854775808" stylebits="999999999999999" colorfg="-0xffffffffffffffff" type="999999">
          <grid outerspacing="999999999999" bordercolor="1e100" folded="1e50">
            <row>
              <cell relsize="1e100"><run stylebits="999999999999" colorfg="0x123456789abcdef">hello</run></cell>
            </row>
          </grid>
        </cell>
        """
        let extremeParsed = try TreeSheetsExchange.fromXML(extremeAttrsXML)
        XCTAssertNotNil(extremeParsed.root.grid)
        // Re-exporting extreme cell (and a cell manually given `Int32.min` size) to XML must never trap on `-c.size`
        var minSizeCell = Cell(text: "min")
        minSizeCell.size = Int32.min
        XCTAssertTrue(TreeSheetsExchange.xml(minSizeCell).contains("relsize=\"2147483648\""))

        // 3C. Odd-byte-length UTF-16 LE & BE BOM buffers, lone surrogates, and empty inputs
        let oddUTF16LE = Data([0xff, 0xfe, 0x41, 0x00, 0x2c, 0x00, 0x42, 0x00, 0x99]) // "A,B" + trailing odd byte
        let decodedLE = TreeSheetsExchange.decodeTextData(oddUTF16LE)
        XCTAssertTrue(decodedLE.hasPrefix("A,B"))
        let oddCSVGrid = try TreeSheetsExchange.delimited(data: oddUTF16LE, separator: ",")
        XCTAssertEqual(oddCSVGrid.cols, 2)
        XCTAssertEqual(oddCSVGrid.cells[0].text, "A")

        let oddUTF16BE = Data([0xfe, 0xff, 0x00, 0x58, 0x00, 0x09, 0x00, 0x59, 0x77]) // "X\tY" + trailing odd byte
        let oddTSVGrid = try TreeSheetsExchange.delimited(data: oddUTF16BE, separator: "\t")
        XCTAssertEqual(oddTSVGrid.cols, 2)
        XCTAssertEqual(oddTSVGrid.cells[0].text, "X")

        // Lone UTF-16 high/low surrogates after BOM
        let loneSurrogateUTF16 = Data([0xff, 0xfe, 0x00, 0xd8, 0x41, 0x00, 0x00, 0xdc])
        XCTAssertFalse(TreeSheetsExchange.decodeTextData(loneSurrogateUTF16).isEmpty)

        // Empty inputs
        XCTAssertEqual(try TreeSheetsExchange.delimited("").cells.count, 1)
        XCTAssertEqual(try TreeSheetsExchange.indented("").cells.count, 1)
        XCTAssertThrowsError(try TreeSheetsExchange.fromXML(""))

        // 3D. 500 deterministic malformed/random inputs across XML, OPML, CSV, TSV, UTF-16 BOM, and Indented Text
        var rng = SplitMix64(seed: 0x2026_1215_0007_0003)
        let fragments = [
            "<cell", "</cell>", "<grid>", "<row>", "<run stylebits=\"-99999999999\">",
            "<opml><body><outline text=\"x\"", "\"/>", "<![CDATA[", "]]>", "<!--", "-->",
            "&amp;", "&invalid;", "\"unclosed quote", "\"\"", ",", "\t", ";", "\r\n", "\n",
            "   ", "\t\t", "项目🦊", "\u{feff}", "relsize=\"-9223372036854775808\""
        ]

        for iter in 0..<500 {
            let pieceCount = rng.nextInt(24)
            var str = ""
            for _ in 0..<pieceCount {
                if rng.nextInt(4) == 0 {
                    str.append(Character(Unicode.Scalar(rng.nextInt(127) + 1)!))
                } else {
                    str += fragments[rng.nextInt(fragments.count)]
                }
            }

            // Exercise string entrypoints
            _ = try? TreeSheetsExchange.delimited(str, separator: ",")
            _ = try? TreeSheetsExchange.delimited(str, separator: "\t")
            _ = try? TreeSheetsExchange.delimited(str, separator: ";")
            _ = try? TreeSheetsExchange.indented(str)
            _ = try? TreeSheetsExchange.fromXML(str, includeAttributes: iter % 2 == 0)

            // Exercise raw Data BOM/odd-byte entrypoints
            var rawBytes = Array(str.utf8)
            switch iter % 5 {
            case 0: rawBytes.insert(contentsOf: [0xff, 0xfe], at: 0)
            case 1: rawBytes.insert(contentsOf: [0xfe, 0xff], at: 0)
            case 2: rawBytes.insert(contentsOf: [0xef, 0xbb, 0xbf], at: 0)
            case 3: rawBytes.append(0xff) // invalid UTF-8 / odd trailing byte
            default: break
            }
            let rawData = Data(rawBytes)
            _ = TreeSheetsExchange.decodeTextData(rawData)
            _ = try? TreeSheetsExchange.delimited(data: rawData, separator: ",")
            _ = try? TreeSheetsExchange.indented(data: rawData)
            _ = try? TreeSheetsExchange.fromXML(data: rawData, includeAttributes: iter % 2 == 1)
        }
    }

    // MARK: - 4. `TreeSheetsFormulas`, `TreeSheetsProgram` & `TreeSheetsSearch` 500+ Adversarial & Cyclic Inputs

    func testFormulasProgramAndSearch500AdversarialCyclicAndBoundaryInputsNeverCrash() throws {
        // 4A. Deterministic formula error & cycle verification
        var cycleSheet = Sheet.makeEmpty(cols: 3, rows: 3)
        // Named single-value wrapper cells so `=A`, `=B`, `=C` resolve deterministically via `named(...)`
        for (idx, title, expr) in [
            (0, "SelfNode", "=SelfNode"),
            (1, "NodeA", "=NodeB"),
            (2, "NodeB", "=NodeA"),
            (3, "Tri1", "=Tri2"),
            (4, "Tri2", "=Tri3"),
            (5, "Tri3", "=Tri1")
        ] {
            cycleSheet.root.grid?.cells[idx].text = title
            var sub = try Grid(cols: 1, rows: 1)
            sub.cells[0].text = expr
            sub.cells[0].type = 6
            cycleSheet.root.grid?.cells[idx].grid = sub
        }
        cycleSheet.root.grid?.cells[6].text = "="
        cycleSheet.root.grid?.cells[6].type = 6
        cycleSheet.root.grid?.cells[7].text = "=((("
        cycleSheet.root.grid?.cells[7].type = 6
        cycleSheet.root.grid?.cells[8].text = "=1/0"
        cycleSheet.root.grid?.cells[8].type = 6

        let cycleResults = TreeSheetsFormulas.evaluateAll(in: cycleSheet)
        XCTAssertEqual(cycleResults[[0, 0]], "#VALUE!") // self-cell skipped in `contents`, leaving 0 values -> #VALUE!
        XCTAssertEqual(cycleResults[[1, 0]], "#CYCLE!") // 2-node mutual cycle A -> B -> A
        XCTAssertEqual(cycleResults[[2, 0]], "#CYCLE!")
        XCTAssertEqual(cycleResults[[3, 0]], "#CYCLE!") // 3-node cycle Tri1 -> Tri2 -> Tri3 -> Tri1
        XCTAssertEqual(cycleResults[[4, 0]], "#CYCLE!")
        XCTAssertEqual(cycleResults[[5, 0]], "#CYCLE!")
        XCTAssertEqual(cycleResults[[6]], "#ERROR!")
        XCTAssertEqual(cycleResults[[7]], "#ERROR!")
        XCTAssertEqual(cycleResults[[8]], "#DIV/0!")

        // Direct self-cycle via `TITLE()` on own cell
        var titleSelfCycle = Sheet.makeEmpty(cols: 1, rows: 1)
        titleSelfCycle.root.grid?.cells[0].text = "=TITLE()"
        titleSelfCycle.root.grid?.cells[0].type = 6
        var inner = try Grid(cols: 1, rows: 1)
        inner.cells[0].text = "=TITLE()"
        inner.cells[0].type = 6
        titleSelfCycle.root.grid?.cells[0].grid = inner
        // `[0]` has `=TITLE()` (parent is root `""`), `[0, 0]` has `=TITLE()` -> evaluates `[0]`; make `[0]` reference `[0]`!
        titleSelfCycle.root.grid?.cells[0].text = "=SelfBox"
        var selfBoxSheet = Sheet.makeEmpty(cols: 2, rows: 1)
        selfBoxSheet.root.grid?.cells[0].text = "=TITLE()"
        selfBoxSheet.root.grid?.cells[0].type = 6
        var selfSub = try Grid(cols: 1, rows: 1)
        selfSub.cells[0].text = "1"
        selfBoxSheet.root.grid?.cells[0].grid = selfSub
        // Cell `[0]`'s formula evaluates `=Box` where `Box`'s title IS `[0]` via computed `nearest`
        selfBoxSheet.root.grid?.cells[0].text = "=ComputedSelf"
        XCTAssertEqual(TreeSheetsFormulas.evaluateAll(in: selfBoxSheet)[[0]], "#NAME?")

        // 4B. 500-deep linear formula dependency chain (`Chain0 -> Chain1 -> ... -> Chain499`)
        let chainLen = 500
        var chainSheet = Sheet.makeEmpty(cols: 1, rows: chainLen)
        for idx in 0..<chainLen {
            chainSheet.root.grid?.cells[idx].text = "C\(idx)"
            var sub = try Grid(cols: 1, rows: 1)
            if idx == chainLen - 1 {
                sub.cells[0].text = "1"
                sub.cells[0].type = 0
            } else {
                sub.cells[0].text = "=C\(idx + 1) + 1"
                sub.cells[0].type = 6
            }
            chainSheet.root.grid?.cells[idx].grid = sub
        }
        let chainEval = TreeSheetsFormulas.evaluateAll(in: chainSheet)
        XCTAssertEqual(chainEval[[0, 0]], "#ERROR!", "500-deep chain exceeds 100 recursion limit cleanly without stack overflow")
        XCTAssertEqual(chainEval[[chainLen - 10, 0]], "10", "Shallow tail of 500-deep chain evaluates accurately")

        // 4C. Exponential string concatenation ("billion laughs" across 40 formula cells) & huge subset ranges & Int64.min negation
        var blowupSheet = Sheet.makeEmpty(cols: 1, rows: 40)
        for idx in 0..<40 {
            blowupSheet.root.grid?.cells[idx].text = "S\(idx)"
            var sub = try Grid(cols: 1, rows: 1)
            if idx == 0 {
                sub.cells[0].text = "='xxxxxxxxxxxxxxxx'"
            } else {
                sub.cells[0].text = "=S\(idx - 1) & S\(idx - 1)"
            }
            sub.cells[0].type = 6
            blowupSheet.root.grid?.cells[idx].grid = sub
        }
        let blowupEval = TreeSheetsFormulas.evaluateAll(in: blowupSheet)
        XCTAssertEqual(blowupEval[[39, 0]], "#ERROR!", "Exponential & concatenation capped cleanly before OOM")

        var boundarySheet = Sheet.makeEmpty(cols: 2, rows: 4)
        boundarySheet.root.grid?.cells[0].text = "Nums"
        var numsGrid = try Grid(cols: 2, rows: 2)
        numsGrid.cells[0].text = "10"
        numsGrid.cells[1].text = "20"
        numsGrid.cells[2].text = "30"
        numsGrid.cells[3].text = "40"
        boundarySheet.root.grid?.cells[0].grid = numsGrid

        let boundaryFormulas: [(Int, String, String)] = [
            (1, "=SUM(SUBSET(Nums, 0-999999999, 0-999999999))", "100"),
            (2, "=SUM(TREESUBSET(Nums, 0-999999999, 0-999999999, 0-999999999))", "100"),
            (3, "=-(-9223372036854775808)", "9223372036854775808"),
            (4, "=MID('hello', 1, 999999999)", "hello"),
            (5, "=LEFT('hello', -5)", "#VALUE!"),
            (6, "=" + String(repeating: "(", count: 300) + "1" + String(repeating: ")", count: 300), "#ERROR!"),
            (7, "=" + String(repeating: "-", count: 300) + "1", "#ERROR!")
        ]
        for (cellIdx, expr, expected) in boundaryFormulas {
            boundarySheet.root.grid?.cells[cellIdx].text = expr
            boundarySheet.root.grid?.cells[cellIdx].type = 6
            _ = expected
        }
        let boundaryEval = TreeSheetsFormulas.evaluateAll(in: boundarySheet)
        for (cellIdx, expr, expected) in boundaryFormulas {
            XCTAssertEqual(boundaryEval[[cellIdx]], expected, "Mismatch for \(expr)")
        }

        // 4D. Regex metacharacters in `TreeSheetsSearch` & `SUBSTITUTE`
        let metaText = "Price is $100.00 (save [50%]+*) .*+? \\backslash ^start$"
        for metaTerm in ["$100.00", "[50%]+*", "\\backslash", "^start$", ".*+?", "(save", ")"] {
            XCTAssertTrue(TreeSheetsSearch.matches(text: metaText, term: metaTerm, caseSensitive: true))
            XCTAssertTrue(TreeSheetsSearch.matches(text: metaText, term: metaTerm.uppercased(), caseSensitive: false))
            let spans = TreeSheetsSearch.replacementRanges(text: metaText, term: metaTerm, caseSensitive: false, replacement: "$1\\0")
            XCTAssertEqual(spans.count, 1)
        }

        // 4E. 500 deterministic adversarial formula + `TreeSheetsProgram.evaluate` sheets
        var rng = SplitMix64(seed: 0x2026_1215_0007_0004)
        let formulaTokens = [
            "=", "(", ")", ",", "+", "-", "*", "/", "&", "'abc'", "'a''b'", "\"Box0\"", "\"Box1\"",
            "0", "1", "999999999999", "1e308", "1e309", "0-999999999", "-",
            "Box0", "Box1", "Box2", "Missing",
            "SUM(", "AVG(", "MIN(", "MAX(", "MEDIAN(", "COUNT(", "TREESUM(",
            "SUBSET(", "TREESUBSET(", "TITLE()",
            "LEN(", "LEFT(", "RIGHT(", "MID(", "LOWER(", "UPPER(", "TRIM(", "SUBSTITUTE("
        ]
        let programOps = [
            "+", "-", "*", "/", "<", ">", "<=", ">=", "=", "==", "!=", "<>",
            "inc", "dec", "neg", "graph", "sum", "avg", "median", "min", "max", "transpose", "if",
            "bogus_op", ""
        ]

        for _ in 0..<500 {
            var sheet = Sheet.makeEmpty(cols: 4, rows: 4)
            for idx in 0..<16 {
                if idx < 3 {
                    // Named subgrids (`Box0`, `Box1`, `Box2`) that may reference each other to form random cycles
                    sheet.root.grid?.cells[idx].text = "Box\(idx)"
                    var sub = try Grid(cols: 1, rows: 2)
                    let tokenCount = 1 + rng.nextInt(8)
                    var expr = "="
                    for _ in 0..<tokenCount {
                        expr += formulaTokens[rng.nextInt(formulaTokens.count)]
                    }
                    sub.cells[0].text = expr
                    sub.cells[0].type = 6
                    sub.cells[1].text = rng.nextBool() ? "\(rng.nextInt(20) - 10)" : "=Box\((idx + 1) % 3)"
                    sub.cells[1].type = sub.cells[1].text.hasPrefix("=") ? 6 : 0
                    sheet.root.grid?.cells[idx].grid = sub
                } else if rng.nextBool() {
                    // Adversarial formula cell
                    let tokenCount = rng.nextInt(14)
                    var expr = rng.nextBool() ? "=" : ""
                    for _ in 0..<tokenCount {
                        expr += formulaTokens[rng.nextInt(formulaTokens.count)]
                    }
                    sheet.root.grid?.cells[idx].text = expr
                    sheet.root.grid?.cells[idx].type = 6
                } else {
                    // Adversarial program cell (`0...5`: data, code, vardef, viewh, varuse, viewv)
                    let cellType = UInt8(rng.nextInt(6))
                    sheet.root.grid?.cells[idx].type = cellType
                    if cellType == 1 {
                        sheet.root.grid?.cells[idx].text = programOps[rng.nextInt(programOps.count)]
                    } else if cellType == 2 || cellType == 4 {
                        sheet.root.grid?.cells[idx].text = "v\(rng.nextInt(4))"
                    } else {
                        let vals = ["0", "-9223372036854775808", "1e308", "-Infinity", "NaN", "5", "text", ""]
                        sheet.root.grid?.cells[idx].text = vals[rng.nextInt(vals.count)]
                    }
                }
            }

            let eval1 = TreeSheetsFormulas.evaluateAll(in: sheet)
            let eval2 = TreeSheetsFormulas.evaluateAll(in: sheet)
            XCTAssertEqual(eval1, eval2, "Formula evaluation must be 100% deterministic")

            for (path, val) in eval1 where val.hasPrefix("#") {
                let validErrorCodes: Set<String> = ["#ERROR!", "#CYCLE!", "#DIV/0!", "#VALUE!", "#NAME?", "#NUM!", "#N/A"]
                if let cell = sheet.cell(at: path), cell.type == 6, !cell.text.hasPrefix("='#") {
                    XCTAssertTrue(validErrorCodes.contains(val), "Unexpected formula error token: \(val)")
                }
            }

            var progSheet = sheet
            let progRes = TreeSheetsProgram.evaluate(in: &progSheet)
            if !progRes.error.isEmpty {
                XCTAssertNotNil(progRes.failedPath)
            }
        }
    }

    // MARK: - 5. `TreeSheetsRichText`, `TreeSheetsNodeContent` & `TreeSheetsPrinting` 500+ Boundary Fuzz

    func testRichTextNodeContentAndPrinting500BoundaryInputsNeverCrash() throws {
        var rng = SplitMix64(seed: 0x2026_1215_0007_0005)
        let samplePieces = [
            "Hello", "项目🦊", "👨‍👩‍👧‍👦", "<!-- treesheets-ts:node/1 {\"id\":\"invalid\",\"body\":99999999999999999999} -->\n",
            "<!-- treesheets-ts:node/1 {\"id\":\"12345678-1234-1234-1234-123456789abc\",\"body\":0} -->\nnote\n<!-- treesheets-ts:body/0 -->\nmd",
            "\n<!-- treesheets-ts:body/0 -->\n", "\0\r\n\t", "https://example.com"
        ]
        let extremeOffsets = [Int.min, -100, -1, 0, 1, 2, 5, 100, Int(Int32.max), Int.max]

        var cell = Cell(text: "Initial 项目🦊 text")
        for _ in 0..<500 {
            let s = extremeOffsets[rng.nextInt(extremeOffsets.count)]
            let e = extremeOffsets[rng.nextInt(extremeOffsets.count)]
            let piece = samplePieces[rng.nextInt(samplePieces.count)]

            switch rng.nextInt(5) {
            case 0:
                TreeSheetsRichText.replaceText(&cell, start: s, length: e, inserted: piece, typing: rng.nextBool())
            case 1:
                TreeSheetsRichText.updateText(&cell, next: piece, caret: Caret(start: s, end: e, backward: rng.nextBool()))
            case 2:
                TreeSheetsRichText.formatRange(&cell, start: s, end: e) { run in
                    run.style ^= 1
                    run.color = 0x112233
                }
            case 3:
                TreeSheetsRichText.setLinkAtCaret(
                    &cell,
                    caret: Caret(start: s, end: e, backward: false),
                    target: rng.nextBool() ? piece : "",
                    internalLink: rng.nextBool()
                )
            default:
                var noteCell = Cell()
                TreeSheetsNodeContent.decodeNote(into: &noteCell, rawNote: piece)
                let encoded = TreeSheetsNodeContent.encodeNote(noteCell)
                var roundTripped = Cell()
                TreeSheetsNodeContent.decodeNote(into: &roundTripped, rawNote: encoded)
                XCTAssertEqual(roundTripped.note, noteCell.note)
                XCTAssertEqual(roundTripped.markdown, noteCell.markdown)
                XCTAssertEqual(roundTripped.nodeId, noteCell.nodeId)
            }
        }

        // `TreeSheetsPrinting` NaN / Infinity / oversize margin rejection
        for badMargin in [-1.0, Double.nan, Double.infinity, 500.0] {
            let badSettings = PrintSettings(paper: .a4, landscape: false, marginMM: badMargin, scaleWidthPixels: 0)
            XCTAssertThrowsError(try TreeSheetsPrinting.printPage(svg: "<g/>", width: 200, height: 200, settings: badSettings))
        }
        XCTAssertThrowsError(try TreeSheetsPrinting.printHTML(PrintPage(width: .nan, height: 100, svg: "")))
        XCTAssertThrowsError(try TreeSheetsPrinting.printHTML(PrintPage(width: -10, height: 100, svg: "")))
    }
}
