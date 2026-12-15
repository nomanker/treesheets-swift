import Foundation
import CoreFoundation

public struct WrappedLine: Hashable, Codable, Sendable {
    public var text: String
    public var start: Int

    public init(text: String, start: Int) {
        self.text = text
        self.start = start
    }
}

public enum TreeSheetsTextNavigation {
    // MARK: - East-Asian Width Data (Unicode Standard / get-east-asian-width parity)

    private static let fullwidthMin: UInt32 = 12288
    private static let fullwidthMax: UInt32 = 65510
    private static let fullwidthRanges: [UInt32] = [
        12288, 12288, 65281, 65376, 65504, 65510
    ]

    private static let wideMin: UInt32 = 4352
    private static let wideMax: UInt32 = 262141
    private static let wideFastStart: UInt32 = 12880
    private static let wideFastEnd: UInt32 = 42124
    private static let wideRanges: [UInt32] = [
        4352, 4447, 8986, 8987, 9001, 9002, 9193, 9196, 9200, 9200, 9203, 9203,
        9725, 9726, 9748, 9749, 9776, 9783, 9800, 9811, 9855, 9855, 9866, 9871,
        9875, 9875, 9889, 9889, 9898, 9899, 9917, 9918, 9924, 9925, 9934, 9934,
        9940, 9940, 9962, 9962, 9970, 9971, 9973, 9973, 9978, 9978, 9981, 9981,
        9989, 9989, 9994, 9995, 10024, 10024, 10060, 10060, 10062, 10062, 10067, 10069,
        10071, 10071, 10133, 10135, 10160, 10160, 10175, 10175, 11035, 11036, 11088, 11088,
        11093, 11093, 11904, 11929, 11931, 12019, 12032, 12245, 12272, 12287, 12289, 12350,
        12353, 12438, 12441, 12543, 12549, 12591, 12593, 12686, 12688, 12773, 12783, 12830,
        12832, 12871, 12880, 42124, 42128, 42182, 43360, 43388, 44032, 55203, 63744, 64255,
        65040, 65049, 65072, 65106, 65108, 65126, 65128, 65131, 94176, 94180, 94192, 94198,
        94208, 101594, 101631, 101664, 101760, 101874, 101888, 102801, 102816, 102866, 110576, 110579,
        110581, 110587, 110589, 110590, 110592, 110888, 110898, 110898, 110928, 110930, 110933, 110933,
        110948, 110952, 110960, 111355, 119552, 119638, 119648, 119670, 126980, 126980, 127183, 127183,
        127374, 127374, 127377, 127386, 127406, 127406, 127488, 127490, 127504, 127547, 127552, 127560,
        127568, 127569, 127584, 127589, 127744, 127776, 127789, 127797, 127799, 127868, 127870, 127891,
        127904, 127946, 127951, 127955, 127968, 127984, 127988, 127988, 127992, 128062, 128064, 128064,
        128066, 128252, 128255, 128317, 128331, 128334, 128336, 128359, 128378, 128378, 128405, 128406,
        128420, 128420, 128507, 128591, 128640, 128709, 128716, 128716, 128720, 128722, 128725, 128729,
        128732, 128735, 128747, 128748, 128756, 128764, 128986, 128986, 128992, 129003, 129008, 129008,
        129292, 129338, 129340, 129349, 129351, 129535, 129648, 129660, 129664, 129734, 129736, 129736,
        129740, 129757, 129759, 129771, 129775, 129786, 131072, 196605, 196608, 262141
    ]

    private static let ambiguousMin: UInt32 = 161
    private static let ambiguousMax: UInt32 = 1114109
    private static let ambiguousRanges: [UInt32] = [
        161, 161, 164, 164, 167, 168, 170, 170, 173, 174, 176, 180, 182, 186, 188, 191,
        198, 198, 208, 208, 215, 216, 222, 225, 230, 230, 232, 234, 236, 237, 240, 240,
        242, 243, 247, 250, 252, 252, 254, 254, 257, 257, 273, 273, 275, 275, 283, 283,
        294, 295, 299, 299, 305, 307, 312, 312, 319, 322, 324, 324, 328, 331, 333, 333,
        338, 339, 358, 359, 363, 363, 462, 462, 464, 464, 466, 466, 468, 468, 470, 470,
        472, 472, 474, 474, 476, 476, 593, 593, 609, 609, 708, 708, 711, 711, 713, 715,
        717, 717, 720, 720, 728, 731, 733, 733, 735, 735, 768, 879, 913, 929, 931, 937,
        945, 961, 963, 969, 1025, 1025, 1040, 1103, 1105, 1105, 8208, 8208, 8211, 8214, 8216, 8217,
        8220, 8221, 8224, 8226, 8228, 8231, 8240, 8240, 8242, 8243, 8245, 8245, 8251, 8251, 8254, 8254,
        8308, 8308, 8319, 8319, 8321, 8324, 8364, 8364, 8451, 8451, 8453, 8453, 8457, 8457, 8467, 8467,
        8470, 8470, 8481, 8482, 8486, 8486, 8491, 8491, 8531, 8532, 8539, 8542, 8544, 8555, 8560, 8569,
        8585, 8585, 8592, 8601, 8632, 8633, 8658, 8658, 8660, 8660, 8679, 8679, 8704, 8704, 8706, 8707,
        8711, 8712, 8715, 8715, 8719, 8719, 8721, 8721, 8725, 8725, 8730, 8730, 8733, 8736, 8739, 8739,
        8741, 8741, 8743, 8748, 8750, 8750, 8756, 8759, 8764, 8765, 8776, 8776, 8780, 8780, 8786, 8786,
        8800, 8801, 8804, 8807, 8810, 8811, 8814, 8815, 8834, 8835, 8838, 8839, 8853, 8853, 8857, 8857,
        8869, 8869, 8895, 8895, 8978, 8978, 9312, 9449, 9451, 9547, 9552, 9587, 9600, 9615, 9618, 9621,
        9632, 9633, 9635, 9641, 9650, 9651, 9654, 9655, 9660, 9661, 9664, 9665, 9670, 9672, 9675, 9675,
        9678, 9681, 9698, 9701, 9711, 9711, 9733, 9734, 9737, 9737, 9742, 9743, 9756, 9756, 9758, 9758,
        9792, 9792, 9794, 9794, 9824, 9825, 9827, 9829, 9831, 9834, 9836, 9837, 9839, 9839, 9886, 9887,
        9919, 9919, 9926, 9933, 9935, 9939, 9941, 9953, 9955, 9955, 9960, 9961, 9963, 9969, 9972, 9972,
        9974, 9977, 9979, 9980, 9982, 9983, 10045, 10045, 10102, 10111, 11094, 11097, 12872, 12879, 57344, 63743,
        65024, 65039, 65533, 65533, 127232, 127242, 127248, 127277, 127280, 127337, 127344, 127373, 127375, 127376,
        127387, 127404, 917760, 917999, 983040, 1048573, 1048576, 1114109
    ]

    private static func isInSortedPairRanges(_ ranges: [UInt32], _ codePoint: UInt32) -> Bool {
        var low = 0
        var high = (ranges.count / 2) - 1
        while low <= high {
            let mid = (low + high) >> 1
            let start = ranges[mid * 2]
            let end = ranges[mid * 2 + 1]
            if codePoint < start {
                high = mid - 1
            } else if codePoint > end {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }

    public static func eastAsianWidth(_ scalar: Unicode.Scalar, ambiguousAsWide: Bool = false) -> Int {
        eastAsianWidth(codePoint: scalar.value, ambiguousAsWide: ambiguousAsWide)
    }

    public static func eastAsianWidth(codePoint: UInt32, ambiguousAsWide: Bool = false) -> Int {
        if codePoint >= fullwidthMin && codePoint <= fullwidthMax && isInSortedPairRanges(fullwidthRanges, codePoint) {
            return 2
        }
        if codePoint >= wideFastStart && codePoint <= wideFastEnd {
            return 2
        }
        if codePoint >= wideMin && codePoint <= wideMax && isInSortedPairRanges(wideRanges, codePoint) {
            return 2
        }
        if ambiguousAsWide && codePoint >= ambiguousMin && codePoint <= ambiguousMax && isInSortedPairRanges(ambiguousRanges, codePoint) {
            return 2
        }
        return 1
    }

    // MARK: - UTF-16 <-> Unicode Scalar Offset Helpers

    @inline(__always)
    public static func isJSWhitespace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace || scalar.value == 0xfeff
    }

    @inline(__always)
    public static func isWordCharacter(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.value == 0x5f { return true } // '_'
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    /// Converts a UTF-16 code unit offset (as in `Caret` / `NSTextInputClient` / JS strings) to a Unicode scalar offset.
    public static func scalarOffset(in text: String, fromUTF16 utf16Offset: Int) -> Int {
        if utf16Offset <= 0 { return 0 }
        var seenUTF16 = 0
        var scalarIndex = 0
        for scalar in text.unicodeScalars {
            if seenUTF16 >= utf16Offset { break }
            seenUTF16 += scalar.utf16.count
            scalarIndex += 1
        }
        return scalarIndex
    }

    /// Converts a Unicode scalar offset to a UTF-16 code unit offset.
    public static func utf16Offset(in text: String, fromScalar scalarOffset: Int) -> Int {
        if scalarOffset <= 0 { return 0 }
        var remaining = scalarOffset
        var utf16Index = 0
        for scalar in text.unicodeScalars {
            if remaining <= 0 { break }
            utf16Index += scalar.utf16.count
            remaining -= 1
        }
        return utf16Index
    }

    public static func utf16Offset(in scalars: [Unicode.Scalar], fromScalar scalarOffset: Int) -> Int {
        let end = max(0, min(scalars.count, scalarOffset))
        var total = 0
        for i in 0..<end {
            total += scalars[i].utf16.count
        }
        return total
    }

    public static func trimTrailingWhitespace(_ scalars: ArraySlice<Unicode.Scalar>) -> String {
        var end = scalars.endIndex
        while end > scalars.startIndex && isJSWhitespace(scalars[scalars.index(before: end)]) {
            end = scalars.index(before: end)
        }
        var view = String.UnicodeScalarView()
        view.append(contentsOf: scalars[scalars.startIndex..<end])
        return String(view)
    }

    public static func string(from scalars: ArraySlice<Unicode.Scalar>) -> String {
        var view = String.UnicodeScalarView()
        view.reserveCapacity(scalars.count)
        view.append(contentsOf: scalars)
        return String(view)
    }

    // MARK: - Line Wrapping (UAX #14 + Grapheme Cluster Safe R035)

    /// Returns UTF-16 offsets where Unicode UAX #14 permits a line break.
    public static func lineBreakUTF16Positions(in text: String) -> Set<Int> {
        let utf16Len = text.utf16.count
        guard utf16Len > 0 else { return [] }
        var breaks = Set<Int>()
        let cfStr = text as CFString
        if let tokenizer = CFStringTokenizerCreate(
            kCFAllocatorDefault,
            cfStr,
            CFRange(location: 0, length: utf16Len),
            kCFStringTokenizerUnitLineBreak,
            nil
        ) {
            while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
                let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                if r.location != kCFNotFound {
                    if r.location > 0 {
                        breaks.insert(r.location)
                    }
                    breaks.insert(r.location + r.length)
                }
            }
        }
        breaks.insert(utf16Len)
        return breaks
    }

    public static func wrapLines(_ text: String, limit: Int) -> [WrappedLine] {
        let chars = Array(text.unicodeScalars)
        let allBelow1100 = chars.allSatisfy { $0.value <= 0x10ff }
        if Double(chars.count) <= Double(limit) / 2.0 || (chars.count <= limit && allBelow1100) {
            return [WrappedLine(text: text, start: 0)]
        }

        let breaks = lineBreakUTF16Positions(in: text)
        var offsets: [Int] = [0]
        offsets.reserveCapacity(chars.count + 1)
        for s in chars {
            offsets.append(offsets[offsets.count - 1] + s.utf16.count)
        }

        let hasNonASCII = chars.contains { $0.value > 0x7f }
        var boundaries: Set<Int>? = nil
        if hasNonASCII {
            var set = Set<Int>()
            set.reserveCapacity(chars.count + 1)
            var u = 0
            set.insert(0)
            for ch in text {
                u += ch.utf16.count
                set.insert(u)
            }
            boundaries = set
        }

        var result: [WrappedLine] = []
        var i = 0
        while i < chars.count {
            var end = i
            var count = 0
            var split = -1
            while end < chars.count {
                let code = chars[end].value
                count += code < 0x1100 ? 1 : eastAsianWidth(codePoint: code, ambiguousAsWide: false)
                if count > limit { break }
                end += 1
                let nextIsSpace = end < chars.count && isJSWhitespace(chars[end])
                if breaks.contains(offsets[end]) || nextIsSpace {
                    split = end
                }
            }

            var stop = (end == chars.count) ? end : max(i + 1, split > i ? split : end)
            if let boundaries, !boundaries.contains(offsets[stop]) {
                while stop > i && !boundaries.contains(offsets[stop]) {
                    stop -= 1
                }
                if stop == i {
                    repeat {
                        stop += 1
                    } while stop < offsets.count && !boundaries.contains(offsets[stop])
                }
            }

            var next = stop
            while next < chars.count && isJSWhitespace(chars[next]) {
                next += 1
            }

            let content: String
            if next < chars.count {
                let trimmed = trimTrailingWhitespace(chars[i..<stop])
                if trimmed.isEmpty {
                    // Match `text-navigation.ts:44` (`content = content.trimEnd() || chars[i]`):
                    // preserve the leading scalar if trimming stripped everything.
                    content = String(chars[i])
                } else {
                    content = trimmed
                }
            } else {
                content = string(from: chars[i..<chars.count])
            }
            result.append(WrappedLine(text: content, start: i))
            i = next
        }
        return result
    }

    // MARK: - Word Boundary & Caret Navigation

    /// TreeSheets treats ASCII punctuation as a separate word class (2), whitespace as (3), and '_' + letters/digits as (1).
    public static func wordClass(_ scalar: Unicode.Scalar) -> Int {
        if isJSWhitespace(scalar) { return 3 }
        let n = scalar.value
        if (n > 32 && n < 48)
            || (n > 57 && n < 65)
            || (n > 90 && n < 95)
            || n == 96
            || (n > 122 && n < 127) {
            return 2
        }
        return 1
    }

    public static func wordBoundary(in chars: [Unicode.Scalar], from: Int, dir: Int) -> Int {
        var pos = from
        var allowed = 3
        while pos + dir >= 0 && pos + dir <= chars.count {
            let kind = wordClass(chars[min(pos, pos + dir)])
            if pos == from {
                allowed = kind
            } else if kind > allowed && kind != -allowed {
                break
            } else if kind < allowed {
                allowed = -kind
            }
            pos += dir
        }
        return pos
    }

    /// Moves `caret` (UTF-16 offsets) according to `command`.
    /// Returns `false` when an unmodified vertical arrow steps past the first or last visual line (leaving inline edit mode).
    @discardableResult
    public static func moveCaret(
        in text: String,
        caret: inout Caret,
        command: String,
        width: Int,
        visualLines: (() -> [WrappedLine]?)? = nil
    ) -> Bool {
        let chars = Array(text.unicodeScalars)
        let length = chars.count
        let start = scalarOffset(in: text, fromUTF16: caret.start)
        let end = scalarOffset(in: text, fromUTF16: caret.end)

        func place(_ anchor: Int, _ focus: Int? = nil) {
            let f = focus ?? anchor
            caret.start = utf16Offset(in: chars, fromScalar: min(anchor, f))
            caret.end = utf16Offset(in: chars, fromScalar: max(anchor, f))
            caret.backward = f < anchor
        }

        if command == "SELECTALL" {
            place(0, length)
        } else if command == "CHOME" {
            place(0)
        } else if command == "CEND" {
            place(length)
        } else if command == "SHOME" {
            place(caret.backward ? end : start, 0)
        } else if command == "SEND" {
            place(caret.backward ? end : start, length)
        } else if command.hasSuffix("LEFT") || command.hasSuffix("RIGHT") {
            let dir = command.hasSuffix("LEFT") ? -1 : 1
            let extend = command.hasPrefix("S")
            let backward = (start == end) ? (dir < 0) : caret.backward
            let current = backward ? start : end
            let anchor = backward ? end : start
            let next: Int
            if command.hasPrefix("M") || command.hasPrefix("SC") {
                next = wordBoundary(in: chars, from: current, dir: dir)
            } else if !extend && start != end {
                next = dir < 0 ? start : end
            } else {
                next = max(0, min(length, current + dir))
            }
            place(extend ? anchor : next, next)
        } else {
            let resolvedLines = visualLines?()
            let lines = (resolvedLines?.isEmpty == false) ? resolvedLines! : wrapLines(text, limit: width)
            guard !lines.isEmpty else { return false }
            if command == "HOME" || command == "END" {
                let pos = command == "HOME" ? start : end
                if let index = lines.lastIndex(where: { $0.start <= pos }) {
                    let lineLen = command == "HOME" ? 0 : lines[index].text.unicodeScalars.count
                    place(lines[index].start + lineLen)
                }
            } else {
                let extend = command.hasPrefix("S")
                let focus = caret.backward ? start : end
                let anchor = caret.backward ? end : start
                let current = lines.lastIndex(where: { $0.start <= focus }) ?? 0
                let up = command.hasSuffix("UP")
                let targetIdx = current + (up ? -1 : 1)
                let target: WrappedLine? = (targetIdx >= 0 && targetIdx < lines.count) ? lines[targetIdx] : nil
                if target == nil && !extend {
                    return false
                }
                let next: Int
                if let target {
                    let targetLen = target.text.unicodeScalars.count
                    next = target.start + min(focus - lines[current].start, targetLen)
                } else {
                    next = up ? 0 : length
                }
                place(extend ? anchor : next, next)
            }
        }
        return true
    }

    /// Computes the Unicode scalar deletion range `(start, count)` for backspace/delete (including word deletion `R003`, `R031`).
    /// Returns `nil` when at the boundary with nothing to erase.
    public static func deletionScalarRange(
        in text: String,
        caret: Caret,
        before: Bool,
        word: Bool
    ) -> (start: Int, length: Int)? {
        let chars = Array(text.unicodeScalars)
        var start = scalarOffset(in: text, fromUTF16: caret.start)
        var end = scalarOffset(in: text, fromUTF16: caret.end)
        if before ? (end == 0) : (start == chars.count) {
            return nil
        }
        if start == end {
            if before {
                start -= 1
                if word && isWordCharacter(chars[start]) {
                    while start > 0 && isWordCharacter(chars[start - 1]) {
                        start -= 1
                    }
                }
            } else {
                end += 1
                if word && isWordCharacter(chars[start]) {
                    while end < chars.count && isWordCharacter(chars[end]) {
                        end += 1
                    }
                }
            }
        }
        return (start, end - start)
    }
}
