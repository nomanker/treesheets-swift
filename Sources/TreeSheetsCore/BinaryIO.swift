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
        bytes.count - pos
    }

    public func hasPrefix(_ prefix: [UInt8]) -> Bool {
        guard remaining >= prefix.count else { return false }
        for i in 0..<prefix.count {
            if bytes[pos + i] != prefix[i] {
                return false
            }
        }
        return true
    }

    @discardableResult
    public func take(_ n: Int) throws -> ArraySlice<UInt8> {
        guard n >= 0, n <= remaining else {
            throw TreeSheetsError.corruptedFile("File corrupted!")
        }
        let start = pos
        pos += n
        return bytes[start..<pos]
    }

    public func takeData(_ n: Int) throws -> Data {
        Data(try take(n))
    }

    public func u8() throws -> UInt8 {
        guard pos < bytes.count else {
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

        let magnitude = Foundation.scalbn(Double(sig), exponent - 16383 - 63)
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
        u32(UInt32(utf8.count))
        buffer.append(contentsOf: utf8)
    }

    /// Writes wxDataStream's big-endian 80-bit Apple/IEEE extended precision float.
    public func extended(_ value: Double) throws {
        guard value.isFinite, value > 0 else {
            throw TreeSheetsError.corruptedFile("Invalid image display scale.")
        }
        let e = value.exponent
        let biasedExp = UInt16(e + 16383)
        let sig = (UInt64(1) << 63) | (value.significand.significandBitPattern << 11)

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
    public static func inflate(_ compressed: Data) throws -> Data {
        try inflate([UInt8](compressed))
    }

    public static func inflate(_ compressed: [UInt8]) throws -> Data {
        guard !compressed.isEmpty else {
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
        var output = Data(capacity: max(chunkSize, compressed.count * 4))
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
