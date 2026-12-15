import Foundation
import Darwin

public enum TreeSheetsFormulas {
    private struct FormulaFailure: Error {
        let code: String
        init(_ code: String = "#ERROR!") {
            self.code = code
        }
    }

    private struct PickedCell {
        let cell: Cell
        let path: CellPath?
        let nested: Bool
    }

    private enum FormulaValue {
        case number(Double)
        case string(String)
        case sourcedNumber(number: Double, source: String)
    }

    private static let maxFormulaStringUTF8Bytes: Int = 4 * 1024 * 1024

    private static let textArity: [String: Int] = [
        "LEN": 1,
        "LEFT": 2,
        "RIGHT": 2,
        "MID": 3,
        "LOWER": 1,
        "UPPER": 1,
        "TRIM": 1,
        "SUBSTITUTE": 3
    ]

    private static let aggregateFunctions: Set<String> = [
        "SUM", "MIN", "MAX", "AVG", "AVERAGE", "MEDIAN", "COUNT"
    ]

    private struct U128 {
        var hi: UInt64
        var lo: UInt64

        static let zero = U128(hi: 0, lo: 0)
        var isZero: Bool { hi == 0 && lo == 0 }

        static func multiply(_ a: UInt64, _ b: UInt64) -> U128 {
            let (hi, lo) = a.multipliedFullWidth(by: b)
            return U128(hi: hi, lo: lo)
        }

        func adding(_ other: UInt64) -> U128 {
            let (newLo, overflow) = lo.addingReportingOverflow(other)
            return U128(hi: hi &+ (overflow ? 1 : 0), lo: newLo)
        }

        func shiftedLeft(_ shift: Int) -> U128 {
            if shift <= 0 { return self }
            if shift >= 128 { return .zero }
            if shift >= 64 { return U128(hi: lo << (shift - 64), lo: 0) }
            return U128(hi: (hi << shift) | (lo >> (64 - shift)), lo: lo << shift)
        }

        func shiftedRight(_ shift: Int) -> U128 {
            if shift <= 0 { return self }
            if shift >= 128 { return .zero }
            if shift >= 64 { return U128(hi: 0, lo: hi >> (shift - 64)) }
            return U128(hi: hi >> shift, lo: (lo >> shift) | (hi << (64 - shift)))
        }

        func hasBit(_ bitIndex: Int) -> Bool {
            if bitIndex < 0 || bitIndex >= 128 { return false }
            if bitIndex < 64 { return ((lo >> bitIndex) & 1) == 1 }
            return ((hi >> (bitIndex - 64)) & 1) == 1
        }

        mutating func divideBy10() -> UInt8 {
            let (qHi, remHi) = hi.quotientAndRemainder(dividingBy: 10)
            let (qLo, remLo) = UInt64(10).dividingFullWidth((high: remHi, low: lo))
            self.hi = qHi
            self.lo = qLo
            return UInt8(remLo)
        }
    }

    /// Formats a number matching ECMAScript `numText()` in `formulas.ts` (`R009`).
    public static func numText(_ n: Double) -> String {
        if n.isNaN { return "nan" }
        if !n.isFinite { return n > 0 ? "infinity" : "-infinity" }
        if n == 0 { return "0" }
        let x = abs(n)
        if x >= 1e21 {
            return String(n).lowercased()
        }
        let expBits = x.exponentBitPattern
        let sigBits = x.significandBitPattern
        let mantissa: UInt64
        let binaryExp: Int
        if expBits == 0 {
            mantissa = sigBits
            binaryExp = 1 - 1023 - 52
        } else {
            mantissa = (UInt64(1) << 52) | sigBits
            binaryExp = Int(expBits) - 1023 - 52
        }
        let p = U128.multiply(mantissa, 9_765_625) // 5^10
        let shift = binaryExp + 10
        let scaled: U128
        if shift >= 0 {
            scaled = p.shiftedLeft(shift)
        } else {
            let k = -shift
            var q = p.shiftedRight(k)
            if p.hasBit(k - 1) {
                q = q.adding(1)
            }
            scaled = q
        }
        var tmp = scaled
        var revDigits: [UInt8] = []
        revDigits.reserveCapacity(32)
        for _ in 0..<10 {
            revDigits.append(0x30 + tmp.divideBy10())
        }
        revDigits.append(0x2e) // "."
        if tmp.isZero {
            revDigits.append(0x30)
        } else {
            while !tmp.isZero {
                revDigits.append(0x30 + tmp.divideBy10())
            }
        }
        if n < 0 {
            revDigits.append(0x2d) // "-"
        }
        var bytes = Array(revDigits.reversed())
        while bytes.last == 0x30 {
            bytes.removeLast()
        }
        if bytes.last == 0x2e {
            bytes.removeLast()
        }
        return bytes.isEmpty ? "0" : String(decoding: bytes, as: UTF8.self)
    }

    public static func trimJSWhitespace(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var start = 0
        var end = scalars.count
        while start < end && TreeSheetsTextNavigation.isJSWhitespace(scalars[start]) {
            start += 1
        }
        while end > start && TreeSheetsTextNavigation.isJSWhitespace(scalars[end - 1]) {
            end -= 1
        }
        if start == 0 && end == scalars.count { return s }
        return TreeSheetsTextNavigation.string(from: scalars[start..<end])
    }

    private static func parseDoubleJS(_ token: String) -> Double {
        token.withCString { cStr in
            var endPtr: UnsafeMutablePointer<CChar>? = nil
            return Darwin.strtod(cStr, &endPtr)
        }
    }

    /// Parses a standalone finite numeric cell string matching `numberIn()` in `formulas.ts`.
    public static func numberIn(_ s: String) -> Double? {
        let trimmed = trimJSWhitespace(s)
        guard !trimmed.isEmpty else { return nil }
        let bytes = Array(trimmed.utf8)
        var i = 0
        if bytes[i] == 0x2b || bytes[i] == 0x2d { // '+' or '-'
            i += 1
        }
        var intDigits = 0
        while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 {
            intDigits += 1
            i += 1
        }
        var fracDigits = 0
        if i < bytes.count && bytes[i] == 0x2e { // '.'
            i += 1
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 {
                fracDigits += 1
                i += 1
            }
        }
        guard intDigits > 0 || fracDigits > 0 else { return nil }
        if i < bytes.count && (bytes[i] == 0x65 || bytes[i] == 0x45) { // 'e' or 'E'
            i += 1
            if i < bytes.count && (bytes[i] == 0x2b || bytes[i] == 0x2d) {
                i += 1
            }
            var expDigits = 0
            while i < bytes.count && bytes[i] >= 0x30 && bytes[i] <= 0x39 {
                expDigits += 1
                i += 1
            }
            guard expDigits > 0 else { return nil }
        }
        guard i == bytes.count else { return nil }
        let value = parseDoubleJS(trimmed)
        return value.isFinite ? value : nil
    }

    /// Overflow-safe aggregation matching `aggregate()` in `formulas.ts` (`R011`).
    public static func aggregate(_ op: String, _ numbers: [Double]) -> Double {
        let upper = op.uppercased()
        if upper == "COUNT" {
            return Double(numbers.count)
        }
        guard !numbers.isEmpty else { return 0 }
        if upper == "MIN" {
            return numbers.dropFirst().reduce(numbers[0]) { a, b in
                (a.isNaN || b.isNaN) ? .nan : Swift.min(a, b)
            }
        }
        if upper == "MAX" {
            return numbers.dropFirst().reduce(numbers[0]) { a, b in
                (a.isNaN || b.isNaN) ? .nan : Swift.max(a, b)
            }
        }
        if upper == "MEDIAN" {
            let sorted = numbers.sorted()
            let i = sorted.count / 2
            return (sorted.count % 2 != 0)
                ? sorted[i]
                : aggregate("AVG", [sorted[i - 1], sorted[i]])
        }
        let sum = numbers.reduce(0.0, +)
        if upper == "SUM" {
            return sum
        }
        if sum.isFinite {
            return sum / Double(numbers.count)
        }
        let scale = numbers.reduce(0.0) { Swift.max($0, abs($1)) }
        if !scale.isFinite || scale == 0 {
            return sum / Double(numbers.count)
        }
        return (numbers.reduce(0.0) { $0 + ($1 / scale) } / Double(numbers.count)) * scale
    }

    /// Breadth-first ancestor-by-ancestor search matching `nearest()` in `formulas.ts`.
    public static func nearest(
        in root: Cell,
        from path: CellPath,
        where test: (Cell, CellPath) -> Bool
    ) -> (cell: Cell, path: CellPath)? {
        var seen = Set<CellPath>()
        var n = path.count - 1
        while n >= 0 {
            let prefix = Array(path.prefix(n))
            if let startCell = root.cell(at: prefix) {
                var queue: [(cell: Cell, path: CellPath)] = [(startCell, prefix)]
                var idx = 0
                while idx < queue.count {
                    let current = queue[idx]
                    idx += 1
                    if seen.contains(current.path) { continue }
                    seen.insert(current.path)
                    if test(current.cell, current.path) {
                        return current
                    }
                    if let g = current.cell.grid {
                        for (childIdx, child) in g.cells.enumerated() {
                            queue.append((child, current.path + [childIdx]))
                        }
                    }
                }
            }
            n -= 1
        }
        return nil
    }

    private static func asNumber(_ v: FormulaValue) throws -> Double {
        switch v {
        case .sourcedNumber(let num, _):
            return num
        case .number(let num):
            guard num.isFinite else { throw FormulaFailure("#NUM!") }
            return num
        case .string(let s):
            guard let parsed = numberIn(s) else { throw FormulaFailure("#VALUE!") }
            return parsed
        }
    }

    private static func asString(_ v: FormulaValue) throws -> String {
        switch v {
        case .string(let s):
            return s
        case .sourcedNumber(_, let source):
            return source
        case .number(let num):
            guard num.isFinite else { throw FormulaFailure("#NUM!") }
            return numText(num)
        }
    }

    /// Evaluates all formula (`type == 6`) cells in `sheet`, returning `[CellPath: String]`.
    public static func evaluateAll(
        in sheet: Sheet,
        variables: [String: Cell] = [:],
        editingPath: CellPath? = nil
    ) -> [CellPath: String] {
        var result: [CellPath: String] = [:]
        var errors: [CellPath: String] = [:]
        var busy = Set<CellPath>()
        var allCells: [(cell: Cell, path: CellPath)] = []
        var assigned = Set<String>()

        sheet.root.walk { c, path in
            allCells.append((c, path))
            if c.type == 2 {
                if !c.text.isEmpty {
                    assigned.insert(c.text)
                }
                if let g = c.grid {
                    for child in g.cells where !child.text.isEmpty {
                        assigned.insert(child.text)
                    }
                }
            }
        }

        var depth = 0

        func evaluateDetachedOrTreeCell(_ cell: Cell, path: CellPath?) throws -> String {
            if let path {
                return try value(at: path)
            }
            if cell.type != 6 {
                return cell.text
            }
            return try evaluateFormulaCell(cell, path: [])
        }

        func value(at path: CellPath) throws -> String {
            guard let c = sheet.root.cell(at: path) else { return "" }
            if c.type != 6 || path == editingPath {
                return c.text
            }
            if let err = errors[path] {
                throw FormulaFailure(err)
            }
            if let cached = result[path] {
                return cached
            }
            if busy.contains(path) {
                throw FormulaFailure("#CYCLE!")
            }
            busy.insert(path)
            defer { busy.remove(path) }

            do {
                let evaluated = try evaluateFormulaCell(c, path: path)
                result[path] = evaluated
                return evaluated
            } catch let failure as FormulaFailure {
                let msg = failure.code.hasPrefix("#") ? failure.code : "#ERROR!"
                errors[path] = msg
                result[path] = msg
                throw FormulaFailure(msg)
            } catch {
                let msg = "#ERROR!"
                errors[path] = msg
                result[path] = msg
                throw FormulaFailure(msg)
            }
        }

        func evaluateFormulaCell(_ c: Cell, path: CellPath) throws -> String {
            let text = c.text.hasPrefix("=") ? c.text : ("=" + c.text)
            let scalars = Array(text.unicodeScalars)
            var i = 1

            func space() {
                while i < scalars.count && TreeSheetsTextNavigation.isJSWhitespace(scalars[i]) {
                    i += 1
                }
            }

            func eat(_ token: String) -> Bool {
                space()
                let tScalars = Array(token.unicodeScalars)
                guard i + tScalars.count <= scalars.count else { return false }
                for k in 0..<tScalars.count where scalars[i + k] != tScalars[k] {
                    return false
                }
                i += tScalars.count
                return true
            }

            func need(_ token: String) throws {
                if !eat(token) {
                    throw FormulaFailure()
                }
            }

            func named(_ targetName: String) throws -> (cell: Cell, path: CellPath?) {
                if let match = nearest(in: sheet.root, from: path, where: { node, nodePath in
                    node.grid != nil && node.type != 2 && (result[nodePath] ?? node.text) == targetName
                }) {
                    return (match.cell, match.path)
                }
                if let computedMatch = nearest(in: sheet.root, from: path, where: { node, nodePath in
                    guard node.grid != nil, node.type == 6, !busy.contains(nodePath), result[nodePath] == nil else {
                        return false
                    }
                    return (try? value(at: nodePath)) == targetName
                }) {
                    return (computedMatch.cell, computedMatch.path)
                }
                if let varCell = variables[targetName] {
                    return (varCell, nil)
                }
                throw FormulaFailure(assigned.contains(targetName) ? "#N/A" : "#NAME?")
            }

            func readName(stop: Unicode.Scalar) throws -> String {
                let quoted = eat("\"")
                let stopScalar: Unicode.Scalar = quoted ? "\"" : stop
                var end = i
                while end < scalars.count && scalars[end] != stopScalar {
                    end += 1
                }
                guard end < scalars.count else { throw FormulaFailure() }
                let slice = scalars[i..<end]
                i = end + (quoted ? 1 : 0)
                return quoted
                    ? TreeSheetsTextNavigation.string(from: slice)
                    : TreeSheetsTextNavigation.trimTrailingWhitespace(slice)
            }

            func readDigits() -> String {
                space()
                let start = i
                while i < scalars.count && scalars[i].value >= 0x30 && scalars[i].value <= 0x39 {
                    i += 1
                }
                return start == i ? "" : TreeSheetsTextNavigation.string(from: scalars[start..<i])
            }

            func readSingleQuotedLiteral() -> String? {
                space()
                guard i < scalars.count && scalars[i] == "'" else { return nil }
                var j = i + 1
                var inner = String.UnicodeScalarView()
                while j < scalars.count {
                    if scalars[j] == "'" {
                        if j + 1 < scalars.count && scalars[j + 1] == "'" {
                            inner.append("'")
                            j += 2
                        } else {
                            i = j + 1
                            return String(inner)
                        }
                    } else {
                        inner.append(scalars[j])
                        j += 1
                    }
                }
                return nil
            }

            func readNumberLiteral() -> Double? {
                space()
                let start = i
                var cur = i
                var intDigits = 0
                while cur < scalars.count && scalars[cur].value >= 0x30 && scalars[cur].value <= 0x39 {
                    intDigits += 1
                    cur += 1
                }
                var fracDigits = 0
                if cur < scalars.count && scalars[cur] == "." {
                    let afterDot = cur + 1
                    var fCur = afterDot
                    while fCur < scalars.count && scalars[fCur].value >= 0x30 && scalars[fCur].value <= 0x39 {
                        fracDigits += 1
                        fCur += 1
                    }
                    if intDigits > 0 || fracDigits > 0 {
                        cur = fCur
                    }
                }
                guard intDigits > 0 || fracDigits > 0 else { return nil }
                if cur < scalars.count && (scalars[cur] == "e" || scalars[cur] == "E") {
                    var eCur = cur + 1
                    if eCur < scalars.count && (scalars[eCur] == "+" || scalars[eCur] == "-") {
                        eCur += 1
                    }
                    var expDigits = 0
                    while eCur < scalars.count && scalars[eCur].value >= 0x30 && scalars[eCur].value <= 0x39 {
                        expDigits += 1
                        eCur += 1
                    }
                    if expDigits > 0 {
                        cur = eCur
                    }
                }
                i = cur
                let numStr = TreeSheetsTextNavigation.string(from: scalars[start..<cur])
                return parseDoubleJS(numStr)
            }

            func readWordIdentifier() -> String? {
                space()
                let start = i
                var cur = i
                guard cur < scalars.count && TreeSheetsTextNavigation.isWordCharacter(scalars[cur]) else {
                    return nil
                }
                while cur < scalars.count && TreeSheetsTextNavigation.isWordCharacter(scalars[cur]) {
                    cur += 1
                }
                while cur < scalars.count && scalars[cur] == " " {
                    let mark = cur
                    while cur < scalars.count && scalars[cur] == " " {
                        cur += 1
                    }
                    if cur < scalars.count && TreeSheetsTextNavigation.isWordCharacter(scalars[cur]) {
                        while cur < scalars.count && TreeSheetsTextNavigation.isWordCharacter(scalars[cur]) {
                            cur += 1
                        }
                    } else {
                        cur = mark
                        break
                    }
                }
                i = cur
                return TreeSheetsTextNavigation.string(from: scalars[start..<cur])
            }

            func readKeyword(_ candidates: [String]) -> String? {
                space()
                for kw in candidates {
                    let kwScalars = Array(kw.unicodeScalars)
                    guard i + kwScalars.count <= scalars.count else { continue }
                    var matched = true
                    for k in 0..<kwScalars.count {
                        let a = scalars[i + k].value
                        let b = kwScalars[k].value
                        let upperA = (a >= 0x61 && a <= 0x7a) ? (a - 32) : a
                        if upperA != b {
                            matched = false
                            break
                        }
                    }
                    if matched {
                        let nextIdx = i + kwScalars.count
                        if nextIdx < scalars.count && TreeSheetsTextNavigation.isWordCharacter(scalars[nextIdx]) {
                            continue
                        }
                        i = nextIdx
                        return kw
                    }
                }
                return nil
            }

            func startsWithTreeSubsetCall() -> Bool {
                let saved = i
                defer { i = saved }
                guard readKeyword(["TREESUBSET"]) != nil else { return false }
                return eat("(")
            }

            func parseRange() throws -> (Int, Int) {
                let startStr = readDigits()
                if !eat("-") {
                    guard !startStr.isEmpty else {
                        throw FormulaFailure()
                    }
                    let s = Int(startStr) ?? Int.max
                    return (s, s)
                }
                let startVal = startStr.isEmpty ? 0 : (Int(startStr) ?? Int.max)
                let endStr = readDigits()
                let endVal = endStr.isEmpty ? Int.max : (Int(endStr) ?? Int.max)
                return (startVal, endVal)
            }

            func optionalSubset() throws -> [PickedCell]? {
                let pos = i
                if let op = readKeyword(["TREESUBSET", "SUBSET"]), eat("(") {
                    return try parseSubset(op)
                }
                i = pos
                return nil
            }

            func parseSubset(_ op: String) throws -> [PickedCell] {
                depth += 1
                if depth > 100 {
                    depth -= 1
                    throw FormulaFailure()
                }
                defer { depth -= 1 }

                let inner = try optionalSubset()
                var grids: [(grid: Grid, basePath: CellPath?)] = []
                if let inner {
                    for p in inner {
                        if let g = p.cell.grid {
                            grids.append((g, p.path))
                        }
                    }
                }
                let source = (inner != nil) ? "" : try readName(stop: ",")
                try need(",")
                let (x0, x1) = try parseRange()
                try need(",")
                let (y0, y1) = try parseRange()
                let (l0, l1): (Int, Int)
                if op == "TREESUBSET" {
                    try need(",")
                    (l0, l1) = try parseRange()
                } else {
                    (l0, l1) = (0, 0)
                }
                try need(")")

                if inner == nil {
                    let resolved = try named(source)
                    if let g = resolved.cell.grid {
                        grids.append((g, resolved.path))
                    }
                }
                guard !grids.isEmpty else {
                    throw FormulaFailure("#VALUE!")
                }

                var picked: [PickedCell] = []
                func addGrid(_ g: Grid, basePath: CellPath?, level: Int) {
                    guard level <= TreeSheetsConstants.maxDepth, y0 < g.rows, x0 < g.cols else { return }
                    let maxY = Swift.min(g.rows - 1, y1)
                    let maxX = Swift.min(g.cols - 1, x1)
                    guard y0 <= maxY, x0 <= maxX else { return }
                    for y in y0...maxY {
                        for x in x0...maxX {
                            let idx = y * g.cols + x
                            let node = g.cells[idx]
                            let childPath = basePath.map { $0 + [idx] }
                            if level >= l0 {
                                picked.append(PickedCell(cell: node, path: childPath, nested: level > 0))
                            }
                            if level < l1, let sub = node.grid {
                                addGrid(sub, basePath: childPath, level: level + 1)
                            }
                        }
                    }
                }
                for entry in grids {
                    addGrid(entry.grid, basePath: entry.basePath, level: 0)
                }
                return picked
            }

            func contents(_ picked: [PickedCell], tree: Bool) throws -> (nums: [(number: Double, source: String)], texts: [String]) {
                var nums: [(number: Double, source: String)] = []
                var texts: [String] = []

                func collect(_ node: Cell, nodePath: CellPath?, nested: Bool, treeDepth: Int) throws {
                    guard treeDepth <= TreeSheetsConstants.maxDepth else { return }
                    let isSelf = (nodePath != nil && nodePath == path)
                    if !isSelf && !(nested && node.type == 6) {
                        let source = try evaluateDetachedOrTreeCell(node, path: nodePath)
                        if let n = numberIn(source) {
                            nums.append((n, source))
                        } else if !source.isEmpty {
                            texts.append(source)
                        }
                    }
                    if tree, let g = node.grid {
                        for (childIdx, child) in g.cells.enumerated() {
                            try collect(
                                child,
                                nodePath: nodePath.map { $0 + [childIdx] },
                                nested: true,
                                treeDepth: treeDepth + 1
                            )
                        }
                    }
                }

                for p in picked {
                    try collect(p.cell, nodePath: p.path, nested: p.nested, treeDepth: 0)
                }
                return (nums, texts)
            }

            func children(of resolved: (cell: Cell, path: CellPath?)) -> [PickedCell] {
                if let g = resolved.cell.grid {
                    return g.cells.enumerated().map { idx, child in
                        PickedCell(cell: child, path: resolved.path.map { $0 + [idx] }, nested: false)
                    }
                }
                return [PickedCell(cell: resolved.cell, path: resolved.path, nested: false)]
            }

            func one(_ picked: [PickedCell]) throws -> FormulaValue {
                let (nums, texts) = try contents(picked, tree: false)
                if nums.count == 1 {
                    return .sourcedNumber(number: nums[0].number, source: nums[0].source)
                }
                if nums.isEmpty && texts.count == 1 {
                    return .string(texts[0])
                }
                throw FormulaFailure("#VALUE!")
            }

            func primary() throws -> FormulaValue {
                if eat("(") {
                    let v = try parseConcat()
                    try need(")")
                    return v
                }
                if let literal = readSingleQuotedLiteral() {
                    return .string(literal)
                }
                space()
                if i < scalars.count && scalars[i] == "\"" {
                    return try one(children(of: named(readName(stop: ")"))))
                }
                if let num = readNumberLiteral() {
                    return .number(num)
                }
                guard let word = readWordIdentifier() else {
                    throw FormulaFailure()
                }
                if !eat("(") {
                    return try one(children(of: named(word)))
                }
                let op = word.uppercased()
                if op == "SUBSET" || op == "TREESUBSET" {
                    return try one(parseSubset(op))
                }
                if op == "TITLE" {
                    try need(")")
                    return .string(path.isEmpty ? "" : try value(at: Array(path.dropLast())))
                }
                if let expectedArity = textArity[op] {
                    var args: [FormulaValue] = [try parseConcat()]
                    while eat(",") {
                        args.append(try parseConcat())
                    }
                    try need(")")
                    guard args.count == expectedArity else {
                        throw FormulaFailure()
                    }
                    let s = try asString(args[0])
                    let sChars = Array(s.unicodeScalars)
                    func countArg(_ idx: Int) throws -> Int {
                        let raw = try asNumber(args[idx])
                        guard raw.isFinite, raw >= 0 else { throw FormulaFailure("#VALUE!") }
                        let floored = floor(raw)
                        return floored >= 1e9 ? 1_000_000_000 : Int(floored)
                    }

                    switch op {
                    case "LEN":
                        return .number(Double(sChars.count))
                    case "LEFT":
                        let n = Swift.min(sChars.count, try countArg(1))
                        return .string(TreeSheetsTextNavigation.string(from: sChars[0..<n]))
                    case "RIGHT":
                        let n = try countArg(1)
                        let from = Swift.max(0, sChars.count - n)
                        return .string(TreeSheetsTextNavigation.string(from: sChars[from..<sChars.count]))
                    case "MID":
                        let pos = try countArg(1)
                        guard pos >= 1 else { throw FormulaFailure("#VALUE!") }
                        let len = try countArg(2)
                        let from = Swift.min(sChars.count, pos - 1)
                        let to = Swift.min(sChars.count, from + Swift.min(sChars.count - from, len))
                        return .string(TreeSheetsTextNavigation.string(from: sChars[from..<to]))
                    case "LOWER":
                        return .string(s.lowercased())
                    case "UPPER":
                        return .string(s.uppercased())
                    case "TRIM":
                        return .string(trimJSWhitespace(s))
                    default: // SUBSTITUTE
                        let target = try asString(args[1])
                        let replacement = try asString(args[2])
                        if target.isEmpty {
                            return .string(s)
                        }
                        if replacement.utf8.count > target.utf8.count {
                            let occurrences = s.components(separatedBy: target).count - 1
                            if occurrences > 0 {
                                let (growth, ov) = occurrences.multipliedReportingOverflow(by: replacement.utf8.count - target.utf8.count)
                                let (estTotal, ov2) = s.utf8.count.addingReportingOverflow(growth)
                                if ov || ov2 || estTotal > maxFormulaStringUTF8Bytes {
                                    throw FormulaFailure("#ERROR!")
                                }
                            }
                        }
                        let replaced = s.replacingOccurrences(of: target, with: replacement, options: .literal)
                        guard replaced.utf8.count <= maxFormulaStringUTF8Bytes else {
                            throw FormulaFailure("#ERROR!")
                        }
                        return .string(replaced)
                    }
                }

                let fn = op.hasPrefix("TREE") ? String(op.dropFirst(4)) : op
                guard aggregateFunctions.contains(fn) else {
                    throw FormulaFailure("#NAME?")
                }
                let hasTreeSubset = startsWithTreeSubsetCall()
                let picked: [PickedCell]
                if let sub = try optionalSubset() {
                    picked = sub
                } else {
                    picked = children(of: try named(readName(stop: ")")))
                }
                try need(")")
                let collected = try contents(picked, tree: !hasTreeSubset && op.hasPrefix("TREE"))
                return .number(aggregate(fn, collected.nums.map(\.number)))
            }

            func parseUnary() throws -> FormulaValue {
                depth += 1
                if depth > 100 {
                    depth -= 1
                    throw FormulaFailure()
                }
                defer { depth -= 1 }
                if eat("-") {
                    return .number(-(try asNumber(parseUnary())))
                }
                if eat("+") {
                    return .number(try asNumber(parseUnary()))
                }
                return try primary()
            }

            func parseTerm() throws -> FormulaValue {
                var v = try parseUnary()
                while true {
                    if eat("*") {
                        v = .number(try asNumber(v) * asNumber(parseUnary()))
                    } else if eat("/") {
                        let left = try asNumber(v)
                        let right = try asNumber(parseUnary())
                        guard right != 0 else { throw FormulaFailure("#DIV/0!") }
                        v = .number(left / right)
                    } else {
                        return v
                    }
                }
            }

            func parseExpr() throws -> FormulaValue {
                var v = try parseTerm()
                while true {
                    if eat("+") {
                        v = .number(try asNumber(v) + asNumber(parseTerm()))
                    } else if eat("-") {
                        v = .number(try asNumber(v) - asNumber(parseTerm()))
                    } else {
                        return v
                    }
                }
            }

            func parseConcat() throws -> FormulaValue {
                var v = try parseExpr()
                while eat("&") {
                    let lhs = try asString(v)
                    let rhs = try asString(parseExpr())
                    let (combinedBytes, overflow) = lhs.utf8.count.addingReportingOverflow(rhs.utf8.count)
                    guard !overflow, combinedBytes <= maxFormulaStringUTF8Bytes else {
                        throw FormulaFailure("#ERROR!")
                    }
                    v = .string(lhs + rhs)
                }
                return v
            }

            let finalVal = try parseConcat()
            space()
            if i < scalars.count {
                throw FormulaFailure()
            }
            switch finalVal {
            case .sourcedNumber(let num, _):
                return numText(num)
            default:
                return try asString(finalVal)
            }
        }

        for entry in allCells where entry.cell.type == 6 && entry.path != editingPath {
            _ = try? value(at: entry.path)
        }
        return result
    }

    // MARK: - Formula Names & Completions (`upstream/src/evaluator.h:382-488`)

    private static let orderedAggregateNames: [String] = [
        "SUM", "MIN", "MAX", "AVG", "AVERAGE", "MEDIAN", "COUNT"
    ]

    private static let orderedTextFunctionNames: [String] = [
        "LEN", "LEFT", "RIGHT", "MID", "UPPER", "LOWER", "TRIM", "SUBSTITUTE"
    ]

    private static func isNameScalar(_ s: Unicode.Scalar) -> Bool {
        CharacterSet.alphanumerics.contains(s) || s == "_"
    }

    private static func isLetterScalar(_ s: Unicode.Scalar) -> Bool {
        CharacterSet.letters.contains(s)
    }

    private static func isDigitScalar(_ s: Unicode.Scalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    /// Matches `FormulaEvaluator::IsBareName` (`upstream/src/evaluator.h:389-392`):
    /// words of letters, digits, and `_`, separated by ASCII spaces, not starting with a digit.
    public static func isBareName(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard let first = scalars.first, let last = scalars.last else { return false }
        guard !isDigitScalar(first), isNameScalar(first), isNameScalar(last) else { return false }
        return scalars.allSatisfy { isNameScalar($0) || $0 == " " }
    }

    /// Matches `FormulaEvaluator::Names` (`upstream/src/evaluator.h:396-431`):
    /// up to 100 unique grid names nearest to `path` first (skipping `CT_VARD`), followed by
    /// sorted variable names assigned by `CT_VARD` cells in the document.
    public static func availableNames(
        in sheet: Sheet,
        from path: CellPath,
        evaluated: [CellPath: String]? = nil
    ) -> [String] {
        var names: [String] = []
        var seen = Set<String>()

        func add(_ raw: String) -> Bool {
            if !raw.isEmpty && !raw.contains("\"") && seen.insert(raw).inserted {
                names.append(raw)
            }
            return names.count >= 100
        }

        // Breadth-first ancestor-by-ancestor walk matching `FormulaEvaluator::ForNearest` (`evaluator.h:337-352`)
        var visited = Set<CellPath>()
        var n = path.count - 1
        outer: while n >= 0 {
            let prefix = Array(path.prefix(n))
            if let startCell = sheet.root.cell(at: prefix) {
                var queue: [(cell: Cell, path: CellPath)] = [(startCell, prefix)]
                var idx = 0
                while idx < queue.count {
                    let current = queue[idx]
                    idx += 1
                    if visited.contains(current.path) { continue }
                    visited.insert(current.path)
                    guard let g = current.cell.grid else { continue }
                    if current.cell.type != 2 {
                        let label = evaluated?[current.path] ?? current.cell.text
                        if add(label) { break outer }
                    }
                    for (childIdx, child) in g.cells.enumerated() {
                        queue.append((child, current.path + [childIdx]))
                    }
                }
            }
            n -= 1
        }

        if names.count < 100 {
            var assigned = Set<String>()
            sheet.root.walk { c, _ in
                if c.type == 2 {
                    if !c.text.isEmpty { assigned.insert(c.text) }
                    if let g = c.grid {
                        for child in g.cells where !child.text.isEmpty {
                            assigned.insert(child.text)
                        }
                    }
                }
            }
            for varName in assigned.sorted() {
                if add(varName) { break }
            }
        }
        return names
    }

    /// Matches `FormulaEvaluator::Completions` (`upstream/src/evaluator.h:435-488`):
    /// suggests functions and grid/variable names for an in-progress formula string `input`.
    public static func completions(names: [String], input s: String) -> [String] {
        let scalars = Array(s.unicodeScalars)
        guard scalars.first == "=" else { return [] }
        let quoteCount = scalars.reduce(0) { $0 + ($1 == "'" ? 1 : 0) }
        if quoteCount % 2 != 0 { return [] }

        var res: [String] = []
        let lastOpen = scalars.lastIndex(of: "(")
        let lastClose = scalars.lastIndex(of: ")")
        if let open = lastOpen, (lastClose == nil || lastClose! < open), open > 0, isLetterScalar(scalars[open - 1]) {
            var start = open + 1
            while start < scalars.count && TreeSheetsTextNavigation.isJSWhitespace(scalars[start]) {
                start += 1
            }
            let prefixStr = TreeSheetsTextNavigation.string(from: scalars[0..<start])
            let typed = TreeSheetsTextNavigation.string(from: scalars[start..<scalars.count])
            var fnStart = open
            while fnStart > 0 && isLetterScalar(scalars[fnStart - 1]) {
                fnStart -= 1
            }
            let called = TreeSheetsTextNavigation.string(from: scalars[fnStart..<open]).uppercased()
            let isSubset = (called == "SUBSET" || called == "TREESUBSET")
            let textArgs = textArity[called] ?? 0
            let typedUpper = typed.uppercased()
            for f in ["SUBSET(", "TREESUBSET("] where f.hasPrefix(typedUpper) {
                res.append(prefixStr + f)
            }
            let quote = typed.hasPrefix("\"") ? "\"" : ""
            let typedNeedle = quote.isEmpty ? typed : String(typed.dropFirst())
            let suffix = (isSubset || textArgs > 1) ? ", " : ")"
            for n in names {
                let allowedWithoutQuote: Bool
                if textArgs > 0 {
                    allowedWithoutQuote = isBareName(n)
                } else {
                    allowedWithoutQuote = !n.contains(isSubset ? "," : ")")
                }
                if n.hasPrefix(typedNeedle) && (!quote.isEmpty || allowedWithoutQuote) {
                    res.append(prefixStr + quote + n + quote + suffix)
                }
            }
            return res
        }

        var start = scalars.count
        while start > 1 && (isNameScalar(scalars[start - 1]) || scalars[start - 1] == " ") {
            start -= 1
        }
        let triggerChars: Set<Unicode.Scalar> = ["=", "+", "-", "*", "/", "(", "&"]
        guard start > 0, triggerChars.contains(scalars[start - 1]) else { return [] }
        while start < scalars.count && scalars[start] == " " {
            start += 1
        }
        let prefixStr = TreeSheetsTextNavigation.string(from: scalars[0..<start])
        let typed = TreeSheetsTextNavigation.string(from: scalars[start..<scalars.count])
        let upper = typed.uppercased()

        for fnPrefix in ["", "TREE"] {
            for fnName in orderedAggregateNames {
                let full = fnPrefix + fnName
                if full.hasPrefix(upper) {
                    res.append(prefixStr + full + "(")
                }
            }
        }
        for fnName in orderedTextFunctionNames where fnName.hasPrefix(upper) {
            res.append(prefixStr + fnName + "(")
        }
        for f in ["SUBSET(", "TREESUBSET(", "TITLE()"] where f.hasPrefix(upper) {
            res.append(prefixStr + f)
        }
        for n in names where n.hasPrefix(typed) && isBareName(n) {
            res.append(prefixStr + n)
        }
        return res
    }
}

/// Manages live formula-bar completion suggestions, keyboard selection, caret-preserving acceptance,
/// two-stage Escape dismissal, and IME composition suppression (`upstream/src/tsframe.h:28-41, 1210-1252, 2017-2060`,
/// `upstream/src/evaluator.h:382-488`).
public struct FormulaAutocompleteState: Equatable, Sendable {
    public var availableNames: [String] = []
    public var suggestions: [String] = []
    public var selectedIndex: Int? = nil
    public var dismissed: Bool = false

    public init(availableNames: [String] = []) {
        self.availableNames = availableNames
    }

    public var isVisible: Bool {
        !dismissed && !suggestions.isEmpty
    }

    public mutating func reset(availableNames: [String]) {
        self.availableNames = availableNames
        self.suggestions = []
        self.selectedIndex = nil
        self.dismissed = false
    }

    /// Recomputes suggestions for the prefix of `text` up to `caretUTF16` (defaults to end of `text`).
    /// While `isComposing` (CJK IME `hasMarkedText()`) is true, hides suggestions so the native IME
    /// candidate window is never obstructed or intercepted.
    public mutating func update(
        text: String,
        caretUTF16: Int? = nil,
        isFocused: Bool = true,
        isComposing: Bool = false,
        resetDismissed: Bool = true
    ) {
        if resetDismissed {
            dismissed = false
        }
        guard isFocused, !isComposing, text.hasPrefix("=") else {
            suggestions = []
            selectedIndex = nil
            return
        }
        let ns = text as NSString
        let clampedCaret = max(0, min(ns.length, caretUTF16 ?? ns.length))
        let prefix = ns.substring(to: clampedCaret)
        let raw = TreeSheetsFormulas.completions(names: availableNames, input: prefix)
        let filtered = raw.filter { $0 != prefix }
        suggestions = filtered
        if let idx = selectedIndex {
            if filtered.isEmpty {
                selectedIndex = nil
            } else {
                selectedIndex = min(idx, filtered.count - 1)
            }
        }
    }

    /// Moves keyboard highlight down (or selects first item if none highlighted). Returns `true` if handled.
    @discardableResult
    public mutating func moveDown() -> Bool {
        guard isVisible else { return false }
        if let idx = selectedIndex {
            selectedIndex = (idx + 1) % suggestions.count
        } else {
            selectedIndex = 0
        }
        return true
    }

    /// Moves keyboard highlight up (or selects last item if none highlighted). Returns `true` if handled.
    @discardableResult
    public mutating func moveUp() -> Bool {
        guard isVisible else { return false }
        if let idx = selectedIndex {
            selectedIndex = (idx - 1 + suggestions.count) % suggestions.count
        } else {
            selectedIndex = suggestions.count - 1
        }
        return true
    }

    /// Dismisses the popup without modifying text. Returns `true` if the popup was visible and dismissed.
    @discardableResult
    public mutating func dismiss() -> Bool {
        guard isVisible else { return false }
        dismissed = true
        selectedIndex = nil
        return true
    }

    /// Accepts either the explicit `index` (from click), or `selectedIndex` (for Return when
    /// `requireExplicitSelection == true`, or defaulting to `0` for Tab when `requireExplicitSelection == false`).
    /// Returns the updated formula string and new UTF-16 caret offset right after the inserted completion,
    /// preserving any suffix after the previous caret position.
    public mutating func accept(
        index: Int? = nil,
        requireExplicitSelection: Bool = false,
        text: String,
        caretUTF16: Int? = nil
    ) -> (text: String, caretUTF16: Int)? {
        guard isVisible else { return nil }
        let chosenIndex: Int
        if let explicit = index {
            guard explicit >= 0, explicit < suggestions.count else { return nil }
            chosenIndex = explicit
        } else if let highlighted = selectedIndex {
            chosenIndex = highlighted
        } else if !requireExplicitSelection {
            chosenIndex = 0
        } else {
            return nil
        }
        let completion = suggestions[chosenIndex]
        let ns = text as NSString
        let clampedCaret = max(0, min(ns.length, caretUTF16 ?? ns.length))
        let suffix = ns.substring(from: clampedCaret)
        let nextText = completion + suffix
        let nextCaret = (completion as NSString).length
        selectedIndex = nil
        update(text: nextText, caretUTF16: nextCaret, isFocused: true, isComposing: false, resetDismissed: true)
        return (nextText, nextCaret)
    }
}
