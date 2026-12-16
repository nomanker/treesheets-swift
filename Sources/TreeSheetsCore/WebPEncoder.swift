import Foundation

/// Pure-Swift RFC 9649 `VP8L` Lossless WebP encoder for `A_EXPIMAGE` (`upstream/src/document.h:2103-2117`).
/// Produces standard `RIFF....WEBPVP8L` lossless WebP files with LZ77 horizontal/vertical matching
/// and length-limited canonical Huffman coding, decodable natively by macOS `ImageIO` (`CGImageSource`),
/// Safari, Chrome, and `libwebp`.
public enum TreeSheetsWebPEncoder {
    public enum EncodingError: Error, LocalizedError {
        case invalidDimensions
        case invalidBufferSize

        public var errorDescription: String? {
            switch self {
            case .invalidDimensions:
                return "WebP dimensions must be between 1 and 16384 pixels."
            case .invalidBufferSize:
                return "RGBA pixel buffer size does not match width * height * 4."
            }
        }
    }

    private struct BitWriter {
        var bytes: [UInt8] = []
        private var acc: UInt64 = 0
        private var bitCount: Int = 0

        mutating func write(_ value: UInt32, bits: Int) {
            guard bits > 0 else { return }
            let mask: UInt64 = (UInt64(1) << UInt64(bits)) - 1
            acc |= (UInt64(value) & mask) << UInt64(bitCount)
            bitCount += bits
            while bitCount >= 8 {
                bytes.append(UInt8(acc & 0xFF))
                acc >>= 8
                bitCount -= 8
            }
        }

        mutating func flush() {
            if bitCount > 0 {
                bytes.append(UInt8(acc & 0xFF))
                acc = 0
                bitCount = 0
            }
        }
    }

    private struct PrefixCode {
        let alphabetSize: Int
        let lengths: [Int]
        let reversedCodes: [UInt32]
        let isSimple: Bool
        let simpleSymbols: [Int]
    }

    private enum Token {
        case literal(r: UInt8, g: UInt8, b: UInt8, a: UInt8)
        case match(lengthPrefix: Int, extraBits: Int, extraVal: UInt32, distanceSymbol: Int)
    }

    /// RFC 9649 Section 4.1 `kCodeLengthCodeOrder` (note symbol `16` sits between `5` and `6`!).
    private static let codeLengthOrder: [Int] = [
        17, 18, 0, 1, 2, 3, 4, 5, 16, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
    ]

    /// Encodes straight (unpremultiplied) 8-bit RGBA pixels into a lossless `VP8L` WebP container.
    public static func encodeLosslessWebP(rgba: [UInt8], width: Int, height: Int) throws -> Data {
        guard width >= 1, width <= 16384, height >= 1, height <= 16384 else {
            throw EncodingError.invalidDimensions
        }
        let pixelCount = width * height
        guard rgba.count == pixelCount * 4 else {
            throw EncodingError.invalidBufferSize
        }

        // Pack pixels into UInt32 for fast horizontal/vertical equality comparisons.
        var pixels = [UInt32](repeating: 0, count: pixelCount)
        var alphaUsed = false
        for i in 0..<pixelCount {
            let base = i * 4
            let r = UInt32(rgba[base])
            let g = UInt32(rgba[base + 1])
            let b = UInt32(rgba[base + 2])
            let a = UInt32(rgba[base + 3])
            if a < 255 {
                alphaUsed = true
            }
            pixels[i] = r | (g << 8) | (b << 16) | (a << 24)
        }

        // Pass 1: LZ77 tokenization using VP8L 2D distance codes 1 (above, sym 0) and 2 (left, sym 1).
        var tokens: [Token] = []
        tokens.reserveCapacity(pixelCount / 2 + 16)
        var greenFreq = [Int](repeating: 0, count: 280)
        var redFreq = [Int](repeating: 0, count: 256)
        var blueFreq = [Int](repeating: 0, count: 256)
        var alphaFreq = [Int](repeating: 0, count: 256)
        var distFreq = [Int](repeating: 0, count: 40)

        var pos = 0
        while pos < pixelCount {
            let maxLen = min(4096, pixelCount - pos)
            var bestLen = 0
            var bestDistSym = 0

            // Distance symbol 1 -> VP8L distance_code 2 -> (dx=1, dy=0) -> 1 pixel left
            if pos >= 1 && maxLen >= 2 {
                let target = pixels[pos - 1]
                var len = 0
                while len < maxLen && pixels[pos + len] == target {
                    len += 1
                }
                if len >= 2 {
                    bestLen = len
                    bestDistSym = 1
                }
            }

            // Distance symbol 0 -> VP8L distance_code 1 -> (dx=0, dy=1) -> 1 row above
            if pos >= width && maxLen >= 2 && bestLen < maxLen {
                var len = 0
                while len < maxLen && pixels[pos + len] == pixels[pos + len - width] {
                    len += 1
                }
                if len > bestLen && len >= 2 {
                    bestLen = len
                    bestDistSym = 0
                }
            }

            if bestLen >= 2 {
                let (prefix, extraBits, extraVal) = encodeLength(bestLen)
                tokens.append(.match(
                    lengthPrefix: prefix,
                    extraBits: extraBits,
                    extraVal: extraVal,
                    distanceSymbol: bestDistSym
                ))
                greenFreq[256 + prefix] += 1
                distFreq[bestDistSym] += 1
                pos += bestLen
            } else {
                let p = pixels[pos]
                let r = UInt8(p & 0xFF)
                let g = UInt8((p >> 8) & 0xFF)
                let b = UInt8((p >> 16) & 0xFF)
                let a = UInt8((p >> 24) & 0xFF)
                tokens.append(.literal(r: r, g: g, b: b, a: a))
                greenFreq[Int(g)] += 1
                redFreq[Int(r)] += 1
                blueFreq[Int(b)] += 1
                alphaFreq[Int(a)] += 1
                pos += 1
            }
        }

        // Pass 2: Build canonical prefix codes for all 5 VP8L alphabets.
        let greenCode = buildPrefixCode(frequencies: greenFreq, maxBits: 15)
        let redCode = buildPrefixCode(frequencies: redFreq, maxBits: 15)
        let blueCode = buildPrefixCode(frequencies: blueFreq, maxBits: 15)
        let alphaCode = buildPrefixCode(frequencies: alphaFreq, maxBits: 15)
        let distCode = buildPrefixCode(frequencies: distFreq, maxBits: 15)

        // Pass 3: Write VP8L bitstream.
        var writer = BitWriter()
        writer.bytes.reserveCapacity(max(64, tokens.count * 2))

        // VP8L signature + 32-bit image header
        writer.write(0x2F, bits: 8)
        writer.write(UInt32(width - 1), bits: 14)
        writer.write(UInt32(height - 1), bits: 14)
        writer.write(alphaUsed ? 1 : 0, bits: 1)
        writer.write(0, bits: 3) // version_number = 0

        // No transforms, no color cache, no meta prefix codes
        writer.write(0, bits: 1)
        writer.write(0, bits: 1)
        writer.write(0, bits: 1)

        writePrefixCode(greenCode, to: &writer)
        writePrefixCode(redCode, to: &writer)
        writePrefixCode(blueCode, to: &writer)
        writePrefixCode(alphaCode, to: &writer)
        writePrefixCode(distCode, to: &writer)

        for token in tokens {
            switch token {
            case .literal(let r, let g, let b, let a):
                let gi = Int(g)
                let ri = Int(r)
                let bi = Int(b)
                let ai = Int(a)
                writer.write(greenCode.reversedCodes[gi], bits: greenCode.lengths[gi])
                writer.write(redCode.reversedCodes[ri], bits: redCode.lengths[ri])
                writer.write(blueCode.reversedCodes[bi], bits: blueCode.lengths[bi])
                writer.write(alphaCode.reversedCodes[ai], bits: alphaCode.lengths[ai])
            case .match(let lengthPrefix, let extraBits, let extraVal, let distanceSymbol):
                let gSym = 256 + lengthPrefix
                writer.write(greenCode.reversedCodes[gSym], bits: greenCode.lengths[gSym])
                if extraBits > 0 {
                    writer.write(extraVal, bits: extraBits)
                }
                writer.write(distCode.reversedCodes[distanceSymbol], bits: distCode.lengths[distanceSymbol])
            }
        }
        writer.flush()

        // Wrap VP8L payload in RIFF/WEBP container.
        let vp8lPayload = writer.bytes
        let padByteNeeded = (vp8lPayload.count & 1) == 1
        let riffBodySize = UInt32(4 + 8 + vp8lPayload.count + (padByteNeeded ? 1 : 0))
        let chunkSize = UInt32(vp8lPayload.count)

        var output = Data()
        output.reserveCapacity(12 + 8 + vp8lPayload.count + (padByteNeeded ? 1 : 0))
        output.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(riffBodySize, to: &output)
        output.append(contentsOf: [0x57, 0x45, 0x42, 0x50]) // "WEBP"
        output.append(contentsOf: [0x56, 0x50, 0x38, 0x4C]) // "VP8L"
        appendUInt32LE(chunkSize, to: &output)
        output.append(contentsOf: vp8lPayload)
        if padByteNeeded {
            output.append(0x00)
        }
        return output
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private static func encodeLength(_ length: Int) -> (prefix: Int, extraBits: Int, extraVal: UInt32) {
        if length <= 4 {
            return (length - 1, 0, 0)
        }
        let v = length - 1
        let msb = (Int.bitWidth - 1) - v.leadingZeroBitCount
        let extraBits = msb - 1
        let secondBit = (v >> extraBits) & 1
        let prefix = 2 + 2 * extraBits + secondBit
        let extraVal = UInt32(v & ((1 << extraBits) - 1))
        return (prefix, extraBits, extraVal)
    }

    private static func reverseBits(_ code: UInt32, length: Int) -> UInt32 {
        var c = code
        var r: UInt32 = 0
        for _ in 0..<length {
            r = (r << 1) | (c & 1)
            c >>= 1
        }
        return r
    }

    private static func buildPrefixCode(frequencies: [Int], maxBits: Int) -> PrefixCode {
        let n = frequencies.count
        var active: [Int] = []
        active.reserveCapacity(n)
        for s in 0..<n where frequencies[s] > 0 {
            active.append(s)
        }

        if active.isEmpty {
            return PrefixCode(
                alphabetSize: n,
                lengths: [Int](repeating: 0, count: n),
                reversedCodes: [UInt32](repeating: 0, count: n),
                isSimple: true,
                simpleSymbols: [0]
            )
        }

        if active.count == 1 && active[0] < 256 {
            return PrefixCode(
                alphabetSize: n,
                lengths: [Int](repeating: 0, count: n),
                reversedCodes: [UInt32](repeating: 0, count: n),
                isSimple: true,
                simpleSymbols: [active[0]]
            )
        }

        if active.count == 2 && active[0] < 256 && active[1] < 256 {
            var lengths = [Int](repeating: 0, count: n)
            var codes = [UInt32](repeating: 0, count: n)
            lengths[active[0]] = 1
            lengths[active[1]] = 1
            codes[active[0]] = 0
            codes[active[1]] = 1
            return PrefixCode(
                alphabetSize: n,
                lengths: lengths,
                reversedCodes: codes,
                isSimple: true,
                simpleSymbols: [active[0], active[1]]
            )
        }

        // Ensure at least 2 symbols for a valid normal Huffman tree (in case a single symbol >= 256 appeared).
        var freqs = frequencies
        if active.count == 1 {
            let fallbackSym = (active[0] == 0) ? 1 : 0
            freqs[fallbackSym] = 1
            active.append(fallbackSym)
            active.sort()
        }

        let lengths = computeLengthLimitedHuffmanLengths(frequencies: freqs, activeSymbols: active, maxBits: maxBits)
        let reversedCodes = buildCanonicalReversedCodes(lengths: lengths, maxBits: maxBits)
        return PrefixCode(
            alphabetSize: n,
            lengths: lengths,
            reversedCodes: reversedCodes,
            isSimple: false,
            simpleSymbols: []
        )
    }

    private static func computeLengthLimitedHuffmanLengths(
        frequencies: [Int],
        activeSymbols: [Int],
        maxBits: Int
    ) -> [Int] {
        let n = frequencies.count
        var lengths = [Int](repeating: 0, count: n)
        guard activeSymbols.count >= 2 else {
            if let only = activeSymbols.first {
                lengths[only] = 1
            }
            return lengths
        }

        struct Node {
            var weight: Int
            var symbol: Int
            var left: Int
            var right: Int
        }

        var nodes: [Node] = []
        nodes.reserveCapacity(activeSymbols.count * 2)
        var pool: [Int] = []
        pool.reserveCapacity(activeSymbols.count)
        for s in activeSymbols {
            let idx = nodes.count
            nodes.append(Node(weight: frequencies[s], symbol: s, left: -1, right: -1))
            pool.append(idx)
        }

        func popMin() -> Int {
            var bestPos = 0
            var bestWeight = nodes[pool[0]].weight
            for i in 1..<pool.count {
                let w = nodes[pool[i]].weight
                if w < bestWeight {
                    bestWeight = w
                    bestPos = i
                }
            }
            return pool.remove(at: bestPos)
        }

        while pool.count > 1 {
            let a = popMin()
            let b = popMin()
            let parentIdx = nodes.count
            nodes.append(Node(weight: nodes[a].weight + nodes[b].weight, symbol: -1, left: a, right: b))
            pool.append(parentIdx)
        }

        func assignDepth(_ nodeIdx: Int, depth: Int) {
            let node = nodes[nodeIdx]
            if node.symbol >= 0 {
                lengths[node.symbol] = max(1, depth)
            } else {
                assignDepth(node.left, depth: depth + 1)
                assignDepth(node.right, depth: depth + 1)
            }
        }
        assignDepth(pool[0], depth: 0)

        // Clamp to maxBits and rebalance Kraft sum to exactly 1 << maxBits.
        var clamped = false
        for s in activeSymbols where lengths[s] > maxBits {
            lengths[s] = maxBits
            clamped = true
        }
        if clamped {
            let target = 1 << maxBits
            var kraft = 0
            for s in activeSymbols {
                kraft += 1 << (maxBits - lengths[s])
            }
            while kraft > target {
                var candidate: Int? = nil
                for s in activeSymbols where lengths[s] < maxBits {
                    if let cur = candidate {
                        if lengths[s] > lengths[cur] {
                            candidate = s
                        }
                    } else {
                        candidate = s
                    }
                }
                guard let sym = candidate else { break }
                lengths[sym] += 1
                kraft -= 1 << (maxBits - lengths[sym])
            }
            while kraft < target {
                var candidate: Int? = nil
                for s in activeSymbols where lengths[s] > 1 {
                    let gain = 1 << (maxBits - lengths[s])
                    if kraft + gain <= target {
                        if let cur = candidate {
                            if lengths[s] < lengths[cur] {
                                candidate = s
                            }
                        } else {
                            candidate = s
                        }
                    }
                }
                guard let sym = candidate else { break }
                kraft += 1 << (maxBits - lengths[sym])
                lengths[sym] -= 1
            }
        }

        return lengths
    }

    private static func buildCanonicalReversedCodes(lengths: [Int], maxBits: Int) -> [UInt32] {
        var blCount = [Int](repeating: 0, count: maxBits + 1)
        for l in lengths where l > 0 {
            blCount[l] += 1
        }
        var nextCode = [UInt32](repeating: 0, count: maxBits + 1)
        var code: UInt32 = 0
        for bits in 1...maxBits {
            code = (code + UInt32(blCount[bits - 1])) << 1
            nextCode[bits] = code
        }
        var reversed = [UInt32](repeating: 0, count: lengths.count)
        for sym in 0..<lengths.count {
            let l = lengths[sym]
            if l > 0 {
                let c = nextCode[l]
                nextCode[l] += 1
                reversed[sym] = reverseBits(c, length: l)
            }
        }
        return reversed
    }

    private static func writePrefixCode(_ code: PrefixCode, to writer: inout BitWriter) {
        if code.isSimple {
            writer.write(1, bits: 1) // is_simple_code = 1
            if code.simpleSymbols.count <= 1 {
                let s0 = code.simpleSymbols.first ?? 0
                writer.write(0, bits: 1) // num_symbols - 1 = 0
                if s0 <= 1 {
                    writer.write(0, bits: 1) // is_first_8bits = 0
                    writer.write(UInt32(s0), bits: 1)
                } else {
                    writer.write(1, bits: 1) // is_first_8bits = 1
                    writer.write(UInt32(s0), bits: 8)
                }
            } else {
                let s0 = code.simpleSymbols[0]
                let s1 = code.simpleSymbols[1]
                writer.write(1, bits: 1) // num_symbols - 1 = 1
                if s0 <= 1 {
                    writer.write(0, bits: 1)
                    writer.write(UInt32(s0), bits: 1)
                } else {
                    writer.write(1, bits: 1)
                    writer.write(UInt32(s0), bits: 8)
                }
                writer.write(UInt32(s1), bits: 8)
            }
            return
        }

        // Normal prefix code
        writer.write(0, bits: 1) // is_simple_code = 0

        // RLE-encode code.lengths using code-length symbols 0..18
        var clTokens: [(sym: Int, extraBits: Int, extraVal: UInt32)] = []
        clTokens.reserveCapacity(code.lengths.count)
        var clFreq = [Int](repeating: 0, count: 19)

        var i = 0
        while i < code.lengths.count {
            let len = code.lengths[i]
            if len == 0 {
                var run = 1
                while i + run < code.lengths.count && code.lengths[i + run] == 0 && run < 138 {
                    run += 1
                }
                if run >= 11 {
                    clTokens.append((18, 7, UInt32(run - 11)))
                    clFreq[18] += 1
                } else if run >= 3 {
                    clTokens.append((17, 3, UInt32(run - 3)))
                    clFreq[17] += 1
                } else {
                    for _ in 0..<run {
                        clTokens.append((0, 0, 0))
                        clFreq[0] += 1
                    }
                }
                i += run
            } else {
                clTokens.append((len, 0, 0))
                clFreq[len] += 1
                i += 1
            }
        }

        var activeCL = (0..<19).filter { clFreq[$0] > 0 }
        if activeCL.count == 1 {
            // Ensure >= 2 active symbols so the code-length Huffman tree is always Kraft-exact.
            let dummy = (activeCL[0] == 0) ? 1 : 0
            clFreq[dummy] = 1
            activeCL.append(dummy)
            activeCL.sort()
        }

        let clLengths = computeLengthLimitedHuffmanLengths(frequencies: clFreq, activeSymbols: activeCL, maxBits: 7)
        let clReversedCodes = buildCanonicalReversedCodes(lengths: clLengths, maxBits: 7)

        var numCL = 4
        for idx in (0..<codeLengthOrder.count).reversed() {
            if clLengths[codeLengthOrder[idx]] > 0 {
                numCL = max(4, idx + 1)
                break
            }
        }

        writer.write(UInt32(numCL - 4), bits: 4)
        for idx in 0..<numCL {
            writer.write(UInt32(clLengths[codeLengthOrder[idx]]), bits: 3)
        }
        writer.write(0, bits: 1) // use_max_symbol = 0 -> read full alphabetSize

        for tok in clTokens {
            writer.write(clReversedCodes[tok.sym], bits: clLengths[tok.sym])
            if tok.extraBits > 0 {
                writer.write(tok.extraVal, bits: tok.extraBits)
            }
        }
    }
}
