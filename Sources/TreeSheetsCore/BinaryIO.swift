import Foundation
import zlib

/// Binary stream reader matching `Reader` in `binary.ts`.
public final class CTSReader {
    public let bytes: [UInt8]
    public var pos: Int = 0

    public init(_ data: Data) {
        self.bytes = [UInt8](data)
    }

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var remaining: Int {
        max(0, bytes.count - pos)
    }

    public func hasPrefix(_ prefix: [UInt8]) -> Bool {
        guard pos >= 0, remaining >= prefix.count else { return false }
        for i in 0..<prefix.count {
            if bytes[pos + i] != prefix[i] {
                return false
            }
        }
        return true
    }

    @discardableResult
    public func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard pos >= 0, n >= 0, n <= remaining else {
            throw TreeSheetsError.corruptedFile("File corrupted!")
        }
        let (nextPos, overflow) = pos.addingReportingOverflow(n)
        guard !overflow, nextPos <= bytes.count else {
            throw TreeSheetsError.corruptedFile("File corrupted!")
        }
        let start = pos
        pos = nextPos
        return bytes[start..<nextPos]
    }

    public func takeData(_ n: Int) throws -> Data {
        Data(try take(n))
    }

    public func u8() throws -> UInt8 {
        guard pos >= 0, pos < bytes.count else {
            throw TreeSheetsError.corruptedFile("File corrupted!")
        }
        let value = bytes[pos]
        pos += 1
        return value
    }

    public func u32(bigEndian: Bool = false) throws -> UInt32 {
        let slice = try take(4)
        let i = slice.startIndex
        if bigEndian {
            return (UInt32(bytes[i]) << 24)
                | (UInt32(bytes[i + 1]) << 16)
                | (UInt32(bytes[i + 2]) << 8)
                | UInt32(bytes[i + 3])
        } else {
            return UInt32(bytes[i])
                | (UInt32(bytes[i + 1]) << 8)
                | (UInt32(bytes[i + 2]) << 16)
                | (UInt32(bytes[i + 3]) << 24)
        }
    }

    public func i32() throws -> Int32 {
        Int32(bitPattern: try u32(bigEndian: false))
    }

    public func i64() throws -> Int64 {
        let slice = try take(8)
        let i = slice.startIndex
        let raw = UInt64(bytes[i])
            | (UInt64(bytes[i + 1]) << 8)
            | (UInt64(bytes[i + 2]) << 16)
            | (UInt64(bytes[i + 3]) << 24)
            | (UInt64(bytes[i + 4]) << 32)
            | (UInt64(bytes[i + 5]) << 40)
            | (UInt64(bytes[i + 6]) << 48)
            | (UInt64(bytes[i + 7]) << 56)
        return Int64(bitPattern: raw)
    }

    public func text() throws -> String {
        let byteCount = Int(try u32())
        let slice = try take(byteCount)
        return String(decoding: slice, as: UTF8.self)
    }

    /// Reads wxDataStream's big-endian 80-bit Apple/IEEE extended precision float.
    public func extended() throws -> Double {
        let slice = try take(10)
        let i = slice.startIndex
        let raw = (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
        let negative = (raw & 0x8000) != 0
        let exponent = Int(raw & 0x7fff)
        let sig = (UInt64(bytes[i + 2]) << 56)
            | (UInt64(bytes[i + 3]) << 48)
            | (UInt64(bytes[i + 4]) << 40)
            | (UInt64(bytes[i + 5]) << 32)
            | (UInt64(bytes[i + 6]) << 24)
            | (UInt64(bytes[i + 7]) << 16)
            | (UInt64(bytes[i + 8]) << 8)
            | UInt64(bytes[i + 9])

        if exponent == 0 && sig == 0 {
            return negative ? -0.0 : 0.0
        }
        if exponent == 0x7fff {
            let fraction = sig & 0x7fffffffffffffff
            if fraction == 0 {
                return negative ? -Double.infinity : Double.infinity
            }
            return Double.nan
        }

        let effectiveExponent = (exponent == 0) ? (1 - 16383 - 63) : (exponent - 16383 - 63)
        let magnitude = Foundation.scalbn(Double(sig), effectiveExponent)
        return negative ? -magnitude : magnitude
    }
}

/// Binary stream writer matching `Writer` in `binary.ts`.
public final class CTSWriter {
    private var buffer: [UInt8] = []

    public init(capacity: Int = 512) {
        buffer.reserveCapacity(capacity)
    }

    public var length: Int {
        buffer.count
    }

    public func raw(_ data: Data) {
        buffer.append(contentsOf: data)
    }

    public func raw(_ bytes: [UInt8]) {
        buffer.append(contentsOf: bytes)
    }

    public func raw(_ slice: ArraySlice<UInt8>) {
        buffer.append(contentsOf: slice)
    }

    public func u8(_ value: UInt8) {
        buffer.append(value)
    }

    public func u32(_ value: UInt32) {
        buffer.append(UInt8(truncatingIfNeeded: value))
        buffer.append(UInt8(truncatingIfNeeded: value >> 8))
        buffer.append(UInt8(truncatingIfNeeded: value >> 16))
        buffer.append(UInt8(truncatingIfNeeded: value >> 24))
    }

    public func i32(_ value: Int32) {
        u32(UInt32(bitPattern: value))
    }

    public func i64(_ value: Int64) {
        let raw = UInt64(bitPattern: value)
        buffer.append(UInt8(truncatingIfNeeded: raw))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 8))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 16))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 24))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 32))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 40))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 48))
        buffer.append(UInt8(truncatingIfNeeded: raw >> 56))
    }

    public func text(_ string: String) {
        let utf8 = Array(string.utf8)
        let cappedCount = min(utf8.count, Int(UInt32.max))
        u32(UInt32(cappedCount))
        buffer.append(contentsOf: utf8.prefix(cappedCount))
    }

    /// Writes wxDataStream's big-endian 80-bit Apple/IEEE extended precision float (normal & subnormal safe).
    public func extended(_ value: Double) throws {
        guard value.isFinite, value > 0 else {
            throw TreeSheetsError.corruptedFile("Invalid image display scale.")
        }
        let (frac, exp2) = Foundation.frexp(value)
        // `value == frac * 2^exp2` with `0.5 <= frac < 1.0`, so `1.0 <= frac * 2.0 < 2.0` at exponent `exp2 - 1`.
        let e = exp2 - 1
        let rawBiased = e + 16383
        guard rawBiased >= 1, rawBiased < 0x7fff else {
            throw TreeSheetsError.corruptedFile("Invalid image display scale.")
        }
        let biasedExp = UInt16(rawBiased)
        let scaledSig = Foundation.scalbn(frac, 64) // `frac * 2^64` in `[2^63, 2^64)`
        let sig: UInt64
        if scaledSig >= 18446744073709551616.0 { // 2^64 rounding guard
            sig = UInt64.max
        } else {
            sig = max(UInt64(1) << 63, UInt64(scaledSig))
        }

        buffer.append(UInt8(truncatingIfNeeded: biasedExp >> 8))
        buffer.append(UInt8(truncatingIfNeeded: biasedExp))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 56))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 48))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 40))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 32))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 24))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 16))
        buffer.append(UInt8(truncatingIfNeeded: sig >> 8))
        buffer.append(UInt8(truncatingIfNeeded: sig))
    }

    public func data() -> Data {
        Data(buffer)
    }

    public func bytes() -> [UInt8] {
        buffer
    }
}

/// RFC 1950 zlib stream compression and decompression matching `fflate.zlibSync` / `unzlibSync`.
public enum CTSZlib {
    /// Maximum decompressed `.cts` payload size (256 MiB) guarding against zip-bomb OOM crashes.
    public static let maxInflatedBytes: Int = 256 * 1024 * 1024

    public static func inflate(_ compressed: Data, maxOutputBytes: Int = maxInflatedBytes) throws -> Data {
        try inflate([UInt8](compressed), maxOutputBytes: maxOutputBytes)
    }

    public static func inflate(_ compressed: [UInt8], maxOutputBytes: Int = maxInflatedBytes) throws -> Data {
        guard !compressed.isEmpty, maxOutputBytes > 0 else {
            throw TreeSheetsError.corruptedFile("File corrupted!")
        }

        var stream = z_stream()
        let initStatus = inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw TreeSheetsError.corruptedFile("Failed to initialize zlib decoder.")
        }
        defer {
            inflateEnd(&stream)
        }

        let chunkSize = 64 * 1024
        let (estCap, capOverflow) = compressed.count.multipliedReportingOverflow(by: 4)
        let initialCap = min(16 * 1024 * 1024, max(chunkSize, capOverflow ? (16 * 1024 * 1024) : estCap))
        var output = Data(capacity: min(initialCap, maxOutputBytes))
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        var finished = false
        try compressed.withUnsafeBufferPointer { srcBuf in
            var inputOffset = 0
            while !finished {
                if stream.avail_in == 0 && inputOffset < srcBuf.count {
                    let feed = min(srcBuf.count - inputOffset, Int(UInt32.max))
                    stream.next_in = UnsafeMutablePointer(mutating: srcBuf.baseAddress!.advanced(by: inputOffset))
                    stream.avail_in = uInt(feed)
                    inputOffset += feed
                }

                let status: Int32 = chunk.withUnsafeMutableBufferPointer { dstBuf in
                    stream.next_out = dstBuf.baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    let (nextSize, sizeOverflow) = output.count.addingReportingOverflow(produced)
                    if sizeOverflow || nextSize > maxOutputBytes {
                        throw TreeSheetsError.corruptedFile("Decompressed CTS payload exceeds maximum size.")
                    }
                    output.append(&chunk, count: produced)
                }

                if status == Z_STREAM_END {
                    finished = true
                } else if status == Z_OK || status == Z_BUF_ERROR {
                    if produced == 0 && stream.avail_in == 0 && inputOffset >= srcBuf.count {
                        throw TreeSheetsError.corruptedFile("Truncated zlib stream.")
                    }
                } else {
                    throw TreeSheetsError.corruptedFile("Corrupted zlib stream (code \(status)).")
                }
            }
        }

        return output
    }

    public static func deflate(_ uncompressed: Data, level: Int32 = 9) throws -> Data {
        try deflate([UInt8](uncompressed), level: level)
    }

    public static func deflate(_ uncompressed: [UInt8], level: Int32 = 9) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit_(&stream, level, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw TreeSheetsError.corruptedFile("Failed to initialize zlib encoder.")
        }
        defer {
            deflateEnd(&stream)
        }

        let chunkSize = 64 * 1024
        let bound = Int(deflateBound(&stream, uLong(uncompressed.count)))
        var output = Data(capacity: max(64, bound))
        var chunk = [UInt8](repeating: 0, count: max(64, min(chunkSize, max(64, bound))))

        try uncompressed.withUnsafeBufferPointer { srcBuf in
            var inputOffset = 0
            var finished = false
            while !finished {
                if stream.avail_in == 0 && inputOffset < srcBuf.count {
                    let feed = min(srcBuf.count - inputOffset, Int(UInt32.max))
                    stream.next_in = UnsafeMutablePointer(mutating: srcBuf.baseAddress!.advanced(by: inputOffset))
                    stream.avail_in = uInt(feed)
                    inputOffset += feed
                }

                let flush: Int32 = (inputOffset >= srcBuf.count) ? Z_FINISH : Z_NO_FLUSH
                let outCap = chunk.count
                let status: Int32 = chunk.withUnsafeMutableBufferPointer { dstBuf in
                    stream.next_out = dstBuf.baseAddress
                    stream.avail_out = uInt(outCap)
                    return zlib.deflate(&stream, flush)
                }

                let produced = outCap - Int(stream.avail_out)
                if produced > 0 {
                    output.append(&chunk, count: produced)
                }

                if status == Z_STREAM_END {
                    finished = true
                } else if status != Z_OK && status != Z_BUF_ERROR {
                    throw TreeSheetsError.corruptedFile("Failed to compress CTS data (code \(status)).")
                }
            }
        }

        return output
    }
}

/// Crash-proof GNU Gettext `.mo` binary catalog parser using checked integer arithmetic and strict bounds verification.
public enum TreeSheetsMOParser {
    public static func parse(_ data: Data) -> [String: String]? {
        guard data.count >= 28 else { return nil }
        let bytes = [UInt8](data)

        func u32LE(_ offset: Int) -> UInt32? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(4)
            guard !overflow, end <= bytes.count else { return nil }
            return UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }

        func u32BE(_ offset: Int) -> UInt32? {
            guard offset >= 0 else { return nil }
            let (end, overflow) = offset.addingReportingOverflow(4)
            guard !overflow, end <= bytes.count else { return nil }
            return (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }

        guard let magicLE = u32LE(0), let magicBE = u32BE(0) else { return nil }
        let isLE: Bool
        if magicLE == 0x950412de {
            isLE = true
        } else if magicBE == 0x950412de {
            isLE = false
        } else {
            return nil
        }

        func getInt(_ pos: Int) -> Int? {
            guard let raw = isLE ? u32LE(pos) : u32BE(pos) else { return nil }
            return Int(exactly: raw)
        }

        // Major format revision (upper 16 bits of word at offset 4) must be 0 or 1 per GNU gettext spec.
        if let revRaw = isLE ? u32LE(4) : u32BE(4), (revRaw >> 16) > 1 {
            return nil
        }

        guard let count = getInt(8),
              let originalsOffset = getInt(12),
              let translationsOffset = getInt(16),
              count >= 0,
              originalsOffset >= 0,
              translationsOffset >= 0 else {
            return nil
        }

        let (tableByteLen, mulOverflow) = count.multipliedReportingOverflow(by: 8)
        guard !mulOverflow else { return nil }
        let (origEnd, origOverflow) = originalsOffset.addingReportingOverflow(tableByteLen)
        let (transEnd, transOverflow) = translationsOffset.addingReportingOverflow(tableByteLen)
        guard !origOverflow, !transOverflow,
              origEnd <= bytes.count,
              transEnd <= bytes.count else {
            return nil
        }

        func readEntry(_ tableEntryOffset: Int) -> String? {
            let (offsetPos, posOverflow) = tableEntryOffset.addingReportingOverflow(4)
            guard !posOverflow,
                  let length = getInt(tableEntryOffset),
                  let offset = getInt(offsetPos),
                  length >= 0,
                  offset >= 0 else {
                return nil
            }
            let (end, endOverflow) = offset.addingReportingOverflow(length)
            guard !endOverflow, end <= bytes.count else { return nil }
            let slice = bytes[offset..<end]
            let str = String(decoding: slice, as: UTF8.self)
            if let nulIdx = str.firstIndex(of: "\0") {
                return String(str[..<nulIdx])
            }
            return str
        }

        var catalog: [String: String] = [:]
        catalog.reserveCapacity(min(count, 16_384))
        for i in 0..<count {
            let (entryDelta, deltaOverflow) = i.multipliedReportingOverflow(by: 8)
            guard !deltaOverflow else { return nil }
            let (oPos, oOverflow) = originalsOffset.addingReportingOverflow(entryDelta)
            let (tPos, tOverflow) = translationsOffset.addingReportingOverflow(entryDelta)
            guard !oOverflow, !tOverflow else { return nil }
            guard let orig = readEntry(oPos),
                  !orig.isEmpty,
                  let trans = readEntry(tPos),
                  !trans.isEmpty else {
                continue
            }
            catalog[orig] = trans
        }
        return catalog
    }
}
