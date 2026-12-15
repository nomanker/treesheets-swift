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

/// Simplified Unicode Bidirectional Algorithm (UAX #9) matching `upstream/src/bidi.h:15-354`
/// and `upstream/src/text.h:746-830` for visual-order caret navigation in RTL and mixed BiDi text.
public enum TreeSheetsBidi {
    public enum BidiClass: UInt8, Hashable, Sendable {
        case L, R, AL, EN, ES, ET, AN, CS, NSM, BN, B, S, WS, ON
    }

    public struct Run: Hashable, Sendable {
        public var start: Int
        public var length: Int
        public var level: Int

        public var isRightToLeft: Bool { (level & 1) != 0 }

        public init(start: Int, length: Int, level: Int) {
            self.start = start
            self.length = length
            self.level = level
        }
    }

    public struct Paragraph: Hashable, Sendable {
        public var classes: [BidiClass]
        public var levels: [UInt8]
        public var base: Int

        public var isEmpty: Bool { levels.isEmpty }
    }

    public struct CursorPlaces: Hashable, Sendable {
        public var trailing: [Int]
        public var leading: [Int]

        /// `upstream/src/text.h:752-755` (`CursorPlaces::Place`).
        public func place(at index: Int, lead: Bool) -> Int {
            guard index >= 0 && index < leading.count && index < trailing.count else { return 0 }
            if (lead || trailing[index] < 0) && leading[index] >= 0 {
                return leading[index]
            }
            return max(trailing[index], 0)
        }
    }

    /// Faithful port of `bidi::Classify` (`upstream/src/bidi.h:19-146`).
    public static func classify(_ c: UInt32) -> BidiClass {
        if c < 0x80 {
            let lower = c | 0x20
            if lower >= 0x61 && lower <= 0x7A { return .L }
            if c >= 0x30 && c <= 0x39 { return .EN }
            switch c {
            case 0x2B, 0x2D: return .ES // '+', '-'
            case 0x23, 0x24, 0x25: return .ET // '#', '$', '%'
            case 0x2C, 0x2E, 0x2F, 0x3A: return .CS // ',', '.', '/', ':'
            case 0x09, 0x0B, 0x1F: return .S
            case 0x0A, 0x0D, 0x1C, 0x1D, 0x1E: return .B
            case 0x20, 0x0C: return .WS
            default: break
            }
            return (c < 0x20 || c == 0x7F) ? .BN : .ON
        }
        if c < 0xC0 {
            if c == 0x85 { return .B }
            if c < 0xA0 || c == 0xAD { return .BN }
            if c == 0xA0 { return .CS }
            if (c >= 0xA2 && c <= 0xA5) || c == 0xB0 || c == 0xB1 { return .ET }
            if c == 0xB2 || c == 0xB3 || c == 0xB9 { return .EN }
            if c == 0xAA || c == 0xB5 || c == 0xBA { return .L }
            return .ON
        }
        if c == 0xD7 || c == 0xF7 { return .ON }
        if (c >= 0x0300 && c <= 0x036F) || (c >= 0x0483 && c <= 0x0489) { return .NSM }
        if c >= 0x0590 && c <= 0x05FF { // Hebrew
            if (c >= 0x0591 && c <= 0x05BD) || c == 0x05BF || c == 0x05C1 || c == 0x05C2 ||
                c == 0x05C4 || c == 0x05C5 || c == 0x05C7 {
                return .NSM
            }
            return .R
        }
        if c >= 0x0600 && c <= 0x06FF { // Arabic
            if c <= 0x0605 || (c >= 0x0660 && c <= 0x0669) || c == 0x066B || c == 0x066C || c == 0x06DD {
                return .AN
            }
            if c == 0x0609 || c == 0x060A || c == 0x066A { return .ET }
            if c == 0x060C { return .CS }
            if c == 0x060E || c == 0x060F || c == 0x06DE || c == 0x06E9 { return .ON }
            if (c >= 0x0610 && c <= 0x061A) || (c >= 0x064B && c <= 0x065F) || c == 0x0670 ||
                (c >= 0x06D6 && c <= 0x06DC) || (c >= 0x06DF && c <= 0x06E4) || c == 0x06E7 ||
                c == 0x06E8 || (c >= 0x06EA && c <= 0x06ED) {
                return .NSM
            }
            if c >= 0x06F0 && c <= 0x06F9 { return .EN }
            return .AL
        }
        if c >= 0x0700 && c <= 0x08FF {
            if c == 0x0711 || (c >= 0x0730 && c <= 0x074A) || (c >= 0x07A6 && c <= 0x07B0) ||
                (c >= 0x07EB && c <= 0x07F3) || c == 0x07FD || (c >= 0x0816 && c <= 0x082D) ||
                (c >= 0x0859 && c <= 0x085B) || (c >= 0x0898 && c <= 0x089F) ||
                (c >= 0x08CA && c <= 0x08FF && c != 0x08E2) {
                return .NSM
            }
            if c == 0x08E2 { return .AN }
            if c >= 0x07C0 && c <= 0x085F { return .R }
            return .AL
        }
        if (c >= 0x1AB0 && c <= 0x1AFF) || (c >= 0x1DC0 && c <= 0x1DFF) ||
            (c >= 0x20D0 && c <= 0x20FF) || (c >= 0xFE00 && c <= 0xFE0F) ||
            (c >= 0xFE20 && c <= 0xFE2F) || (c >= 0xE0100 && c <= 0xE01EF) {
            return .NSM
        }
        if c >= 0x2000 && c <= 0x2BFF {
            if c <= 0x200A || c == 0x2028 || c == 0x205F { return .WS }
            if c == 0x200E { return .L }
            if c == 0x200F { return .R }
            if c == 0x2029 { return .B }
            if c <= 0x200D || (c >= 0x202A && c <= 0x202E) || (c >= 0x2060 && c <= 0x206F) {
                return .BN
            }
            if (c >= 0x2030 && c <= 0x2034) || (c >= 0x20A0 && c <= 0x20CF) || c == 0x2212 || c == 0x2213 {
                return c == 0x2212 ? .ES : .ET
            }
            if c == 0x2070 || (c >= 0x2074 && c <= 0x2079) || (c >= 0x2080 && c <= 0x2089) {
                return .EN
            }
            if c == 0x207A || c == 0x207B || c == 0x208A || c == 0x208B { return .ES }
            if c == 0x2044 { return .CS }
            return (c >= 0x2100 && c <= 0x214F) ? .L : .ON
        }
        if c == 0x3000 { return .WS }
        if c >= 0x3001 && c <= 0x3004 { return .ON }
        if c >= 0x3008 && c <= 0x3020 { return .ON }
        if c >= 0xD800 && c <= 0xDFFF { return .L }
        if c >= 0xFB1D && c <= 0xFB4F {
            if c == 0xFB1E { return .NSM }
            return c == 0xFB29 ? .ES : .R
        }
        if c >= 0xFB50 && c <= 0xFDFF { return (c == 0xFD3E || c == 0xFD3F) ? .ON : .AL }
        if c >= 0xFE50 && c <= 0xFE6F { return .ON }
        if c >= 0xFE70 && c <= 0xFEFE { return .AL }
        if c == 0xFEFF { return .BN }
        if c >= 0xFF01 && c <= 0xFF20 {
            if c >= 0xFF10 && c <= 0xFF19 { return .EN }
            if c == 0xFF0B || c == 0xFF0D { return .ES }
            if c >= 0xFF03 && c <= 0xFF05 { return .ET }
            if c == 0xFF0C || c == 0xFF0E || c == 0xFF0F || c == 0xFF1A { return .CS }
            return .ON
        }
        if c >= 0xFFF9 && c <= 0xFFFD { return .ON }
        if c >= 0x10800 && c <= 0x10FFF {
            if c >= 0x10D00 && c <= 0x10D3F { return .AL }
            if c >= 0x10E60 && c <= 0x10E7E { return .AN }
            return .R
        }
        if c >= 0x1E800 && c <= 0x1EFFF {
            return (c >= 0x1EC70 && c <= 0x1EEFF) ? .AL : .R
        }
        if c >= 0x1F000 && c <= 0x1FAFF {
            return (c >= 0x1F100 && c <= 0x1F10A) ? .EN : .ON
        }
        if c >= 0xE0000 && c <= 0xE007F { return .BN }
        return .L
    }

    /// Faithful port of `bidi::Mirror` (`upstream/src/bidi.h:150-163`).
    public static func mirror(_ c: UInt32) -> UInt32 {
        switch c {
        case 0x28: return 0x29; case 0x29: return 0x28
        case 0x3C: return 0x3E; case 0x3E: return 0x3C
        case 0x5B: return 0x5D; case 0x5D: return 0x5B
        case 0x7B: return 0x7D; case 0x7D: return 0x7B
        case 0xAB: return 0xBB; case 0xBB: return 0xAB
        case 0x2039: return 0x203A; case 0x203A: return 0x2039
        case 0x2045: return 0x2046; case 0x2046: return 0x2045
        case 0x207D: return 0x207E; case 0x207E: return 0x207D
        case 0x208D: return 0x208E; case 0x208E: return 0x208D
        case 0x2264: return 0x2265; case 0x2265: return 0x2264
        case 0x2308: return 0x2309; case 0x2309: return 0x2308
        case 0x230A: return 0x230B; case 0x230B: return 0x230A
        case 0x2329: return 0x232A; case 0x232A: return 0x2329
        case 0x27E6: return 0x27E7; case 0x27E7: return 0x27E6
        case 0x27E8: return 0x27E9; case 0x27E9: return 0x27E8
        case 0x3008: return 0x3009; case 0x3009: return 0x3008
        case 0x300A: return 0x300B; case 0x300B: return 0x300A
        case 0x300C: return 0x300D; case 0x300D: return 0x300C
        case 0x300E: return 0x300F; case 0x300F: return 0x300E
        case 0x3010: return 0x3011; case 0x3011: return 0x3010
        case 0xFF08: return 0xFF09; case 0xFF09: return 0xFF08
        case 0xFF1C: return 0xFF1E; case 0xFF1E: return 0xFF1C
        case 0xFF3B: return 0xFF3D; case 0xFF3D: return 0xFF3B
        case 0xFF5B: return 0xFF5D; case 0xFF5D: return 0xFF5B
        default: return c
        }
    }

    /// Faithful port of `bidi::IsRightToLeft` (`upstream/src/bidi.h:206-212`).
    public static func isRightToLeft(_ classes: [BidiClass]) -> Bool {
        for c in classes {
            if c == .L { return false }
            if c == .R || c == .AL { return true }
        }
        return false
    }

    /// Faithful port of `bidi::ResolveLevels` (`upstream/src/bidi.h:217-295`).
    public static func resolveLevels(_ initial: [BidiClass], base: Int) -> [UInt8] {
        var t = initial
        let n = t.count
        let e: BidiClass = ((base & 1) != 0) ? .R : .L

        // W1
        for i in 0..<n {
            if t[i] == .NSM || t[i] == .BN {
                t[i] = (i == 0) ? e : t[i - 1]
            }
        }
        // W2, W3
        var strong = e
        for i in 0..<n {
            if t[i] == .L || t[i] == .R || t[i] == .AL { strong = t[i] }
            if t[i] == .EN && strong == .AL { t[i] = .AN }
        }
        for i in 0..<n where t[i] == .AL {
            t[i] = .R
        }
        // W4
        if n >= 3 {
            for i in 1..<(n - 1) {
                if t[i - 1] == .EN && t[i + 1] == .EN && (t[i] == .ES || t[i] == .CS) {
                    t[i] = .EN
                } else if t[i - 1] == .AN && t[i + 1] == .AN && t[i] == .CS {
                    t[i] = .AN
                }
            }
        }
        // W5
        var i = 0
        while i < n {
            if t[i] != .ET {
                i += 1
                continue
            }
            var j = i
            while j < n && t[j] == .ET { j += 1 }
            if (i > 0 && t[i - 1] == .EN) || (j < n && t[j] == .EN) {
                for k in i..<j { t[k] = .EN }
            }
            i = j
        }
        // W6
        for k in 0..<n where t[k] == .ES || t[k] == .ET || t[k] == .CS {
            t[k] = .ON
        }
        // W7
        strong = e
        for k in 0..<n {
            if t[k] == .L || t[k] == .R { strong = t[k] }
            if t[k] == .EN && strong == .L { t[k] = .L }
        }
        // N1, N2
        func direction(_ idx: Int) -> BidiClass {
            if idx < 0 || idx >= n { return e }
            return t[idx] == .L ? .L : .R
        }
        i = 0
        while i < n {
            if t[i] != .B && t[i] != .S && t[i] != .WS && t[i] != .ON {
                i += 1
                continue
            }
            var j = i
            while j < n && (t[j] == .B || t[j] == .S || t[j] == .WS || t[j] == .ON) { j += 1 }
            let before = direction(i - 1)
            let resolved = (before == direction(j)) ? before : e
            for k in i..<j { t[k] = resolved }
            i = j
        }
        // I1, I2
        var levels = [UInt8](repeating: 0, count: n)
        for k in 0..<n {
            let c = t[k]
            var level = base
            if (base & 1) != 0 {
                if c == .L || c == .EN || c == .AN { level += 1 }
            } else {
                if c == .R {
                    level += 1
                } else if c == .AN || c == .EN {
                    level += 2
                }
            }
            levels[k] = UInt8(level)
        }
        return levels
    }

    /// Faithful port of `bidi::VisualRuns` (`upstream/src/bidi.h:308-353`).
    public static func visualRuns(
        classes: [BidiClass],
        levels: [UInt8],
        base: Int,
        start: Int,
        end: Int
    ) -> [Run] {
        guard start < end else { return [] }
        var lv = Array(levels[start..<end])
        var trailing = true
        for i in stride(from: end - start - 1, through: 0, by: -1) {
            let c = classes[start + i]
            if c == .S || c == .B {
                lv[i] = UInt8(base)
                trailing = true
            } else if trailing && (c == .WS || c == .BN) {
                lv[i] = UInt8(base)
            } else {
                trailing = false
            }
        }
        var runs: [Run] = []
        for i in 0..<lv.count {
            if runs.isEmpty || runs[runs.count - 1].level != Int(lv[i]) {
                runs.append(Run(start: start + i, length: 0, level: Int(lv[i])))
            }
            runs[runs.count - 1].length += 1
        }
        var highest = 0
        var lowestOdd = 255
        for r in runs {
            highest = max(highest, r.level)
            if (r.level & 1) != 0 { lowestOdd = min(lowestOdd, r.level) }
        }
        if highest >= lowestOdd {
            for level in stride(from: highest, through: lowestOdd, by: -1) {
                var i = 0
                while i < runs.count {
                    if runs[i].level < level {
                        i += 1
                        continue
                    }
                    var j = i
                    while j < runs.count && runs[j].level >= level { j += 1 }
                    runs[i..<j].reverse()
                    i = j
                }
            }
        }
        return runs
    }

    /// Computes paragraph BiDi metadata if `scalars` contain any right-to-left characters (`upstream/src/text.h:607-624`).
    public static func analyze(_ scalars: [Unicode.Scalar]) -> Paragraph {
        guard !scalars.isEmpty else { return Paragraph(classes: [], levels: [], base: 0) }
        // Fast ASCII check: pure ASCII never contains RTL characters.
        var hasPotentialRTL = false
        for s in scalars {
            if s.value >= 0x0590 {
                hasPotentialRTL = true
                break
            }
        }
        guard hasPotentialRTL else { return Paragraph(classes: [], levels: [], base: 0) }
        let classes = scalars.map { classify($0.value) }
        guard classes.contains(where: { $0 == .R || $0 == .AL }) else {
            return Paragraph(classes: [], levels: [], base: 0)
        }
        let base = isRightToLeft(classes) ? 1 : 0
        let levels = resolveLevels(classes, base: base)
        return Paragraph(classes: classes, levels: levels, base: base)
    }

    /// Faithful port of `Text::GetCursorPlaces` (`upstream/src/text.h:758-773`).
    public static func cursorPlaces(for paragraph: Paragraph, start: Int, end: Int) -> CursorPlaces {
        let count = max(0, end - start)
        var trailing = [Int](repeating: -1, count: count + 1)
        var leading = [Int](repeating: -1, count: count + 1)
        var left = 0
        for r in visualRuns(classes: paragraph.classes, levels: paragraph.levels, base: paragraph.base, start: start, end: end) {
            for k in 0..<r.length {
                let c = (r.isRightToLeft ? (r.start + r.length - 1 - k) : (r.start + k)) - start
                let lgap = left + k
                leading[c] = r.isRightToLeft ? (lgap + 1) : lgap
                trailing[c + 1] = r.isRightToLeft ? lgap : (lgap + 1)
            }
            left += r.length
        }
        return CursorPlaces(trailing: trailing, leading: leading)
    }

    /// Faithful port of `Text::ArrowKeyMove` (`upstream/src/text.h:791-817`) operating on Unicode scalar indices.
    public static func arrowKeyMove(
        scalars: [Unicode.Scalar],
        lines: [WrappedLine],
        position pos: Int,
        leading: inout Bool,
        dx: Int
    ) -> Int {
        let len = scalars.count
        let b = analyze(scalars)
        if !b.isEmpty {
            let lineIdx = lines.lastIndex(where: { $0.start <= pos }) ?? 0
            let lineStart = lineIdx < lines.count ? lines[lineIdx].start : 0
            let lineEnd = lineIdx < lines.count ? min(len, lineStart + lines[lineIdx].text.unicodeScalars.count) : len
            let clampedPos = max(lineStart, min(lineEnd, pos))
            let cp = cursorPlaces(for: b, start: lineStart, end: lineEnd)
            let from = cp.place(at: clampedPos - lineStart, lead: leading)
            let to = from + (dx < 0 ? -1 : 1)
            for c in 0..<(lineEnd - lineStart) {
                let lead = cp.leading[c]
                let trail = cp.trailing[c + 1]
                if min(lead, trail) != min(from, to) || max(lead, trail) != max(from, to) {
                    continue
                }
                let i = (lead == to) ? c : (c + 1)
                leading = (lead == to) && (cp.place(at: i, lead: false) != to)
                return lineStart + i
            }
            let effectiveDx = (b.base != 0) ? -dx : dx
            leading = false
            return max(0, min(len, pos + effectiveDx))
        }
        leading = false
        return max(0, min(len, pos + dx))
    }

    /// Faithful port of `Text::ArrowKeyCollapse` (`upstream/src/text.h:821-829`) operating on Unicode scalar indices.
    public static func arrowKeyCollapse(
        scalars: [Unicode.Scalar],
        lines: [WrappedLine],
        from: Int,
        to: Int,
        dx: Int
    ) -> Int {
        let b = analyze(scalars)
        let lineIdx = lines.lastIndex(where: { $0.start <= from }) ?? 0
        let lineStart = lineIdx < lines.count ? lines[lineIdx].start : 0
        let lineEnd = lineIdx < lines.count ? min(scalars.count, lineStart + lines[lineIdx].text.unicodeScalars.count) : scalars.count
        if b.isEmpty || to > lineEnd {
            return dx < 0 ? from : to
        }
        let cp = cursorPlaces(for: b, start: lineStart, end: lineEnd)
        let fromLeft = cp.place(at: from - lineStart, lead: false) < cp.place(at: to - lineStart, lead: false)
        return ((dx < 0) == fromLeft) ? from : to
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

        func place(_ anchor: Int, _ focus: Int? = nil, leading: Bool = false) {
            let f = focus ?? anchor
            caret.start = utf16Offset(in: chars, fromScalar: min(anchor, f))
            caret.end = utf16Offset(in: chars, fromScalar: max(anchor, f))
            caret.backward = f < anchor
            caret.leading = (anchor == f) ? leading : false
        }

        func resolveLines() -> [WrappedLine] {
            let resolved = visualLines?()
            return (resolved?.isEmpty == false) ? resolved! : wrapLines(text, limit: width)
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
        } else if command == "SCUP" || command == "SCDOWN" {
            // `upstream/src/document.h:3248-3250`: in text-edit mode only `SCLEFT`/`SCRIGHT` act; `SCUP`/`SCDOWN` are no-ops.
            return true
        } else if command.hasSuffix("LEFT") || command.hasSuffix("RIGHT") {
            let dir = command.hasSuffix("LEFT") ? -1 : 1
            let extend = command.hasPrefix("S")
            let backward = (start == end) ? (dir < 0) : caret.backward
            let current = backward ? start : end
            let anchor = backward ? end : start
            var nextLeading = false
            let next: Int
            if command.hasPrefix("M") || command.hasPrefix("SC") {
                next = wordBoundary(in: chars, from: current, dir: dir)
            } else if !extend && start != end {
                // `upstream/src/selection.h:288-291`, `text.h:821-829` (`ArrowKeyCollapse`):
                // collapse selection to the visually left or right end (supports RTL & mixed BiDi).
                let lines = resolveLines()
                next = TreeSheetsBidi.arrowKeyCollapse(
                    scalars: chars,
                    lines: lines,
                    from: start,
                    to: end,
                    dx: dir
                )
            } else if !extend {
                // `upstream/src/selection.h:292-296`, `text.h:791-817` (`ArrowKeyMove`):
                // move across the visually adjacent character on screen (supports RTL & mixed BiDi).
                let lines = resolveLines()
                nextLeading = caret.leading
                next = TreeSheetsBidi.arrowKeyMove(
                    scalars: chars,
                    lines: lines,
                    position: current,
                    leading: &nextLeading,
                    dx: dir
                )
            } else {
                next = max(0, min(length, current + dir))
            }
            place(extend ? anchor : next, next, leading: extend ? false : nextLeading)
        } else {
            let lines = resolveLines()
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
        let rawStart = scalarOffset(in: text, fromUTF16: caret.start)
        let rawEnd = scalarOffset(in: text, fromUTF16: caret.end)
        var start = min(rawStart, rawEnd)
        var end = max(rawStart, rawEnd)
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
