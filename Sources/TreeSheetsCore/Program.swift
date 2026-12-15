import Foundation
import Darwin

public struct ProgramEvaluationResult: Hashable, Sendable {
    public var vars: [String: Cell]
    public var error: String
    public var failedPath: CellPath?
    public var result: Cell?

    public init(vars: [String: Cell] = [:], error: String = "", failedPath: CellPath? = nil, result: Cell? = nil) {
        self.vars = vars
        self.error = error
        self.failedPath = failedPath
        self.result = result
    }
}

public enum TreeSheetsProgram {
    private static let binaryOperations: [String: @Sendable (Double, Double) -> Double] = [
        "+": { $0 + $1 },
        "-": { $0 - $1 },
        "*": { $0 * $1 },
        "/": { a, b in b != 0 ? a / b : 0 },
        "<": { a, b in a < b ? 1 : 0 },
        ">": { a, b in a > b ? 1 : 0 },
        "<=": { a, b in a <= b ? 1 : 0 },
        ">=": { a, b in a >= b ? 1 : 0 },
        "=": { a, b in a == b ? 1 : 0 },
        "==": { a, b in a == b ? 1 : 0 },
        "!=": { a, b in a != b ? 1 : 0 },
        "<>": { a, b in a != b ? 1 : 0 }
    ]

    private static let unaryOperations: Set<String> = [
        "inc", "dec", "neg", "graph", "sum", "avg", "median", "min", "max", "transpose"
    ]

    private static let gridAggregateOperations: Set<String> = [
        "min", "max", "avg", "sum", "median"
    ]

    public static func isOperation(_ name: String) -> Bool {
        binaryOperations[name] != nil || unaryOperations.contains(name) || name == "if"
    }

    /// Mirrors `Evaluator::InferCellType` (`upstream/src/evaluator.h:82`):
    /// returns `CT_CODE` (`1`) when `text` matches a known evaluator operation, otherwise `CT_DATA` (`0`).
    public static func inferCellType(_ text: String) -> UInt8 {
        isOperation(text) ? 1 : 0
    }

    /// JavaScript `parseFloat` equivalent (`R046`: returns `NaN` for non-numeric text instead of `0`).
    public static func jsParseFloat(_ text: String) -> Double {
        let scalars = Array(text.unicodeScalars)
        var i = 0
        while i < scalars.count && TreeSheetsTextNavigation.isJSWhitespace(scalars[i]) {
            i += 1
        }
        guard i < scalars.count else { return .nan }

        let start = i
        var sign = 1.0
        if scalars[i] == "+" || scalars[i] == "-" {
            if scalars[i] == "-" { sign = -1.0 }
            i += 1
        }
        let infScalars = Array("Infinity".unicodeScalars)
        if i + infScalars.count <= scalars.count && Array(scalars[i..<(i + infScalars.count)]) == infScalars {
            return sign * .infinity
        }

        var intDigits = 0
        while i < scalars.count && scalars[i].value >= 0x30 && scalars[i].value <= 0x39 {
            intDigits += 1
            i += 1
        }
        var fracDigits = 0
        if i < scalars.count && scalars[i] == "." {
            var fCur = i + 1
            while fCur < scalars.count && scalars[fCur].value >= 0x30 && scalars[fCur].value <= 0x39 {
                fracDigits += 1
                fCur += 1
            }
            if intDigits > 0 || fracDigits > 0 {
                i = fCur
            }
        }
        guard intDigits > 0 || fracDigits > 0 else { return .nan }

        if i < scalars.count && (scalars[i] == "e" || scalars[i] == "E") {
            var eCur = i + 1
            if eCur < scalars.count && (scalars[eCur] == "+" || scalars[eCur] == "-") {
                eCur += 1
            }
            var expDigits = 0
            while eCur < scalars.count && scalars[eCur].value >= 0x30 && scalars[eCur].value <= 0x39 {
                expDigits += 1
                eCur += 1
            }
            if expDigits > 0 {
                i = eCur
            }
        }

        let prefix = TreeSheetsTextNavigation.string(from: scalars[start..<i])
        return prefix.withCString { cStr in
            var endPtr: UnsafeMutablePointer<CChar>? = nil
            return Darwin.strtod(cStr, &endPtr)
        }
    }

    private static func graphBarCount(_ n: Double) -> Int {
        if n.isNaN || n <= 0 { return 0 }
        if n >= 1000 { return 1000 }
        return max(0, min(1000, Int(trunc(n))))
    }

    /// Evaluates programmatic grid operations (`MARKCODE`, `MARKVARD`, `MARKVIEWH`, `MARKVARU`, `MARKVIEWV`)
    /// inside `sheet`, updating view cells (`type == 3` and `type == 5`) in place and reporting the first failing cell path (`R091`).
    @discardableResult
    public static func evaluate(
        in sheet: inout Sheet,
        previous: [String: Cell] = [:],
        rootPath: CellPath = []
    ) -> ProgramEvaluationResult {
        var vars: [String: Cell] = [:]
        let formulaResults = TreeSheetsFormulas.evaluateAll(in: sheet, variables: previous)
        var firstError = ""
        var failedPath: CellPath? = nil

        func fail(at path: CellPath, _ message: String) -> Cell? {
            if firstError.isEmpty {
                firstError = message
                failedPath = path
            }
            return nil
        }

        func applyOperation(_ op: String, left: Cell, right: Cell?, vertical: Bool, depth: Int = 0) -> Cell {
            guard depth <= TreeSheetsConstants.maxDepth + 16 else { return left }
            var out = left
            if gridAggregateOperations.contains(op), let g = out.grid {
                func aggregateCells(_ cells: [Cell]) -> Cell {
                    let numbers: [Double]
                    if op == "sum" {
                        numbers = cells.filter { !$0.text.isEmpty }.map { c in
                            let parsed = jsParseFloat(c.text)
                            return parsed.isNaN ? 0.0 : parsed
                        }
                    } else {
                        numbers = cells.compactMap { TreeSheetsFormulas.numberIn($0.text) }
                    }
                    var valueCell = Cell()
                    valueCell.text = TreeSheetsFormulas.numText(TreeSheetsFormulas.aggregate(op.uppercased(), numbers))
                    return valueCell
                }

                if g.cols == 1 || g.rows == 1 {
                    return aggregateCells(g.cells)
                }
                var result = Cell(inheritingStyleFrom: out)
                let count = vertical ? g.cols : g.rows
                guard var resultGrid = try? Grid(
                    cols: vertical ? count : 1,
                    rows: vertical ? 1 : count,
                    styleCell: result
                ) else {
                    return out
                }
                resultGrid.cells = (0..<count).map { i in
                    if vertical {
                        let colCells = g.cells.enumerated().compactMap { j, cell in
                            (j % g.cols == i) ? cell : nil
                        }
                        return aggregateCells(colCells)
                    } else {
                        let rowCells = Array(g.cells[(i * g.cols)..<((i + 1) * g.cols)])
                        return aggregateCells(rowCells)
                    }
                }
                result.grid = resultGrid
                return result
            }

            if op == "transpose" {
                if out.grid != nil {
                    TreeSheetsGrids.transpose(&out.grid!)
                }
                return out
            }

            if !out.text.isEmpty && (right == nil || !(right!.text.isEmpty)) {
                let n = jsParseFloat(out.text)
                if let binFn = binaryOperations[op], let right {
                    out.text = TreeSheetsFormulas.numText(binFn(n, jsParseFloat(right.text)))
                }
                if op == "inc" { out.text = TreeSheetsFormulas.numText(n + 1) }
                if op == "dec" { out.text = TreeSheetsFormulas.numText(n - 1) }
                if op == "neg" { out.text = TreeSheetsFormulas.numText(-n) }
                if op == "graph" { out.text = String(repeating: "|", count: graphBarCount(n)) }
                out.runs = []
                out.links = []
            } else if var g = out.grid,
                      (right == nil || (right?.grid?.cols == g.cols && right?.grid?.rows == g.rows) || !right!.text.isEmpty) {
                // `upstream/src/evaluator.h:181-198`: elementwise grid-grid match takes priority over
                // scalar broadcast even when `right` also carries non-empty header text.
                let matchingRightGrid: Grid? = {
                    guard let rg = right?.grid, rg.cols == g.cols && rg.rows == g.rows else { return nil }
                    return rg
                }()
                g.cells = g.cells.enumerated().map { idx, child in
                    let rhs: Cell? = matchingRightGrid?.cells[idx] ?? right
                    return applyOperation(op, left: child, right: rhs, vertical: vertical, depth: depth + 1)
                }
                out.grid = g
            }
            return out
        }

        func evalCell(at path: CellPath, depth: Int = 0) -> Cell? {
            guard depth <= TreeSheetsConstants.maxDepth + 16,
                  let current = sheet.root.cell(at: path) else {
                return nil
            }
            guard let initialGrid = current.grid else {
                if current.type == 4 {
                    if let v = vars[current.text] {
                        return v
                    }
                    _ = fail(at: path, "Unknown variable: " + current.text)
                    var errCell = Cell(inheritingStyleFrom: current)
                    errCell.text = "**Variable Load Error**"
                    return errCell
                }
                if current.type == 6 {
                    var evaluated = current
                    evaluated.text = formulaResults[path] ?? current.text
                    evaluated.type = 0
                    return evaluated
                }
                return current.type == 0 ? current : nil
            }

            var allData = true
            var acc: Cell? = nil

            func runLine(indices: [Int], vertical: Bool) {
                acc = nil
                var k = 0
                while k < indices.count {
                    let index = indices[k]
                    let childPath = path + [index]
                    guard let n = sheet.root.cell(at: childPath) else {
                        k += 1
                        continue
                    }
                    let t = n.type
                    allData = allData && (t == 0 || t == 4 || t == 6)

                    if t == 2 {
                        if vertical {
                            k += 1
                            continue
                        }
                        if acc == nil || (acc!.grid == nil && acc!.text.isEmpty) {
                            acc = evalCell(at: childPath, depth: depth + 1)
                        }
                        guard let currentAcc = acc else {
                            k += 1
                            continue
                        }
                        if !n.text.isEmpty {
                            vars[n.text] = currentAcc
                        }
                        if let ng = n.grid,
                           let ag = currentAcc.grid,
                           ag.cols == ng.cols && ag.rows == ng.rows {
                            for (i, sub) in ng.cells.enumerated() where !sub.text.isEmpty {
                                vars[sub.text] = ag.cells[i]
                            }
                        }
                    } else if t == 3 || t == 5 {
                        if vertical == (t == 5) {
                            var updated = acc ?? Cell(inheritingStyleFrom: current)
                            updated.type = t
                            sheet.root.modifyCell(at: childPath) { $0 = updated }
                        } else {
                            acc = n
                        }
                    } else if t == 1 {
                        let op = n.text
                        let arity: Int
                        if op == "if" {
                            arity = 3
                        } else if binaryOperations[op] != nil {
                            arity = 2
                        } else if unaryOperations.contains(op) {
                            arity = 1
                        } else {
                            arity = 0
                        }

                        if arity == 0 {
                            acc = fail(at: childPath, "Unknown operation: " + op)
                            k += 1
                            continue
                        }
                        guard let currentAcc = acc else {
                            acc = fail(at: childPath, "Operation has no input: " + op)
                            k += 1
                            continue
                        }
                        if k + arity > indices.count {
                            acc = fail(at: childPath, "Missing argument: " + op)
                            k += 1
                            continue
                        }
                        if arity == 3 {
                            let cond = jsParseFloat(currentAcc.text)
                            if !currentAcc.text.isEmpty {
                                let branchOffset = (cond != 0) ? 1 : 2
                                acc = evalCell(at: path + [indices[k + branchOffset]], depth: depth + 1)
                            }
                        } else {
                            let right = (arity == 2) ? evalCell(at: path + [indices[k + 1]], depth: depth + 1) : nil
                            if arity == 1 || right != nil {
                                acc = applyOperation(op, left: currentAcc, right: right, vertical: vertical, depth: depth + 1)
                            }
                        }
                        k += arity - 1
                    } else {
                        acc = evalCell(at: childPath, depth: depth + 1)
                    }
                    k += 1
                }
            }

            if initialGrid.cols > 1 || initialGrid.rows == 1 {
                for y in 0..<initialGrid.rows {
                    let rowIndices = (0..<initialGrid.cols).map { y * initialGrid.cols + $0 }
                    runLine(indices: rowIndices, vertical: false)
                }
            }
            if initialGrid.rows > 1 {
                for x in 0..<initialGrid.cols {
                    let colIndices = (0..<initialGrid.rows).map { $0 * initialGrid.cols + x }
                    runLine(indices: colIndices, vertical: true)
                }
            }

            if !allData {
                return acc
            }

            guard var refreshed = sheet.root.cell(at: path), let refreshedGrid = refreshed.grid else {
                return nil
            }
            var mappedCells = refreshedGrid.cells
            for i in 0..<mappedCells.count {
                if let evaluatedChild = evalCell(at: path + [i], depth: depth + 1) {
                    mappedCells[i] = evaluatedChild
                }
            }
            refreshed.grid?.cells = mappedCells
            return refreshed
        }

        let evaluatedRoot = evalCell(at: rootPath)
        return ProgramEvaluationResult(
            vars: vars,
            error: firstError,
            failedPath: failedPath,
            result: evaluatedRoot
        )
    }
}
