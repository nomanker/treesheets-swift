import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import TreeSheetsCore

private typealias Picture = TreeSheetsCore.Picture

final class UpstreamUnitAndFormulaCrossCheckTests: XCTestCase {
    private static let tsProjectRoot = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet"
    private static let examplesDirectory = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/examples"
    private static let scriptsDirectory = "/Users/nomanker/workspace/handdrawn-video-iterations/round-17/project/treesheet/upstream/TS/scripts"

    // MARK: - Shared Helpers

    private func makeReference(_ cell: inout Cell, kind: String) -> String {
        let id = TreeSheetsNodeContent.ensureNodeId(&cell)
        let rawTitle = cell.text.isEmpty ? (kind == "grid" ? "TreeSheets" : "Image") : cell.text
        var escaped = ""
        for ch in rawTitle {
            if ch == "\\" || ch == "[" || ch == "]" {
                escaped.append("\\")
            }
            escaped.append(ch)
        }
        return (kind == "image" ? "!" : "") + "[\(escaped)](treesheets:\(kind)/\(id))"
    }

    private func branch(_ text: String, _ children: Cell...) -> Cell {
        var c = Cell(text: text)
        if !children.isEmpty {
            c.grid = try! Grid(cols: 1, rows: children.count, cells: children)
        }
        return c
    }

    @discardableResult
    private func runEdit(
        _ id: String,
        on d: SheetDocument,
        recursive: Bool = false,
        thin: Bool = true,
        width: Int = 80
    ) throws -> Bool {
        var opts = EditCommandOptions(recursive: recursive, thin: thin, width: width)
        return try TreeSheetsEditCommands.execute(id, on: d, options: &opts)
    }

    private func caretPair(_ d: SheetDocument) -> [Int]? {
        guard let e = d.editing else { return nil }
        return [e.caret.start, e.caret.end]
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }

    private func discoverAllUpstreamCTSFiles() throws -> [URL] {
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
        for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "cts" {
            urls.append(fileURL)
        }
        return urls.sorted { $0.path < $1.path }
    }

    private func runTSXScript(_ script: String, env extraEnv: [String: String] = [:]) throws -> Data {
        let tsxPath = "\(Self.tsProjectRoot)/node_modules/.bin/tsx"
        guard FileManager.default.isExecutableFile(atPath: tsxPath) else {
            throw XCTSkip("tsx not found at \(tsxPath)")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: tsxPath)
        process.arguments = ["-e", script]

        var environment = ProcessInfo.processInfo.environment
        let existingPath = environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(existingPath)"
        for (k, v) in extraEnv {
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

        if process.terminationStatus != 0 {
            let stdout = String(decoding: outData, as: UTF8.self)
            let stderr = String(decoding: errData, as: UTF8.self)
            XCTFail("tsx failed with status \(process.terminationStatus):\nSTDOUT:\n\(stdout)\nSTDERR:\n\(stderr)")
        }
        return outData
    }

    private struct SerializedEvalCell: Codable, Equatable {
        var text: String
        var type: Int
        var gridDims: [Int]?
        var children: [SerializedEvalCell]?
    }

    private struct SerializedViewSnapshot: Codable, Equatable {
        var path: String
        var type: Int
        var cell: SerializedEvalCell
    }

    private struct SerializedEvaluationPass: Codable, Equatable {
        var formulas: [String: String]
        var error: String
        var failedPath: String?
        var vars: [String: SerializedEvalCell]
        var views: [SerializedViewSnapshot]
        var result: SerializedEvalCell?
    }

    private struct SerializedFileCrossCheck: Codable, Equatable {
        var pass1: SerializedEvaluationPass
        var pass2: SerializedEvaluationPass
    }

    private func serializeCell(_ cell: Cell) -> SerializedEvalCell {
        if let g = cell.grid {
            return SerializedEvalCell(
                text: cell.text,
                type: Int(cell.type),
                gridDims: [g.cols, g.rows],
                children: g.cells.map(serializeCell)
            )
        }
        return SerializedEvalCell(
            text: cell.text,
            type: Int(cell.type),
            gridDims: nil,
            children: nil
        )
    }

    private func evaluateSwiftPasses(on initialSheet: Sheet) -> SerializedFileCrossCheck {
        func runSinglePass(sheet inputSheet: Sheet, previous: [String: Cell]) -> (pass: SerializedEvaluationPass, rawVars: [String: Cell]) {
            let fMap = TreeSheetsFormulas.evaluateAll(in: inputSheet, variables: previous)
            var formulasByKey: [String: String] = [:]
            for (path, val) in fMap {
                formulasByKey[path.map(String.init).joined(separator: ".")] = val
            }

            var mutableSheet = inputSheet
            let pRes = TreeSheetsProgram.evaluate(in: &mutableSheet, previous: previous)

            var serializedVars: [String: SerializedEvalCell] = [:]
            for (name, varCell) in pRes.vars {
                serializedVars[name] = serializeCell(varCell)
            }

            var views: [SerializedViewSnapshot] = []
            mutableSheet.root.walk { c, path in
                if c.type == 3 || c.type == 5 {
                    views.append(SerializedViewSnapshot(
                        path: path.map(String.init).joined(separator: "."),
                        type: Int(c.type),
                        cell: serializeCell(c)
                    ))
                }
            }

            let failedKey = pRes.failedPath.map { $0.map(String.init).joined(separator: ".") }
            let pass = SerializedEvaluationPass(
                formulas: formulasByKey,
                error: pRes.error,
                failedPath: failedKey,
                vars: serializedVars,
                views: views,
                result: pRes.result.map(serializeCell)
            )
            return (pass, pRes.vars)
        }

        let (pass1, vars1) = runSinglePass(sheet: initialSheet, previous: [:])
        let (pass2, _) = runSinglePass(sheet: initialSheet, previous: vars1)
        return SerializedFileCrossCheck(pass1: pass1, pass2: pass2)
    }

    private var tsCrossCheckRunnerScript: String {
        """
        import { readFileSync } from 'node:fs';
        import { readCTS } from '\(Self.tsProjectRoot)/src/core/cts';
        import { formulas } from '\(Self.tsProjectRoot)/src/core/formulas';
        import { evaluate } from '\(Self.tsProjectRoot)/src/core/program';
        import { walk, type Cell, type Sheet } from '\(Self.tsProjectRoot)/src/core/model';

        type SerializedCell = {
          text: string;
          type: number;
          gridDims: [number, number] | null;
          children: SerializedCell[] | null;
        };

        function serializeCell(c: Cell): SerializedCell {
          if (c.grid) {
            return {
              text: c.text,
              type: c.type,
              gridDims: [c.grid.cols, c.grid.rows],
              children: c.grid.cells.map(serializeCell),
            };
          }
          return { text: c.text, type: c.type, gridDims: null, children: null };
        }

        function runPass(rawBytes: Uint8Array, previous?: Map<string, Cell>) {
          const doc: Sheet = readCTS(rawBytes);
          const pathMap = new Map<Cell, string>();
          for (const [c, p] of walk(doc.root)) {
            pathMap.set(c, p.join('.'));
          }
          const fRes = formulas(doc, previous);
          const formulasObj: Record<string, string> = {};
          for (const [cell, val] of fRes.entries()) {
            const key = pathMap.get(cell);
            if (key !== undefined) formulasObj[key] = val;
          }

          const pRes = evaluate(doc, previous);
          let failedPath: string | null = null;
          if (pRes.failedCell) {
            for (const [c, p] of walk(doc.root)) {
              if (c === pRes.failedCell) {
                failedPath = p.join('.');
                break;
              }
            }
          }

          const varsObj: Record<string, SerializedCell> = {};
          for (const [k, v] of pRes.vars.entries()) {
            varsObj[k] = serializeCell(v);
          }

          const views: { path: string; type: number; cell: SerializedCell }[] = [];
          for (const [c, p] of walk(doc.root)) {
            if (c.type === 3 || c.type === 5) {
              views.push({ path: p.join('.'), type: c.type, cell: serializeCell(c) });
            }
          }

          return {
            pass: {
              formulas: formulasObj,
              error: pRes.error,
              failedPath,
              vars: varsObj,
              views,
              result: pRes.result ? serializeCell(pRes.result) : null,
            },
            rawVars: pRes.vars,
          };
        }

        const files: string[] = JSON.parse(readFileSync(process.env.FILES_JSON_PATH!, 'utf8'));
        const output: Record<string, unknown> = {};
        for (const filePath of files) {
          const raw = new Uint8Array(readFileSync(filePath));
          const p1 = runPass(raw, undefined);
          const p2 = runPass(raw, p1.rawVars);
          output[filePath] = { pass1: p1.pass, pass2: p2.pass };
        }
        process.stdout.write(JSON.stringify(output));
        """
    }

    // MARK: - 1. Cross-Check Formula & Programmatic Evaluation Cell-by-Cell Against TypeScript

    func testAll37UpstreamCTSFormulaAndProgramCrossCheckAgainstTypeScript() throws {
        let files = try discoverAllUpstreamCTSFiles()
        XCTAssertEqual(files.count, 37, "Expected all 37 upstream .cts example files")

        // Ensure all required examples are included
        let requiredSuffixes = [
            "complex_eval.cts",
            "operation-reference.cts",
            "operation-reference-ko.cts",
            "sales.cts",
            "simple_graph.cts",
            "work_breakdown_structure.cts",
            "unicode_test.cts",
            "tutorial.cts",
            "tutorial-zh.cts",
            "todo_calendar.cts",
            "contrib/Procrastination.cts",
            "contrib/what-i-like-about-treesheets.cts"
        ]
        for suffix in requiredSuffixes {
            XCTAssertTrue(
                files.contains { $0.path.hasSuffix("/" + suffix) },
                "Missing required upstream fixture \(suffix)"
            )
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-formula-crosscheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let filesListURL = tempDir.appendingPathComponent("files.json")
        try JSONSerialization.data(withJSONObject: files.map(\.path)).write(to: filesListURL)

        let tsJSONData = try runTSXScript(tsCrossCheckRunnerScript, env: ["FILES_JSON_PATH": filesListURL.path])
        let tsResults = try JSONDecoder().decode([String: SerializedFileCrossCheck].self, from: tsJSONData)
        XCTAssertEqual(tsResults.count, 37)

        var totalFormulaAssertions = 0
        var totalViewAssertions = 0
        var totalVarAssertions = 0

        for fileURL in files {
            let relName = fileURL.path.replacingOccurrences(of: Self.examplesDirectory + "/", with: "")
            let tsCheck = try XCTUnwrap(tsResults[fileURL.path], "Missing TS result for \(relName)")
            let swiftSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: fileURL))
            let swiftCheck = evaluateSwiftPasses(on: swiftSheet)

            // Pass 1 (initial evaluation)
            XCTAssertEqual(swiftCheck.pass1.formulas, tsCheck.pass1.formulas, "Pass 1 formulas mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass1.error, tsCheck.pass1.error, "Pass 1 program error mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass1.failedPath, tsCheck.pass1.failedPath, "Pass 1 failedPath mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass1.vars, tsCheck.pass1.vars, "Pass 1 program vars mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass1.views, tsCheck.pass1.views, "Pass 1 view cells mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass1.result, tsCheck.pass1.result, "Pass 1 root result mismatch in \(relName)")

            // Pass 2 (re-evaluation with Pass 1's variables, e.g. tutorial.cts `=Answer * 2` -> `18`)
            XCTAssertEqual(swiftCheck.pass2.formulas, tsCheck.pass2.formulas, "Pass 2 formulas mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass2.error, tsCheck.pass2.error, "Pass 2 program error mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass2.failedPath, tsCheck.pass2.failedPath, "Pass 2 failedPath mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass2.vars, tsCheck.pass2.vars, "Pass 2 program vars mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass2.views, tsCheck.pass2.views, "Pass 2 view cells mismatch in \(relName)")
            XCTAssertEqual(swiftCheck.pass2.result, tsCheck.pass2.result, "Pass 2 root result mismatch in \(relName)")

            totalFormulaAssertions += tsCheck.pass1.formulas.count + tsCheck.pass2.formulas.count
            totalViewAssertions += tsCheck.pass1.views.count + tsCheck.pass2.views.count
            totalVarAssertions += tsCheck.pass1.vars.count + tsCheck.pass2.vars.count
        }

        XCTAssertGreaterThan(totalFormulaAssertions, 300)
        XCTAssertGreaterThan(totalViewAssertions, 150)
        XCTAssertGreaterThan(totalVarAssertions, 40)
    }

    func testSyntheticEdgeCaseFormulasAndProgramsCrossCheckAgainstTypeScript() throws {
        var doc = Sheet.makeEmpty(cols: 1, rows: 12)

        // Row 0: Named data grids ("Sales, Q1", "Net Matrix", forward formula-named grid "='DynGrid'", shadowed nested grid)
        var dataHolder = Cell(text: "Fixtures", grid: try Grid(cols: 4, rows: 1))
        var salesQ1 = Cell(text: "Sales, Q1", grid: try Grid(cols: 2, rows: 3))
        salesQ1.grid![0, 0].text = "10.5"
        salesQ1.grid![1, 0].text = "20.25"
        salesQ1.grid![0, 1].text = "ignore_me"
        salesQ1.grid![1, 1].text = "-5.75"
        salesQ1.grid![0, 2] = Cell(text: "=100", type: 6)
        var nestedInSales = Cell(text: "50", grid: try Grid(cols: 1, rows: 2))
        nestedInSales.grid!.cells[0].text = "7"
        nestedInSales.grid!.cells[1] = Cell(text: "=999", type: 6) // nested formula skipped by TREESUM!
        salesQ1.grid![1, 2] = nestedInSales
        dataHolder.grid!.cells[0] = salesQ1

        var netMatrix = Cell(text: "Net Matrix", grid: try Grid(cols: 2, rows: 2))
        netMatrix.grid![0, 0] = Cell(text: "SubA", grid: try Grid(cols: 2, rows: 1, cells: [Cell(text: "3"), Cell(text: "4")]))
        netMatrix.grid![1, 0] = Cell(text: "SubB", grid: try Grid(cols: 2, rows: 1, cells: [Cell(text: "5"), Cell(text: "6")]))
        netMatrix.grid![0, 1].text = "1e308"
        netMatrix.grid![1, 1].text = "1e308"
        dataHolder.grid!.cells[1] = netMatrix

        var singleText = Cell(text: "LabelBox", grid: try Grid(cols: 1, rows: 2))
        singleText.grid!.cells[0].text = ""
        singleText.grid!.cells[1].text = "  Hello_🦊_a\u{0301}_İ  "
        dataHolder.grid!.cells[2] = singleText

        var forwardNamed = Cell(text: "='DynGrid'", type: 6, grid: try Grid(cols: 1, rows: 2))
        forwardNamed.grid!.cells[0].text = "11"
        forwardNamed.grid!.cells[1].text = "31"
        dataHolder.grid!.cells[3] = forwardNamed
        doc.root.grid!.cells[0] = dataHolder

        // Row 1: Exhaustive formula battery (precedence, formatting, errors, text functions, aggregations, subsets, cycles)
        let formulaExpressions = [
            "=-2*3+4&':'&10/4-0.5",
            "=--+--5.5",
            "=5e-11",
            "=-5e-11",
            "=-1e-12",
            "=1.00000000005",
            "=999999999999999900000",
            "=1e20",
            "=1e21",
            "=-1e30",
            "=1/3",
            "=2/3",
            "=1/0",
            "=1e308*1e308",
            "=1/(1e308*1e308)",
            "='abc'+1",
            "=UnknownGrid",
            "=BOGUSFN(1)",
            "=ComputedScalar * 3",
            "=GridVarB + 5",
            "=SUM(\"Sales, Q1\")",
            "=AVG(\"Sales, Q1\")",
            "=AVERAGE(\"Sales, Q1\")",
            "=MEDIAN(\"Sales, Q1\")",
            "=MIN(\"Sales, Q1\")",
            "=MAX(\"Sales, Q1\")",
            "=COUNT(\"Sales, Q1\")",
            "=TREESUM(\"Sales, Q1\")",
            "=TREEAVERAGE(\"Sales, Q1\")",
            "=TREEMEDIAN(\"Sales, Q1\")",
            "=TREECOUNT(\"Sales, Q1\")",
            "=SUM(SUBSET(\"Sales, Q1\", 0-1, 0-1))",
            "=SUM(TREESUBSET(\"Sales, Q1\", -, -, 1-))",
            "=TREESUM(TREESUBSET(\"Sales, Q1\", -, -, 0))",
            "=SUM(SUBSET(SUBSET(Net Matrix, 0-1, 0), 1, 0))",
            "=AVG(SUBSET(Net Matrix, 0-1, 1))",
            "=MEDIAN(SUBSET(Net Matrix, 0-1, 1))",
            "=SUBSET(\"Sales, Q1\", 999999999999999999999, 0)",
            "=SUM(DynGrid)",
            "=LEN(LabelBox) & ',' & LEFT(TRIM(LabelBox), 7) & ',' & RIGHT(TRIM(LabelBox), 4)",
            "=MID(TRIM(LabelBox), 7, 2) & '|' & LOWER(TRIM(LabelBox)) & '|' & UPPER(TRIM(LabelBox))",
            "=SUBSTITUTE(TRIM(LabelBox), 'a', 'X') & '|' & SUBSTITUTE('aba', '', 'Z')",
            "='It''s ' & TITLE()",
            "=MID('abc', 0, 1)",
            "=LEFT('abc', -1)",
            "=LEN('a', 'b')",
            "=1 + "
        ]
        var formulaBank = Cell(text: "FormulaBank", grid: try Grid(cols: 1, rows: formulaExpressions.count))
        for (idx, expr) in formulaExpressions.enumerated() {
            formulaBank.grid!.cells[idx] = Cell(text: expr, type: 6)
        }
        doc.root.grid!.cells[1] = formulaBank

        // Row 2: Cycle pair
        var cycleHolder = Cell(text: "Cycles", grid: try Grid(cols: 2, rows: 1))
        cycleHolder.grid!.cells[0] = Cell(text: "Cyc1", grid: try Grid(cols: 1, rows: 1, cells: [Cell(text: "=Cyc2", type: 6)]))
        cycleHolder.grid!.cells[1] = Cell(text: "Cyc2", grid: try Grid(cols: 1, rows: 1, cells: [Cell(text: "=Cyc1", type: 6)]))
        doc.root.grid!.cells[2] = cycleHolder

        // Row 3: Program horizontal pipeline assigning `ComputedScalar`
        var prog1 = Cell(text: "ProgScalar", grid: try Grid(cols: 5, rows: 1))
        prog1.grid![0, 0] = Cell(text: "=6+1", type: 6)
        prog1.grid![1, 0] = Cell(text: "*", type: 1)
        prog1.grid![2, 0] = Cell(text: "6", type: 0)
        prog1.grid![3, 0] = Cell(text: "ComputedScalar", type: 2)
        prog1.grid![4, 0] = Cell(text: "", type: 3)
        doc.root.grid!.cells[3] = prog1

        // Row 8: Horizontal viewH chaining directly into a vertical viewV column!
        var progChainHV = Cell(text: "ProgChainHV", grid: try Grid(cols: 2, rows: 3))
        progChainHV.grid![0, 0].text = "20"
        progChainHV.grid![1, 0] = Cell(text: "", type: 3) // receives 20 horizontally
        progChainHV.grid![1, 1] = Cell(text: "inc", type: 1) // increments 20 -> 21 vertically
        progChainHV.grid![1, 2] = Cell(text: "", type: 5) // vertical view receives 21!
        doc.root.grid!.cells[8] = progChainHV

        // Row 4: Program destructuring grid assignment (`GridVarA`, `GridVarB`) + elementwise binary op + transpose
        var progGridAssign = Cell(text: "ProgGridAssign", grid: try Grid(cols: 5, rows: 1))
        progGridAssign.grid!.cells[0] = Cell(
            text: "",
            grid: try Grid(cols: 2, rows: 1, cells: [Cell(text: "12"), Cell(text: "34")])
        )
        progGridAssign.grid!.cells[1] = Cell(text: "+", type: 1)
        progGridAssign.grid!.cells[2] = Cell(
            text: "",
            grid: try Grid(cols: 2, rows: 1, cells: [Cell(text: "3"), Cell(text: "6")])
        )
        var varNamesCell = Cell(text: "WholeVec", type: 2, grid: try Grid(cols: 2, rows: 1))
        varNamesCell.grid!.cells[0].text = "GridVarA"
        varNamesCell.grid!.cells[1].text = "GridVarB"
        progGridAssign.grid!.cells[3] = varNamesCell
        progGridAssign.grid!.cells[4] = Cell(text: "", type: 3)
        doc.root.grid!.cells[4] = progGridAssign

        // Row 5: Program 2D horizontal vs vertical aggregations (`sum` with text vs `avg`/`median`/`min`/`max`) & `transpose`
        var mat2D = Cell(text: "", grid: try Grid(cols: 2, rows: 2))
        mat2D.grid![0, 0].text = "10"
        mat2D.grid![1, 0].text = "bad"
        mat2D.grid![0, 1].text = "30"
        mat2D.grid![1, 1].text = "20"

        var progAggH = Cell(text: "ProgAggH", grid: try Grid(cols: 7, rows: 1))
        progAggH.grid!.cells[0] = mat2D
        progAggH.grid!.cells[1] = Cell(text: "sum", type: 1)
        progAggH.grid!.cells[2] = Cell(text: "", type: 3)
        progAggH.grid!.cells[3] = mat2D
        progAggH.grid!.cells[4] = Cell(text: "avg", type: 1)
        progAggH.grid!.cells[5] = Cell(text: "transpose", type: 1)
        progAggH.grid!.cells[6] = Cell(text: "", type: 3)
        doc.root.grid!.cells[5] = progAggH

        var progAggV = Cell(text: "ProgAggV", grid: try Grid(cols: 2, rows: 1))
        var colSumV = Cell(text: "ColSum", grid: try Grid(cols: 1, rows: 3))
        colSumV.grid![0, 0] = mat2D
        colSumV.grid![0, 1] = Cell(text: "sum", type: 1)
        colSumV.grid![0, 2] = Cell(text: "", type: 5)
        var colMedV = Cell(text: "ColMed", grid: try Grid(cols: 1, rows: 3))
        colMedV.grid![0, 0] = mat2D
        colMedV.grid![0, 1] = Cell(text: "median", type: 1)
        colMedV.grid![0, 2] = Cell(text: "", type: 5)
        progAggV.grid!.cells = [colSumV, colMedV]
        doc.root.grid!.cells[6] = progAggV

        // Row 7: Program comparisons (`<`, `>`, `<=`, `>=`, `=`, `==`, `!=`, `<>`), `/ 0`, `neg`, `graph`, and `if`
        var progOps = Cell(text: "ProgOps", grid: try Grid(cols: 6, rows: 5))
        // Row 0: 5 / 0 -> 0 -> == 0 -> 1 -> viewH
        progOps.grid![0, 0].text = "5"
        progOps.grid![1, 0] = Cell(text: "/", type: 1)
        progOps.grid![2, 0].text = "0"
        progOps.grid![3, 0] = Cell(text: "==", type: 1)
        progOps.grid![4, 0].text = "0"
        progOps.grid![5, 0] = Cell(text: "", type: 3)
        // Row 1: 4 <> 4 -> 0 -> if 'yes' 'no' -> 'no' -> viewH
        progOps.grid![0, 1].text = "0"
        progOps.grid![1, 1] = Cell(text: "if", type: 1)
        progOps.grid![2, 1].text = "yes"
        progOps.grid![3, 1].text = "no"
        progOps.grid![4, 1] = Cell(text: "", type: 3)
        // Row 2: 'nonnum' -> if 'truthyNaN' 'falsy' -> viewH (NaN !== 0 is true!)
        progOps.grid![0, 2].text = "nonnum"
        progOps.grid![1, 2] = Cell(text: "if", type: 1)
        progOps.grid![2, 2].text = "truthyNaN"
        progOps.grid![3, 2].text = "falsy"
        progOps.grid![4, 2] = Cell(text: "", type: 3)
        // Row 3: 4.9 -> graph -> '||||' -> viewH
        progOps.grid![0, 3].text = "4.9"
        progOps.grid![1, 3] = Cell(text: "graph", type: 1)
        progOps.grid![2, 3] = Cell(text: "", type: 3)
        progOps.grid![3, 3].text = "-7"
        progOps.grid![4, 3] = Cell(text: "neg", type: 1)
        progOps.grid![5, 3] = Cell(text: "", type: 3)
        // Row 4: variable read (`ComputedScalar` + missing variable `MissingVar`)
        progOps.grid![0, 4] = Cell(text: "ComputedScalar", type: 4)
        progOps.grid![1, 4] = Cell(text: "+", type: 1)
        progOps.grid![2, 4] = Cell(text: "GridVarB", type: 4)
        progOps.grid![3, 4] = Cell(text: "", type: 3)
        progOps.grid![4, 4] = Cell(text: "MissingVar", type: 4)
        progOps.grid![5, 4] = Cell(text: "", type: 3)
        doc.root.grid!.cells[7] = progOps

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-synth-crosscheck-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let synthCTSURL = tempDir.appendingPathComponent("synthetic.cts")
        try TreeSheetsCTS.writeCTS(doc).write(to: synthCTSURL)

        let filesListURL = tempDir.appendingPathComponent("files.json")
        try JSONSerialization.data(withJSONObject: [synthCTSURL.path]).write(to: filesListURL)

        let tsJSONData = try runTSXScript(tsCrossCheckRunnerScript, env: ["FILES_JSON_PATH": filesListURL.path])
        let tsResults = try JSONDecoder().decode([String: SerializedFileCrossCheck].self, from: tsJSONData)
        let tsCheck = try XCTUnwrap(tsResults[synthCTSURL.path])

        let reloadedSwift = try TreeSheetsCTS.readCTS(Data(contentsOf: synthCTSURL))
        let swiftCheck = evaluateSwiftPasses(on: reloadedSwift)

        XCTAssertEqual(swiftCheck.pass1.formulas, tsCheck.pass1.formulas)
        XCTAssertEqual(swiftCheck.pass1.error, tsCheck.pass1.error)
        XCTAssertEqual(swiftCheck.pass1.failedPath, tsCheck.pass1.failedPath)
        XCTAssertEqual(swiftCheck.pass1.vars, tsCheck.pass1.vars)
        XCTAssertEqual(swiftCheck.pass1.views, tsCheck.pass1.views)
        XCTAssertEqual(swiftCheck.pass1.result, tsCheck.pass1.result)

        XCTAssertEqual(swiftCheck.pass2.formulas, tsCheck.pass2.formulas)
        XCTAssertEqual(swiftCheck.pass2.error, tsCheck.pass2.error)
        XCTAssertEqual(swiftCheck.pass2.failedPath, tsCheck.pass2.failedPath)
        XCTAssertEqual(swiftCheck.pass2.vars, tsCheck.pass2.vars)
        XCTAssertEqual(swiftCheck.pass2.views, tsCheck.pass2.views)
        XCTAssertEqual(swiftCheck.pass2.result, tsCheck.pass2.result)

        // Spot-check key transitions between Pass 1 and Pass 2
        XCTAssertEqual(swiftCheck.pass1.formulas["1.18"], "#N/A")   // =ComputedScalar * 3 before program run
        XCTAssertEqual(swiftCheck.pass2.formulas["1.18"], "126")    // 42 * 3 after program run!
        XCTAssertEqual(swiftCheck.pass1.formulas["1.19"], "#N/A")   // =GridVarB + 5 before program run
        XCTAssertEqual(swiftCheck.pass2.formulas["1.19"], "45")     // 40 + 5 after program run!
        XCTAssertEqual(swiftCheck.pass1.error, "Unknown variable: MissingVar")
    }

    // MARK: - 2. `legacy-notes.test.ts` Complete 1:1 Suite

    func testLegacyNotesClearingAndExpandingPreservesMarkdownOnlyCellsAndNotes() throws {
        var doc = Sheet.makeEmpty(cols: 2, rows: 2)
        doc.root.grid!.cells[0].text = "Delete"
        doc.root.grid!.cells[1].markdown = "Body only"
        doc.root.grid!.cells[2].note = "Note only"

        _ = try TreeSheetsGrids.removeCells(in: &doc)
        XCTAssertEqual([doc.root.grid!.cols, doc.root.grid!.rows], [2, 2])
        XCTAssertEqual(doc.root.grid!.cells[1].markdown, "Body only")
        XCTAssertEqual(doc.root.grid!.cells[2].note, "Note only")

        var pasted = try Grid(cols: 2, rows: 1)
        pasted.cells[0].text = "First"
        pasted.cells[1].text = "Second"
        try TreeSheetsGrids.pasteBlock(in: &doc, source: pasted)

        XCTAssertEqual(Array(doc.root.grid!.cells.prefix(3)).map(\.text), ["First", "Second", ""])
        XCTAssertEqual(doc.root.grid!.cells[2].markdown, "Body only")
        XCTAssertEqual(doc.root.grid!.cells[3].note, "Note only")
    }

    func testLegacyNotesBodySurvivesCTSEditingWhileClassicZoomStopsAtContainingGrid() throws {
        var sheetData = Sheet.makeEmpty(cols: 1, rows: 1)
        sheetData.root.grid!.cells[0].grid = try Grid(cols: 2, rows: 1)
        sheetData.root.grid!.cells[0].grid!.cells[0].markdown = "### 费用"
        _ = TreeSheetsNodeContent.ensureNodeId(&sheetData.root.grid!.cells[0].grid!.cells[0])

        let d = SheetDocument(doc: sheetData)
        d.reveal([0, 0])
        XCTAssertTrue(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0])
        XCTAssertFalse(d.zoom(1))
        XCTAssertEqual(d.doc.view, [0])

        let reopened = SheetDocument(doc: try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(d.doc)))
        XCTAssertEqual(reopened.doc.view, [0])
        XCTAssertEqual(reopened.one?.markdown, "### 费用")
        XCTAssertFalse(reopened.zoom(1))

        reopened.arrow(dx: 1, dy: 0, shift: false, thin: false)
        reopened.maintainView()
        XCTAssertEqual(reopened.sel?.x, 1)
        XCTAssertEqual(reopened.doc.view, [0])
    }

    func testLegacyNotesMarkdownAndNormalNoteIndependentAndCollisionSafeAcrossCTS() throws {
        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        var c = doc.root.grid!.cells[0]
        c.text = "计划"
        c.note = "a\n<!-- treesheets-ts:body/0 -->\nb\n<!-- treesheets-ts:body/1 -->\nc"
        c.markdown = "# 计划\n\n第二段"
        let id = TreeSheetsNodeContent.ensureNodeId(&c)
        doc.root.grid!.cells[0] = c

        let encoded = TreeSheetsNodeContent.encodeNote(c)
        XCTAssertTrue(encoded.contains("\"body\":2"), "Expected collision-avoiding body/2 separator in \(encoded)")

        let loaded = try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(doc)).root.grid!.cells[0]
        XCTAssertEqual(loaded.note, c.note)
        XCTAssertEqual(loaded.markdown, c.markdown)
        XCTAssertEqual(loaded.nodeId, id)

        var ordinary = Cell()
        ordinary.note = "<!-- treesheets-ts:node/1 {} -->\nordinary"
        var decoded = Cell()
        TreeSheetsNodeContent.decodeNote(into: &decoded, rawNote: TreeSheetsNodeContent.encodeNote(ordinary))
        XCTAssertEqual(decoded.note, ordinary.note)
        XCTAssertNil(decoded.markdown)
        XCTAssertNil(decoded.nodeId)

        // Malformed metadata (boolean body or invalid UUID) must preserve raw note untouched
        for rawSpoof in [
            "<!-- treesheets-ts:node/1 {\"body\":true} -->\n\n<!-- treesheets-ts:body/1 -->\ntext",
            "<!-- treesheets-ts:node/1 {\"id\":\"not-a-uuid\"} -->\nplain"
        ] {
            var target = Cell()
            TreeSheetsNodeContent.decodeNote(into: &target, rawNote: rawSpoof)
            XCTAssertEqual(target.note, rawSpoof)
            XCTAssertNil(target.markdown)
            XCTAssertNil(target.nodeId)
        }
    }

    // MARK: - 3. `hierarchy.test.ts` & `HIERARCHY_SWAP.md` Complete 1:1 Suite

    func testHierarchySwapMergesAllMatchingDescendantsRetainsNotesAndReferencesAndUndoes() throws {
        var doc = Sheet.makeEmpty(cols: 1, rows: 3)
        var red1 = branch("Red", branch("Crimson"))
        var red2 = branch("Red", branch("Scarlet"))
        red1.note = "First\n\nShared"
        red2.note = "Shared\n\nSecond"

        let red1Ref = makeReference(&red1, kind: "grid")
        let red2Ref = makeReference(&red2, kind: "grid")

        var warm = branch("Warm", red1, branch("Orange"))
        let warmRef = makeReference(&warm, kind: "grid")
        warm.markdown = warmRef
        doc.root.markdown = red1Ref + "\n" + red2Ref
        doc.root.grid!.cells = [
            warm,
            branch("Cool", branch("Blue")),
            branch("Mixed", branch("Purple", red2))
        ]
        doc.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        doc.view = [0]

        let before = doc
        let d = SheetDocument(doc: doc)
        try runEdit("HSWAP", on: d)

        XCTAssertEqual(d.one?.text, "Red")
        XCTAssertEqual(d.doc.view, [0])
        XCTAssertEqual(d.doc.root.grid!.cells.map(\.text), ["Warm", "Cool", "Red"])
        XCTAssertEqual(d.doc.root.grid!.cells[0].grid!.cells.map(\.text), ["Orange"])

        let promotedChildren = try XCTUnwrap(d.one?.grid?.cells)
        XCTAssertEqual(promotedChildren.count, 2)
        let underWarm = promotedChildren[0]
        let underMixed = promotedChildren[1]
        XCTAssertEqual(underWarm.text, "Warm")
        XCTAssertEqual(underWarm.grid?.cells[0].text, "Crimson")
        XCTAssertNotEqual(underWarm.nodeId, warm.nodeId)
        XCTAssertTrue(underWarm.markdown?.contains(underWarm.nodeId ?? "missing") == true)
        XCTAssertEqual(underMixed.grid?.cells[0].grid?.cells[0].text, "Scarlet")
        XCTAssertEqual(d.one?.note, "First\n\nShared\n\nSecond")
        XCTAssertEqual(d.doc.root.markdown, red1Ref + "\n" + red1Ref)

        var red1IdCount = 0
        d.doc.root.walk { cell, _ in
            if cell.nodeId == red1.nodeId { red1IdCount += 1 }
        }
        XCTAssertEqual(red1IdCount, 1)

        d.undo()
        XCTAssertEqual(d.doc, before)
        d.redo()
        XCTAssertEqual(d.doc.view, [])
        XCTAssertEqual(d.one?.text, "Red")
    }

    func testHierarchySwapKeepsHorizontalListHorizontalAndStopsAtRepeatedAncestor() throws {
        var doc = Sheet.makeEmpty(cols: 2, rows: 1)
        doc.root.grid!.cells = [branch("A", branch("Alice")), branch("B", branch("Bob"))]
        doc.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let d = SheetDocument(doc: doc)
        try runEdit("HSWAP", on: d)
        XCTAssertEqual([d.doc.root.grid!.cols, d.doc.root.grid!.rows], [2, 1])
        XCTAssertEqual(d.doc.root.grid!.cells.map(\.text), ["B", "Alice"])

        var repeated = Sheet.makeEmpty(cols: 1, rows: 1)
        repeated.root.grid!.cells[0] = branch("Tag", branch("Tag", branch("Item")))
        repeated.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let r = SheetDocument(doc: repeated)
        try runEdit("HSWAP", on: r)
        var walkedTexts: [String] = []
        r.doc.root.walk { cell, _ in walkedTexts.append(cell.text) }
        XCTAssertEqual(walkedTexts, ["", "Tag", "Tag", "Item"])
        XCTAssertEqual(r.sel, GridSelection())
    }

    func testHierarchySwapRejectsFlatSelectionOr2DParentOr2DGrandparentWithoutUndo() throws {
        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        doc.root.grid!.cells[0].grid = try Grid(cols: 2, rows: 2)
        doc.root.grid!.cells[0].grid!.cells[0].text = "Tag"
        let d = SheetDocument(doc: doc)
        d.markWritten(d.saveVersion)

        XCTAssertThrowsError(try runEdit("HSWAP", on: d)) { err in
            XCTAssertTrue(err.localizedDescription.contains("Cannot move"))
        }
        d.doc.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        XCTAssertThrowsError(try runEdit("HSWAP", on: d)) { err in
            XCTAssertTrue(err.localizedDescription.contains("from a Nx1"))
        }
        XCTAssertFalse(d.canUndo)
        XCTAssertFalse(d.dirty)

        // Also exercise 2D grandparent check ("into a Nx1 or 1xN grid")
        var gp2D = Sheet.makeEmpty(cols: 2, rows: 2)
        gp2D.root.grid!.cells[0] = branch("Holder", branch("Tag"))
        gp2D.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let d2 = SheetDocument(doc: gp2D)
        d2.markWritten(d2.saveVersion)
        XCTAssertThrowsError(try runEdit("HSWAP", on: d2)) { err in
            XCTAssertTrue(err.localizedDescription.contains("into a Nx1"))
        }
        XCTAssertFalse(d2.canUndo)
        XCTAssertFalse(d2.dirty)
    }

    func testHierarchySwapDocAllSevenReferenceTopologiesAndJamiePressCountMatrix() throws {
        // Example 4: Parallel tag merges with existing sub-hierarchies
        var ex4 = Sheet.makeEmpty(cols: 1, rows: 2)
        ex4.root.grid!.cells = [
            branch("branch1", branch("tag", branch("a"), branch("b"), branch("c"))),
            branch("branch2", branch("tag", branch("d"), branch("e"), branch("f")))
        ]
        ex4.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let d4 = SheetDocument(doc: ex4)
        try runEdit("HSWAP", on: d4)
        XCTAssertEqual(d4.doc.root.grid!.cells.map(\.text), ["tag"])
        let mergedTag = d4.doc.root.grid!.cells[0]
        XCTAssertEqual(mergedTag.grid?.cells.map(\.text), ["branch1", "branch2"])
        XCTAssertEqual(mergedTag.grid?.cells[0].grid?.cells.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(mergedTag.grid?.cells[1].grid?.cells.map(\.text), ["d", "e", "f"])

        // Example 5: Depth-varied `Departments -> Jamie` press-count matrix (2 presses shallow, 1 press mid, 3 presses deep)
        func makeDepartmentsSheet() -> Sheet {
            var s = Sheet.makeEmpty(cols: 1, rows: 1)
            s.root.grid!.cells[0] = branch(
                "Departments",
                branch("Sales", branch("Q4", branch("Jamie"))),
                branch("Support", branch("Jamie")),
                branch("Engineering", branch("Backend", branch("Team A", branch("Jamie"))))
            )
            return s
        }

        let expectedMergedPlain = "Departments\n  Jamie\n    Sales\n      Q4\n    Support\n    Engineering\n      Backend\n        Team A\n"

        // Case A: Shallow Jamie ([0, 0, 0, 0]) -> 2 presses
        let shallowDoc = SheetDocument(doc: makeDepartmentsSheet())
        shallowDoc.reveal([0, 0, 0, 0])
        try runEdit("HSWAP", on: shallowDoc)
        XCTAssertEqual(shallowDoc.doc.cell(at: [0, 0])?.grid?.cells.map(\.text), ["Jamie"])
        try runEdit("HSWAP", on: shallowDoc)
        XCTAssertEqual(TreeSheetsExchange.plain(shallowDoc.doc.root.grid!.cells[0]), expectedMergedPlain)

        // Case B: Mid-depth Jamie ([0, 1, 0]) -> 1 press
        let midDoc = SheetDocument(doc: makeDepartmentsSheet())
        midDoc.reveal([0, 1, 0])
        try runEdit("HSWAP", on: midDoc)
        XCTAssertEqual(TreeSheetsExchange.plain(midDoc.doc.root.grid!.cells[0]), expectedMergedPlain)

        // Case C: Deep Jamie ([0, 2, 0, 0, 0]) -> 3 presses
        let deepDoc = SheetDocument(doc: makeDepartmentsSheet())
        deepDoc.reveal([0, 2, 0, 0, 0])
        for _ in 0..<3 {
            try runEdit("HSWAP", on: deepDoc)
        }
        XCTAssertEqual(TreeSheetsExchange.plain(deepDoc.doc.root.grid!.cells[0]), expectedMergedPlain)

        // Example 6: Flat sibling merge collapsing duplicate parent clones
        var ex6 = Sheet.makeEmpty(cols: 1, rows: 1)
        ex6.root.grid!.cells[0] = branch("Root", branch("Tag"), branch("Tag"), branch("Tag"), branch("Other"))
        ex6.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let d6 = SheetDocument(doc: ex6)
        try runEdit("HSWAP", on: d6)
        XCTAssertEqual(d6.doc.root.grid!.cells.map(\.text), ["Root", "Tag"])
        XCTAssertEqual(d6.doc.root.grid!.cells[0].grid?.cells.map(\.text), ["Other"])
        XCTAssertEqual(d6.doc.root.grid!.cells[1].grid?.cells.map(\.text), ["Root"])

        // Example 7: Partial empty parent slot deletion
        var ex7 = Sheet.makeEmpty(cols: 1, rows: 2)
        ex7.root.grid!.cells = [
            branch("Holder1", branch("Target"), branch("Sibling")),
            branch("Holder2", branch("Target"))
        ]
        ex7.selection = GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        let d7 = SheetDocument(doc: ex7)
        try runEdit("HSWAP", on: d7)
        XCTAssertEqual(d7.doc.root.grid!.cells.map(\.text), ["Holder1", "Target"])
        XCTAssertEqual(d7.doc.root.grid!.cells[0].grid?.cells.map(\.text), ["Sibling"])
        XCTAssertEqual(d7.doc.root.grid!.cells[1].grid?.cells.map(\.text), ["Holder1", "Holder2"])
    }

    // MARK: - 4. `document.test.ts` Complete 1:1 Suite

    func testDocumentEditorKeepsNestedSelectionsFormulasUnicodeSubgridPasteProgramAndEncryption() throws {
        // 1. Nested selections, formulas, runs, links, notes across undo & disk
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 2, rows: 1))
        d.begin(.all, insert: "一周")
        d.finish()
        try d.enterGrid(cols: 2, rows: 1)
        d.begin(.all, insert: "中文🦊")
        d.finish()
        d.choose(GridSelection(grid: [0], x: 1, y: 0, w: 1, h: 1))
        d.begin(.all, insert: "=20+22")
        d.finish()
        XCTAssertEqual(TreeSheetsFormulas.evaluateAll(in: d.doc)[[0, 1]], "42")

        d.change {
            d.doc.root.modifyCell(at: [0, 0]) { c in
                c.note = "备注\n第二行"
                TreeSheetsRichText.formatRange(&c, start: 1, end: 3) { r in
                    r.style = 1
                }
                TreeSheetsRichText.setLink(&c, start: 1, end: 3, target: "一周", internalLink: true)
            }
        }
        let disk = try TreeSheetsCTS.writeCTS(d.doc)
        d.undo()
        XCTAssertEqual(d.doc.cell(at: [0, 0])?.note, "")
        d.redo()
        XCTAssertEqual(try TreeSheetsCTS.writeCTS(d.doc), disk)

        // 2. Pasting subgrid makes room for adjacent content and preserves existing heading
        var pasteDoc = Sheet.makeEmpty(cols: 2, rows: 1)
        pasteDoc.root.grid!.cells[1].text = "keep"
        var insertGrid = try Grid(cols: 2, rows: 1)
        insertGrid.cells[0].text = "a"
        insertGrid.cells[1].text = "b"
        try TreeSheetsGrids.pasteBlock(in: &pasteDoc, source: insertGrid)
        XCTAssertEqual(pasteDoc.root.grid!.cells.map(\.text), ["a", "b", "keep"])

        pasteDoc.selection = GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1)
        try TreeSheetsGrids.pasteBlock(in: &pasteDoc, source: insertGrid)
        XCTAssertEqual(pasteDoc.root.grid!.cells[2].text, "keep")
        XCTAssertEqual(pasteDoc.root.grid!.cells[2].grid?.cells.map(\.text), ["a", "b"])

        // 3. Program evaluates operation, updates horizontal view, and resolves formula inputs
        var progDoc = Sheet.makeEmpty(cols: 4, rows: 1)
        progDoc.root.grid!.cells[0] = Cell(text: "=1+1", type: 6)
        progDoc.root.grid!.cells[1] = Cell(text: "+", type: 1)
        progDoc.root.grid!.cells[2] = Cell(text: "3", type: 0)
        progDoc.root.grid!.cells[3] = Cell(text: "", type: 3)
        let res = TreeSheetsProgram.evaluate(in: &progDoc)
        XCTAssertEqual(res.error, "")
        XCTAssertEqual(progDoc.root.grid!.cells[3].text, "5")

        var allDataFormula = Sheet.makeEmpty(cols: 1, rows: 1)
        allDataFormula.root.grid!.cells[0] = Cell(text: "=3*5", type: 6)
        XCTAssertEqual(TreeSheetsProgram.evaluate(in: &allDataFormula).result?.grid?.cells[0].text, "15")

        // 4. Password-protected CTS authenticates contents and header
        let raw = try TreeSheetsCTS.writeCTS(Sheet.makeEmpty(cols: 2, rows: 2))
        let key = try TreeSheetsEncryption.deriveProtection(
            password: "测试",
            salt: Data(repeating: 0, count: 16),
            memory: 128,
            passes: 2
        )
        let protectedData = try TreeSheetsEncryption.protect(ctsData: raw, protection: key)
        XCTAssertTrue(try TreeSheetsCTS.header(protectedData).encrypted)
        XCTAssertEqual(try TreeSheetsEncryption.unprotect(encryptedData: protectedData, password: "测试").data, raw)
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: protectedData, password: "wrong"))
        var damaged = protectedData
        damaged[damaged.count - 1] ^= 1
        XCTAssertThrowsError(try TreeSheetsEncryption.unprotect(encryptedData: damaged, password: "测试"))
    }

    // MARK: - 5. `export.test.ts` Complete 1:1 Suite

    private func makeExportSampleSheet() throws -> Sheet {
        var doc = Sheet.makeEmpty(cols: 2, rows: 2)
        doc.root.grid!.border = 0x332211

        var parent = doc.root.grid!.cells[0]
        parent.text = "Paper 🦊 budget"
        parent.style = 9
        parent.runs = [TextRun(start: 6, length: 1, style: 2, color: 0x332211)]
        parent.links = [TextLink(start: 8, length: 6, internalLink: true, target: "预算")]
        var children = try Grid(cols: 2, rows: 1, styleCell: parent)
        children.cells[0].text = "Item"
        children.cells[0].image = 0
        children.cells[1].text = "Next"
        children.cells[1].links = [TextLink(start: 0, length: 4, internalLink: false, target: "https://example.org/details")]
        parent.grid = children
        doc.root.grid!.cells[0] = parent

        let iconBytes = try Data(contentsOf: URL(fileURLWithPath: "\(Self.tsProjectRoot)/upstream/TS/images/icon32.png"))
        doc.images = [Picture(format: .png, scale: 2.0, bytes: iconBytes)]

        doc.root.grid!.cells[1].text = "预算"
        doc.root.grid!.cells[1].align = 2
        doc.root.grid!.cells[1].valign = 3

        doc.root.grid!.cells[2].text = "https://example.org/?a=1&b=2"

        doc.root.grid!.cells[3].text = "=20+22"
        doc.root.grid!.cells[3].type = 6
        return doc
    }

    func testExportThinEdgeZoomAutosaveGoldenHTMLAutoExportUndoAndPrintExtents() throws {
        // 1. Saving at thin edge inside zoomed grid reopens on adjacent cell at that zoom
        var edgeDoc = Sheet.makeEmpty(cols: 1, rows: 1)
        edgeDoc.root.grid!.cells[0].grid = try Grid(cols: 2, rows: 2)
        edgeDoc.view = [0]
        for edge in [
            GridSelection(grid: [0], x: 2, y: 1, w: 0, h: 1),
            GridSelection(grid: [0], x: 1, y: 2, w: 1, h: 0)
        ] {
            edgeDoc.selection = edge
            let opened = try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(edgeDoc))
            XCTAssertEqual(opened.selection, GridSelection(grid: [0], x: 1, y: 1, w: 1, h: 1))
            XCTAssertEqual(opened.view, [0])
        }

        // 2. Autosave inactivity, 1-minute delay, and 5-minute continuous typing limit
        let t0 = Date(timeIntervalSince1970: 1_000)
        let dAuto = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
        dAuto.markWritten(dAuto.saveVersion, recovery: false, now: t0)
        dAuto.begin()
        dAuto.edit("First")
        let editStart = Date()
        dAuto.markWritten("999/999", recovery: false, now: editStart) // set writtenAt = editStart, then re-dirty
        dAuto.saved = "0/0"
        dAuto.edit("First!")
        let baseNow = Date()
        XCTAssertEqual(dAuto.modifiedMark, "*")
        XCTAssertFalse(dAuto.recoveryDue(inactive: false, now: baseNow))
        XCTAssertTrue(dAuto.recoveryDue(inactive: true, now: baseNow))
        let after60s = baseNow.addingTimeInterval(60.002)
        XCTAssertTrue(dAuto.recoveryDue(inactive: false, now: after60s))
        dAuto.markWritten(dAuto.saveVersion, recovery: true, now: after60s)
        XCTAssertEqual(dAuto.modifiedMark, "+")
        XCTAssertFalse(dAuto.recoveryDue(inactive: true, now: after60s))
        // After > 300s since last recovery write, recoveryDue becomes true even if just edited
        dAuto.edit("Continuous")
        let rightNow = Date()
        XCTAssertFalse(dAuto.recoveryDue(inactive: false, now: rightNow))
        XCTAssertTrue(dAuto.recoveryDue(inactive: false, now: after60s.addingTimeInterval(300.005)))
        dAuto.finish()
        dAuto.markWritten(dAuto.saveVersion, recovery: false, now: rightNow)
        XCTAssertEqual(dAuto.modifiedMark, "")
        XCTAssertFalse(dAuto.recoveryDue(inactive: true, now: rightNow))

        // 3. Table HTML byte-for-byte SHA-256 match with macOS v2.24.14 export
        var sample = try makeExportSampleSheet()
        let htmlOpts = HTMLSettings(font: "Verdana", fixedFont: "Courier New", filename: "fixture.cts")
        let results = TreeSheetsFormulas.evaluateAll(in: sample)
        let output = TreeSheetsHTML.exportHTML(doc: sample, view: [], mode: "EXPHTMLTE", evaluated: results, settings: htmlOpts)
        XCTAssertTrue(output.page.contains("<a href=\"#cell0\">"))
        XCTAssertTrue(output.page.contains("<a id=\"cell0\"></a>预算"))
        XCTAssertTrue(output.page.contains("font-style: italic;color: #112233;\">🦊"))
        XCTAssertTrue(output.page.contains("width=\"50%\" height=\"50%\" />Item"))
        XCTAssertTrue(output.page.contains(">42</span>"))
        XCTAssertEqual(TreeSheetsPictures.pictureName(output.images[0]), "7604288768488848610.png")
        XCTAssertEqual(output.images[0].bytes, sample.images[0].bytes)
        XCTAssertEqual(
            sha256Hex(output.page),
            "ab6063e2e1be341603a87788d4618b71392f8d2c7e4259edbd00b84ad62a2e8c"
        )

        // 4. Classic HTML keeps view scope and embeds each grid picture once
        let zoomOut = TreeSheetsHTML.exportHTML(doc: sample, view: [0], mode: "EXPHTMLT", evaluated: results, settings: htmlOpts)
        XCTAssertFalse(zoomOut.fragment.contains("#cell0"))
        XCTAssertFalse(zoomOut.fragment.contains(">42<"))
        XCTAssertFalse(zoomOut.fragment.contains("<img"))

        let selectedOpts = HTMLSettings(
            font: "Verdana",
            fixedFont: "Courier New",
            filename: "fixture.cts",
            selection: GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1)
        )
        let selectedHTML = TreeSheetsHTML.exportHTML(doc: sample, view: [], mode: "EXPHTMLTI", evaluated: results, settings: selectedOpts)
        XCTAssertTrue(selectedHTML.fragment.contains("<img src=\"data:image/png;base64,"))
        XCTAssertEqual(selectedHTML.images, [])
        XCTAssertFalse(selectedHTML.fragment.contains("Next"))

        let picRef = makeReference(&sample.root.grid!.cells[0].grid!.cells[0], kind: "image")
        sample.root.grid!.cells[0].markdown = picRef + "\n\n" + picRef
        let htmlWithMd = TreeSheetsHTML.exportHTML(doc: sample, view: [0], mode: "EXPHTMLTE", evaluated: results, settings: htmlOpts)
        XCTAssertEqual(htmlWithMd.images.count, 1)
        XCTAssertEqual(htmlWithMd.fragment.components(separatedBy: "<img ").count - 1, 1)
        XCTAssertFalse(htmlWithMd.fragment.contains("treesheets:image"))
        XCTAssertFalse(htmlWithMd.fragment.contains("<figure"))

        // 5. Changing document export settings survives cell undo and redo
        let dExport = SheetDocument(doc: sample)
        let beforeVer = dExport.saveVersion
        dExport.setAutoExport(5)
        XCTAssertFalse(dExport.canUndo)
        XCTAssertTrue(dExport.dirty)
        let savedVer = dExport.saveVersion
        dExport.setAutoExport(5)
        XCTAssertEqual(dExport.saveVersion, savedVer)
        dExport.saved = savedVer
        dExport.change { dExport.doc.root.text = "Changed" }
        dExport.setAutoExport(2)
        dExport.undo()
        XCTAssertEqual(dExport.doc.root.text, "")
        XCTAssertEqual(dExport.doc.autoExport, 2)
        XCTAssertTrue(dExport.dirty)
        dExport.redo()
        XCTAssertEqual(dExport.doc.autoExport, 2)
        dExport.saved = beforeVer
        XCTAssertTrue(dExport.dirty)

        // 6. Natural PDF and printed paper extents (`printing.ts` parity)
        let drawing = "<svg width=\"240\" height=\"100\"><text>Sheet</text></svg>"
        let native = try TreeSheetsPrinting.printPage(svg: drawing, width: 240, height: 100)
        XCTAssertEqual(native.width, 240)
        XCTAssertEqual(native.height, 100)
        XCTAssertTrue(native.svg.contains("translate(0 0) scale(1)"))

        let printed = try TreeSheetsPrinting.printPage(
            svg: drawing,
            width: 240,
            height: 100,
            settings: PrintSettings(paper: .letter, landscape: true, marginMM: 25.4, scaleWidthPixels: 648)
        )
        XCTAssertEqual([printed.width, printed.height], [792, 612])
        XCTAssertTrue(printed.svg.contains("translate(276 256) scale(1)"))
        XCTAssertTrue(try TreeSheetsPrinting.printHTML(printed).contains("@page{size:792pt 612pt;margin:0}"))
        XCTAssertTrue(printed.svg.contains(drawing))
        XCTAssertThrowsError(
            try TreeSheetsPrinting.printPage(
                svg: drawing,
                width: 240,
                height: 100,
                settings: PrintSettings(paper: .a5, landscape: false, marginMM: 80, scaleWidthPixels: 0)
            )
        ) { err in
            XCTAssertTrue(err.localizedDescription.contains("margins"))
        }
    }

    // MARK: - 6. `navigation.test.ts` Complete 1:1 Suite

    private func makeNavigationFixture() -> SheetDocument {
        let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 3))
        for i in 0..<9 {
            d.doc.root.grid!.cells[i].text = String(UnicodeScalar(65 + i)!)
        }
        d.doc.root.grid!.cells[4].text = "Echo 你好 🌿"
        d.doc.root.grid!.cells[4].type = 2
        d.doc.root.grid!.cells[4].note = "Keep this note"
        d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
        return d
    }

    func testNavigationSelectionDeletionLineInsertionWordUndoWrappingAndSplitCell() throws {
        // 1. Keyboard selection crosses anchor, reaches thin line, and clears selection
        do {
            let d = makeNavigationFixture()
            let sequence: [(String, GridSelection?)] = [
                ("SLEFT", GridSelection(grid: [], x: 0, y: 1, w: 2, h: 1)),
                ("SRIGHT", GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)),
                ("SRIGHT", GridSelection(grid: [], x: 2, y: 1, w: 0, h: 1)),
                ("SUP", GridSelection(grid: [], x: 2, y: 0, w: 0, h: 2)),
                ("SDOWN", GridSelection(grid: [], x: 2, y: 1, w: 0, h: 1)),
                ("SDOWN", nil)
            ]
            for (action, expected) in sequence {
                try runEdit(action, on: d)
                XCTAssertEqual(d.doc.selection, expected)
            }
            for action in ["SELECTALL", "LEFT", "BACKSPACE", "NEXT"] {
                _ = try runEdit(action, on: d)
            }
            XCTAssertNil(d.doc.selection)
            XCTAssertFalse(d.canUndo)
            XCTAssertEqual(try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(d.doc)).selection, GridSelection())

            d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
            try runEdit("SCRIGHT", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 1, w: 2, h: 1))
            try runEdit("SCUP", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 0, w: 2, h: 2))
            try runEdit("DOWN", on: d, thin: false)
            try runEdit("DOWN", on: d, thin: false)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 1, w: 2, h: 2))
        }

        // 2. Deleting at grid line retains cursor row/column and detaches 1x1 zoomed child grid
        do {
            let d = makeNavigationFixture()
            d.choose(GridSelection(grid: [], x: 1, y: 2, w: 0, h: 1))
            try runEdit("DELETE", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 2, w: 0, h: 1))
            XCTAssertEqual(d.grid?.cells.map(\.text), ["A", "C", "D", "F", "G", "I"])
            d.undo()
            try runEdit("BACKSPACE", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 2, w: 0, h: 1))
            d.undo()

            d.choose(GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
            try runEdit("DELETE", on: d)
            XCTAssertEqual(d.one?.text, "")
            XCTAssertEqual(d.one?.note, "Keep this note")
            XCTAssertEqual(d.one?.type, 2)
            XCTAssertEqual(caretPair(d), [0, 0])
            try runEdit("CANCELEDIT", on: d)
            d.undo()
            d.markWritten(d.saveVersion)
            try runEdit("DELETE_WORD", on: d)
            XCTAssertFalse(d.dirty)
            XCTAssertEqual(d.one?.text, "Echo 你好 🌿")

            d.doc.root.grid!.cells[4].grid = try Grid(cols: 1, rows: 1)
            d.choose(GridSelection(grid: [4], x: 0, y: 0, w: 0, h: 1))
            XCTAssertTrue(d.zoom(1))
            try runEdit("DELETE", on: d)
            XCTAssertEqual(d.doc.view, [])
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1))
            d.undo()
            XCTAssertEqual(d.doc.view, [])
            XCTAssertEqual(d.sel, GridSelection(grid: [4], x: 0, y: 0, w: 0, h: 1))
        }

        // 3. Inserting on line or replacing rectangle has separate undo step from typing
        do {
            let d = makeNavigationFixture()
            d.choose(GridSelection(grid: [], x: 2, y: 1, w: 1, h: 0))
            try runEdit("ENTERCELL_JUMPTOSTART", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 1, w: 1, h: 1))
            try runEdit("CANCELEDIT", on: d)
            XCTAssertEqual(d.grid?.rows, 4)
            d.undo()
            XCTAssertEqual(d.grid?.rows, 3)

            let rect = GridSelection(grid: [], x: 0, y: 1, w: 2, h: 2)
            d.choose(rect)
            d.begin(.all, insert: "字")
            XCTAssertEqual(d.one?.text, "字")
            XCTAssertEqual(d.one?.grid?.cells.map(\.text), ["D", "Echo 你好 🌿", "G", "H"])
            try runEdit("CANCELEDIT", on: d)
            XCTAssertEqual(d.one?.text, "")
            d.undo()
            XCTAssertEqual(d.sel, rect)
            d.redo()
            d.redo()
            XCTAssertEqual(d.one?.text, "字")
            XCTAssertEqual(caretPair(d), [1, 1])
        }

        // 4. Title word navigation in Unicode and text undo restores caret at word boundaries
        do {
            let d = makeNavigationFixture()
            d.begin(.start)
            try runEdit("MRIGHT", on: d)
            XCTAssertEqual(caretPair(d), [4, 4])
            try runEdit("SCRIGHT", on: d)
            try runEdit("SCRIGHT", on: d)
            XCTAssertEqual(caretPair(d), [4, 10])
            try runEdit("CEND", on: d)
            try runEdit("BACKSPACE", on: d)
            XCTAssertEqual(d.one?.text, "Echo 你好 ")
            try runEdit("BACKSPACE_WORD", on: d)
            XCTAssertEqual(d.one?.text, "Echo 你好")
            d.undo()
            XCTAssertEqual(d.one?.text, "Echo 你好 ")
            XCTAssertEqual(caretPair(d), [8, 8])
            d.redo()
            try runEdit("CANCELEDIT", on: d)
            XCTAssertEqual(d.one?.text, "Echo 你好 ")
            XCTAssertNil(caretPair(d))
            d.redo()
            try runEdit("DOWN", on: d)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 2, w: 1, h: 0))
        }

        // 5. Vertical title navigation uses wrapped line and leaves editor at outside edge
        do {
            let d = makeNavigationFixture()
            d.doc.root.grid!.widths[1] = 5
            d.modifyOne { $0.text = "Alpha Beta Gamma" }
            XCTAssertEqual(TreeSheetsTextNavigation.wrapLines("Alpha Beta Gamma", limit: 5).map(\.text), ["Alpha", "Beta", "Gamma"])
            d.begin(.offset(3))
            try runEdit("DOWN", on: d)
            XCTAssertEqual(caretPair(d), [9, 9])
            try runEdit("HOME", on: d)
            XCTAssertEqual(caretPair(d), [6, 6])
            try runEdit("MUP", on: d)
            XCTAssertEqual(caretPair(d), [0, 0])
            try runEdit("UP", on: d)
            XCTAssertNil(d.editing)
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 1, y: 1, w: 1, h: 0))
        }

        // 6. Typing repeated letters uses actual caret, inherits styles at edges, and keeps links bounded
        do {
            let d = makeNavigationFixture()
            d.modifyOne { c in
                c.text = "aaaa🌿aa"
                c.runs = [
                    TextRun(start: 1, length: 2, style: 1, color: nil),
                    TextRun(start: 4, length: 2, style: 2, color: nil)
                ]
                c.links = [TextLink(start: 1, length: 2, internalLink: true, target: "A")]
            }
            d.begin(.offset(2))
            d.edit("aaaaa🌿aa")
            XCTAssertEqual(d.one?.runs.map { [$0.start, $0.length] }, [[1, 3], [5, 2]])
            XCTAssertEqual(d.one?.links.map { [$0.start, $0.length] }, [[1, 3]])
            d.editing?.caret.start = 4
            d.editing?.caret.end = 4
            d.edit("aaaaZa🌿aa")
            XCTAssertEqual(d.one?.runs[0].length, 4)
            XCTAssertEqual(d.one?.links[0].length, 3)
            try runEdit("CANCELEDIT", on: d)

            d.choose(GridSelection(grid: [], x: 1, y: 2, w: 1, h: 1))
            d.modifyOne { $0.text = "" }
            d.doc.root.grid!.cells[8].size = -3
            d.begin(.all, insert: "春")
            XCTAssertEqual(d.one?.size, -3)
        }

        // 7. Wrapping block moves Markdown references and SPLITCELL retargets grid & picture links
        do {
            let d = makeNavigationFixture()
            d.doc.root.grid!.cells[4].grid = try Grid(cols: 1, rows: 1)
            let ref = makeReference(&d.doc.root.grid!.cells[4], kind: "grid")
            d.doc.root.markdown = ref
            let id = d.doc.root.grid!.cells[4].nodeId
            d.choose(GridSelection(grid: [], x: 0, y: 1, w: 2, h: 1))
            d.begin(.all, insert: "Group")

            var matchedPaths: [CellPath] = []
            d.doc.root.walk { cell, p in
                if cell.nodeId == id { matchedPaths.append(p) }
            }
            XCTAssertEqual(matchedPaths, [[3, 1]])
            XCTAssertNotNil(d.doc.cell(at: [3, 1])?.grid)
            XCTAssertEqual(d.doc.root.grid!.cells[4].note, "Keep this note")
        }

        do {
            let d = makeNavigationFixture()
            var picRef = ""
            var tableRef = ""
            d.modifyOne { c in
                c.text = "春🌿日"
                c.image = 0
                c.grid = try! Grid(cols: 1, rows: 1)
                c.grid!.cells[0].text = "Original child"
                c.runs = [TextRun(start: 1, length: 2, style: 1, color: nil)]
                picRef = makeReference(&c, kind: "image")
                tableRef = makeReference(&c, kind: "grid")
                c.markdown = [picRef, tableRef, "~~~md", picRef, "~~~"].joined(separator: "\n")
            }
            d.doc.root.markdown = tableRef
            d.doc.root.grid!.widths[1] = 37
            let old = d.doc

            d.begin(.offset(3))
            d.editing?.caret.end = 4
            try runEdit("SPLITCELL", on: d)

            let first = try XCTUnwrap(d.doc.cell(at: [4, 0, 0]))
            let second = try XCTUnwrap(d.one)
            let holder = try XCTUnwrap(d.doc.cell(at: [4, 1]))
            let splitParent = d.doc.root.grid!.cells[4]

            XCTAssertEqual(first.text, "春🌿")
            XCTAssertEqual(second.text, "日")
            XCTAssertEqual([first.image, second.image], [0, -1])
            XCTAssertEqual([first.type, second.type], [0, 0])
            XCTAssertEqual([first.note, second.note], ["", ""])
            XCTAssertEqual(splitParent.type, 2)
            XCTAssertEqual(splitParent.note, "Keep this note")
            XCTAssertEqual(holder.grid?.cells[0].text, "Original child")
            XCTAssertEqual(first.runs[0].length, 1)
            XCTAssertEqual(second.runs, [TextRun(start: 0, length: 1, style: 1, color: nil)])
            XCTAssertEqual(d.grid?.widths, [37, 37])
            XCTAssertEqual(caretPair(d), [0, 0])

            let mdLines = (splitParent.markdown ?? "").components(separatedBy: "\n")
            XCTAssertEqual(
                [TreeSheetsNodeContent.matchReference(mdLines[0])?.id, TreeSheetsNodeContent.matchReference(mdLines[1])?.id],
                [first.nodeId, holder.nodeId]
            )
            XCTAssertTrue((splitParent.markdown ?? "").contains("~~~md\n\(picRef)\n~~~"))

            var allIds: [String] = []
            d.doc.root.walk { cell, _ in if let id = cell.nodeId { allIds.append(id) } }
            XCTAssertEqual(allIds.count, Set(allIds).count)

            try runEdit("CANCELEDIT", on: d)
            d.undo()
            XCTAssertEqual(d.doc, old)
            XCTAssertEqual(caretPair(d), [3, 4])
        }
    }

    // MARK: - 7. `pictures.test.ts` Complete 1:1 Suite

    func testPicturesCompoundScaleLimitsLegacyThumbnailAndResampleParity() throws {
        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        let picture = Picture(format: .png, scale: 1.0, bytes: Data([1]))
        let half = TreeSheetsPictures.scaledPicture(picture, percent: 50)
        XCTAssertEqual(half.scale, 2.0)
        XCTAssertEqual(TreeSheetsPictures.scaledPicture(half, percent: 200).scale, 1.0)
        XCTAssertEqual(half.bytes, picture.bytes)
        XCTAssertEqual(TreeSheetsPictures.imageScale(.infinity), 1.0)

        for (stored, expected) in [(128.0, 100.0), (0.03125, 0.0625)] {
            doc.images = [Picture(format: .png, scale: stored, bytes: Data([1]))]
            doc.root.grid!.cells[0].image = 0
            let reopened = try TreeSheetsCTS.readCTS(TreeSheetsCTS.writeCTS(doc))
            XCTAssertEqual(reopened.images[0].scale, expected)
        }

        let logoBytes = try Data(contentsOf: URL(fileURLWithPath: "\(Self.tsProjectRoot)/upstream/TS/docs/images/treesheets_logo.png"))
        let legacyThumbnail = Picture(format: .png, scale: 10.0, bytes: logoBytes)
        let legacyWidths = [0, 1, 2].map { view in
            507.0 / TreeSheetsPictures.pictureViewScale(legacyThumbnail, pathDepth: 3, viewDepth: view)
        }
        for (actual, expected) in zip(legacyWidths, [50.7, 101.4, 202.8]) {
            XCTAssertEqual(actual, expected, accuracy: 1e-9)
        }
    }

    // MARK: - 8. `selection.test.ts` Complete 1:1 Suite

    func testSelectionMultiToggleDisjointFormattingUTF16RunsTrailingDragThinPasteAndReferenceRemapping() throws {
        // 1. Command-click retains rectangles and nested cells and promotes previous selection on removal
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 2))
            let group = GridSelection(grid: [], x: 0, y: 0, w: 2, h: 2)
            let right = GridSelection(grid: [], x: 2, y: 0, w: 1, h: 1)
            let child = GridSelection(grid: [1], x: 0, y: 0, w: 1, h: 1)
            d.doc.root.grid!.cells[1].grid = try Grid(cols: 2, rows: 1)

            XCTAssertTrue(d.doc.insideSelection(inner: child, outer: group))
            XCTAssertFalse(d.doc.insideSelection(inner: right, outer: group))

            d.choose(group)
            d.toggleSelection(right)
            d.toggleSelection(child)
            XCTAssertEqual(d.extraSelections, [group, right])
            d.toggleSelection(right)
            XCTAssertEqual(d.sel, child)
            XCTAssertEqual(d.extraSelections, [group])
            d.toggleSelection(child)
            XCTAssertEqual(d.sel, group)
            XCTAssertEqual(d.extraSelections, [])
            d.toggleSelection(right)
            d.toggleSelection(GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1))
            XCTAssertEqual(d.extraSelections, [])
            XCTAssertFalse(d.canUndo)
        }

        // 2. Mixed styles in disjoint selections, rich runs, and overlapping descendants toggle together with one undo
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 3, rows: 1))
            d.doc.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 2)
            d.doc.root.grid!.cells[0].text = "section"
            d.doc.root.grid!.cells[0].style = 1
            d.doc.root.grid!.cells[0].grid!.cells[0].text = "甲🦊乙"
            d.doc.root.grid!.cells[0].grid!.cells[0].runs = [TextRun(start: 0, length: 3, style: 1, color: 0xff)]
            d.doc.root.grid!.cells[1].text = "mixed"
            d.doc.root.grid!.cells[1].runs = [TextRun(start: 1, length: 4, style: 1, color: nil)]

            d.toggleSelection(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
            d.toggleSelection(GridSelection(grid: [0], x: 0, y: 0, w: 1, h: 1))
            let before = d.doc

            try runEdit("BOLD", on: d, recursive: true)
            for path: CellPath in [[0], [1], [0, 0], [0, 1]] {
                XCTAssertTrue(TreeSheetsRichText.hasStyle(try XCTUnwrap(d.doc.cell(at: path)), bit: 1))
            }
            XCTAssertFalse(TreeSheetsRichText.hasStyle(try XCTUnwrap(d.doc.cell(at: [2])), bit: 1))
            XCTAssertEqual(d.doc.cell(at: [0, 0])?.runs[0].color, 0xff)
            XCTAssertEqual(d.doc.cell(at: [1])?.runs.count, 0)
            XCTAssertEqual(d.extraSelections.count, 2)

            d.undo()
            XCTAssertEqual(d.doc, before)
            XCTAssertFalse(d.canUndo)
            d.redo()

            d.choose(GridSelection())
            d.toggleSelection(GridSelection(grid: [], x: 1, y: 0, w: 1, h: 1))
            try runEdit("BOLD", on: d, recursive: true)
            for path: CellPath in [[1], [0], [0, 0], [0, 1]] {
                XCTAssertFalse(TreeSheetsRichText.hasStyle(try XCTUnwrap(d.doc.cell(at: path)), bit: 1))
            }
            try runEdit("ALIGNRIGHT", on: d, recursive: true)
            XCTAssertEqual(d.doc.cell(at: [0, 1])?.align, 3)
            XCTAssertEqual(d.doc.cell(at: [2])?.align, 0)
        }

        // 3. Rich-text selection in UTF-16 coordinates keeps range and color through successive style changes
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            d.modifyOne { c in
                c.text = "甲🦊乙丙"
                c.runs = [TextRun(start: 1, length: 1, style: 1, color: 20)]
            }
            d.begin(.offset(1))
            d.editing?.caret.end = 4
            try runEdit("BOLD", on: d, recursive: true)
            let c1 = try XCTUnwrap(d.one)
            XCTAssertTrue(TreeSheetsRichText.hasStyle(c1, bit: 1, range: (1, 3)))
            XCTAssertFalse(TreeSheetsRichText.hasStyle(c1, bit: 1))
            XCTAssertEqual(caretPair(d), [1, 4])
            try runEdit("BOLD", on: d)
            XCTAssertEqual(d.one?.runs, [TextRun(start: 1, length: 1, style: 0, color: 20)])
            d.undo()
            XCTAssertTrue(TreeSheetsRichText.hasStyle(try XCTUnwrap(d.one), bit: 1, range: (1, 3)))
        }

        // 4. Moving cell to either trailing grid edge pastes before pruning and follows new location
        for horizontal in [true, false] {
            let d = SheetDocument(doc: horizontal ? Sheet.makeEmpty(cols: 3, rows: 1) : Sheet.makeEmpty(cols: 1, rows: 3))
            for (i, label) in ["First", "Second", "Third"].enumerated() {
                d.doc.root.grid!.cells[i].text = label
            }
            d.doc.root.grid!.widths[0] = 120
            let before = d.doc
            let edge = horizontal
                ? GridSelection(grid: [], x: 3, y: 0, w: 0, h: 1)
                : GridSelection(grid: [], x: 0, y: 3, w: 1, h: 0)
            XCTAssertTrue(try TreeSheetsGrids.dragCell(in: d, from: GridSelection(), to: edge, copy: false))
            XCTAssertEqual(d.grid?.cells.map(\.text), ["Second", "Third", "First"])
            XCTAssertEqual(d.sel, horizontal ? GridSelection(grid: [], x: 2, y: 0) : GridSelection(grid: [], x: 0, y: 2))
            XCTAssertEqual(d.grid?.widths.last, 120)
            d.undo()
            XCTAssertEqual(d.doc, before)
            d.redo()
            XCTAssertEqual(d.one?.text, "First")
        }

        // 5. Pasting grid in thin row or column retains neighbors and source column widths
        for columns in [true, false] {
            var doc = Sheet.makeEmpty(cols: 2, rows: 2)
            for i in 0..<4 { doc.root.grid!.cells[i].text = "old\(i)" }
            var block = try Grid(cols: 2, rows: 2)
            for i in 0..<4 { block.cells[i].text = "new\(i)" }
            block.widths = [120, 150]
            doc.selection = columns
                ? GridSelection(grid: [], x: 1, y: 0, w: 0, h: 1)
                : GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0)
            try TreeSheetsGrids.pasteBlock(in: &doc, source: block)
            let expected = columns
                ? ["old0", "new0", "new1", "old1", "old2", "new2", "new3", "old3"]
                : ["old0", "old1", "new0", "new1", "new2", "new3", "old2", "old3"]
            XCTAssertEqual(doc.root.grid!.cells.map(\.text), expected)
            XCTAssertEqual(doc.root.grid!.widths, columns ? [80, 120, 150, 80] : [120, 150])
        }

        // 6. Moving between grids retains Markdown body, nested images, target references, and selection
        for existingTargetId in [false, true] {
            var doc = Sheet.makeEmpty(cols: 2, rows: 1)
            doc.root.grid!.cells[0].text = "left"
            doc.root.grid!.cells[1].text = "right"
            doc.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
            doc.root.grid!.cells[1].grid = try Grid(cols: 1, rows: 1)

            var source = Cell(text: "Chapter", note: "margin", grid: try Grid(cols: 1, rows: 1))
            source.grid!.cells[0].image = 0
            doc.images = [Picture(format: .png, scale: 0.5, bytes: Data([1, 2, 3]))]
            let imgRef = makeReference(&source.grid!.cells[0], kind: "image")
            let srcRef = makeReference(&source, kind: "grid")
            let imageNodeId = source.grid!.cells[0].nodeId
            source.markdown = "# Chapter\n\(imgRef)\n\(srcRef)"
            doc.root.grid!.cells[0].grid!.cells[0] = source

            var targetLink = ""
            if existingTargetId {
                targetLink = makeReference(&doc.root.grid!.cells[1].grid!.cells[0], kind: "grid")
            }
            doc.root.markdown = [srcRef, targetLink].filter { !$0.isEmpty }.joined(separator: "\n")
            doc.selection = GridSelection(grid: [0], x: 0, y: 0)
            let before = doc

            let d = SheetDocument(doc: doc)
            XCTAssertTrue(try TreeSheetsGrids.dragCell(
                in: d,
                from: GridSelection(grid: [0]),
                to: GridSelection(grid: [1]),
                copy: false
            ))
            XCTAssertNil(d.doc.root.grid!.cells[0].grid)
            let movedTarget = try XCTUnwrap(d.doc.cell(at: [1, 0]))
            XCTAssertEqual(d.one, movedTarget)
            XCTAssertEqual(d.sel, GridSelection(grid: [1]))
            XCTAssertEqual(movedTarget.note, "margin")
            XCTAssertEqual(movedTarget.grid?.cells[0].nodeId, imageNodeId)
            let expectedId = (existingTargetId ? before.cell(at: [1, 0]) : before.cell(at: [0, 0]))?.nodeId
            XCTAssertEqual(movedTarget.nodeId, expectedId)
            XCTAssertTrue(movedTarget.markdown?.contains("treesheets:grid/\(movedTarget.nodeId!)") == true)
            XCTAssertTrue(d.doc.root.markdown?.contains("treesheets:grid/\(movedTarget.nodeId!)") == true)
            XCTAssertEqual(movedTarget.grid?.cells[0].image, 0)
            XCTAssertEqual(TreeSheetsNodeContent.occupiedIds(in: d.doc.root).count, 2)
            d.undo()
            XCTAssertEqual(d.doc, before)
        }

        // 7. Copying into descendant terminates, gives independent IDs, and remaps internal links
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            d.modifyOne { source in
                source.text = "Book"
                source.grid = try! Grid(cols: 1, rows: 2)
                source.grid!.cells[0].image = 0
                let selfRef = makeReference(&source, kind: "grid")
                let imgRef = makeReference(&source.grid!.cells[0], kind: "image")
                source.markdown = selfRef + "\n" + imgRef
            }
            let originalMd = d.one?.markdown
            let origSourceId = d.one?.nodeId
            let origImgId = d.doc.cell(at: [0, 0])?.nodeId
            let dest = GridSelection(grid: [0], x: 0, y: 1)

            XCTAssertFalse(try TreeSheetsGrids.dragCell(in: d, from: GridSelection(), to: dest, copy: false))
            XCTAssertFalse(d.canUndo)
            XCTAssertTrue(try TreeSheetsGrids.dragCell(in: d, from: GridSelection(), to: dest, copy: true))

            var copiedTarget = try XCTUnwrap(d.doc.cell(at: [0, 1]))
            XCTAssertEqual(d.one, copiedTarget)
            XCTAssertNotEqual(copiedTarget.nodeId, origSourceId)
            var copiedImg = try XCTUnwrap(copiedTarget.grid?.cells[0])
            XCTAssertNotEqual(copiedImg.nodeId, origImgId)
            XCTAssertNil(copiedTarget.grid?.cells[1].grid)
            XCTAssertEqual(
                copiedTarget.markdown,
                makeReference(&copiedTarget, kind: "grid") + "\n" + makeReference(&copiedImg, kind: "image")
            )
            XCTAssertEqual(d.doc.cell(at: [0])?.markdown, originalMd)
            XCTAssertEqual(TreeSheetsNodeContent.occupiedIds(in: d.doc.root).count, 4)
            d.undo()
            XCTAssertNil(d.doc.cell(at: [0, 1])?.grid)
        }

        // 8. Lifting sub-grid into ancestor keeps identities of removed source and descendants
        do {
            let d = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            var parentLink = ""
            var childLink = ""
            var imageId: String? = nil
            var expectedChildMd: String? = nil
            d.modifyOne { parent in
                parent.text = "Parent"
                parent.grid = try! Grid(cols: 1, rows: 1)
                parent.grid!.cells[0].text = "Child"
                parent.grid!.cells[0].grid = try! Grid(cols: 1, rows: 1)
                parent.grid!.cells[0].grid!.cells[0].image = 0
                parentLink = makeReference(&parent, kind: "grid")
                childLink = makeReference(&parent.grid!.cells[0], kind: "grid")
                let imgLink = makeReference(&parent.grid!.cells[0].grid!.cells[0], kind: "image")
                imageId = parent.grid!.cells[0].grid!.cells[0].nodeId
                parent.grid!.cells[0].markdown = imgLink
                expectedChildMd = imgLink
            }
            d.doc.root.markdown = parentLink + "\n" + childLink

            XCTAssertTrue(try TreeSheetsGrids.dragCell(in: d, from: GridSelection(grid: [0]), to: GridSelection(), copy: false))
            let lifted = try XCTUnwrap(d.doc.cell(at: [0]))
            XCTAssertEqual(d.one, lifted)
            XCTAssertEqual(lifted.text, "Child")
            XCTAssertEqual(lifted.grid?.cells[0].nodeId, imageId)
            XCTAssertEqual(lifted.markdown, expectedChildMd)
            XCTAssertEqual(
                d.doc.root.markdown,
                "[Parent](treesheets:grid/\(lifted.nodeId!))\n[Child](treesheets:grid/\(lifted.nodeId!))"
            )
        }

        // 9. Rectangular paste tiles rich cells, remaps Markdown links per tile, and retains target identities
        do {
            var doc = Sheet.makeEmpty(cols: 4, rows: 2)
            var source = try Grid(cols: 2, rows: 1)
            source.cells[1].text = "Table"
            source.cells[1].grid = try Grid(cols: 1, rows: 1)
            source.cells[1].grid!.cells[0].text = "Value"
            source.cells[0].markdown = makeReference(&source.cells[1], kind: "grid")
            source.widths = [125, 110]
            doc.root.grid!.widths[3] = 170
            let firstTargetRef = makeReference(&doc.root.grid!.cells[1], kind: "grid")
            doc.selection = GridSelection(grid: [], x: 0, y: 0, w: 4, h: 2)

            try TreeSheetsGrids.pasteBlock(in: &doc, source: source)
            let g = doc.root.grid!
            XCTAssertEqual(doc.selection, GridSelection(grid: [], x: 0, y: 0, w: 4, h: 2))
            XCTAssertEqual(g.widths, [125, 110, 125, 170])
            XCTAssertTrue(firstTargetRef.contains(g.cells[1].nodeId ?? "missing"))
            XCTAssertEqual(Set([1, 3, 5, 7].compactMap { g.cells[$0].nodeId }).count, 4)
            for i in [0, 2, 4, 6] {
                var tableCell = g.cells[i + 1]
                XCTAssertEqual(g.cells[i].markdown, makeReference(&tableCell, kind: "grid"))
            }
            doc.root.grid!.cells[1].grid!.cells[0].text = "Independent"
            XCTAssertEqual(doc.root.grid!.cells[3].grid!.cells[0].text, "Value")
        }

        // 10. Remapping Markdown embed rewrites live references while leaving fenced examples & CRLF intact, and pasteText preserves formatting
        do {
            var twoCells = Sheet.makeEmpty(cols: 2, rows: 1).root.grid!.cells
            let link = makeReference(&twoCells[0], kind: "grid")
            let next = makeReference(&twoCells[1], kind: "grid")
            let oldId = twoCells[0].nodeId!
            let destId = twoCells[1].nodeId!
            let sample = "~~~md\r\n\(link)\r\n~~~\r\nAn example \(link) within a paragraph"
            let remapped = TreeSheetsNodeContent.remapReferences(link + "  \r\n" + sample) { id, _ in
                id == oldId ? destId : nil
            }
            XCTAssertEqual(remapped, next + "  \r\n" + sample)

            // Also verify backtick ``` fences
            let backtickSample = "```markdown\n\(link)\n```\n\(link)"
            let remappedBacktick = TreeSheetsNodeContent.remapReferences(backtickSample) { id, _ in
                id == oldId ? destId : nil
            }
            XCTAssertEqual(remappedBacktick, "```markdown\n\(link)\n```\n\(next)")

            var pDoc = Sheet.makeEmpty(cols: 2, rows: 1)
            pDoc.root.grid!.cells[0].markdown = "# Body"
            pDoc.root.grid!.cells[0].note = "note"
            pDoc.root.grid!.cells[0].style = 1
            pDoc.root.grid!.cells[0].grid = try Grid(cols: 1, rows: 1)
            pDoc.root.grid!.cells[1].background = 123
            let d = SheetDocument(doc: pDoc)
            d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
            try TreeSheetsGrids.pasteText(in: d, input: "=4+5")
            XCTAssertEqual(d.grid?.cells.map(\.text), ["=4+5", "=4+5"])
            XCTAssertEqual(d.grid?.cells.map(\.type), [6, 6])
            XCTAssertEqual(d.grid?.cells[0].markdown, "# Body")
            XCTAssertEqual(d.grid?.cells[0].style, 1)
            XCTAssertEqual(d.grid?.cells[1].background, 123)

            d.choose(GridSelection())
            try TreeSheetsGrids.pasteText(in: d, input: "Shelf")
            XCTAssertEqual(d.editing?.caret.start, 5)
            d.editing?.caret.start = 1
            d.editing?.caret.end = 4
            try TreeSheetsGrids.pasteText(in: d, input: "🦊")
            XCTAssertEqual(d.one?.text, "S🦊f")
            XCTAssertEqual(d.editing?.caret.end, 3)
            d.finish()
            try TreeSheetsGrids.pasteText(in: d, input: "x\ty\nz\tw")
            XCTAssertEqual(d.one?.grid?.cells.map(\.text), ["x", "y", "z", "w"])
            XCTAssertEqual(d.one?.note, "note")
            XCTAssertEqual(d.one?.markdown, "# Body")
            XCTAssertEqual(d.one?.style, 1)

            let plain = SheetDocument(doc: Sheet.makeEmpty(cols: 1, rows: 1))
            try TreeSheetsGrids.pasteText(in: plain, input: "Parent\n\tChild")
            XCTAssertEqual(plain.one?.text, "Parent")
            XCTAssertEqual(plain.one?.grid?.cells[0].text, "Child")
        }
    }

    // MARK: - 9. `tabs.test.ts` Complete 1:1 Suite

    func testTabsMovesSplitsCollapseAndSessionMappingParity() {
        var root = TabLayout.group(TabGroup(tabs: ["a", "b", "c"], selected: "b"))
        root = root.moveTab("a", to: "b", position: .after)
        XCTAssertEqual(root, .group(TabGroup(tabs: ["b", "a", "c"], selected: "a")))

        root = root.moveTab("a", to: "a", position: .bottom)
        root = root.moveTab("b", to: "c", position: .left)
        XCTAssertEqual(root.groups.map(\.tabs), [["b"], ["c"], ["a"]])

        root = root.moveTab("b", to: "a", position: .before)
        XCTAssertEqual(root.groups, [
            TabGroup(tabs: ["c"], selected: "c"),
            TabGroup(tabs: ["b", "a"], selected: "b")
        ])

        root = root.removeTab("a")!
        root = root.removeTab("c")!
        XCTAssertEqual(root, .group(TabGroup(tabs: ["b"], selected: "b")))
        XCTAssertEqual(root.moveTab("b", to: "b", position: .right), root)
        XCTAssertNil(root.removeTab("b"))

        let layout = TabLayout.split(
            axis: .x,
            fraction: 0.67,
            first: .group(TabGroup(tabs: ["untitled"], selected: "untitled")),
            second: .split(
                axis: .y,
                fraction: 0.41,
                first: .group(TabGroup(tabs: ["x", "y", "missing"], selected: "missing")),
                second: .group(TabGroup(tabs: ["y", "z"], selected: "z"))
            )
        )
        let files: [String: String] = ["x": "one.cts", "y": "two.md", "z": "three.cts"]
        let saved = layout.mapped { files[$0] }
        XCTAssertEqual(saved, .split(
            axis: .y,
            fraction: 0.41,
            first: .group(TabGroup(tabs: ["one.cts", "two.md"], selected: "one.cts")),
            second: .group(TabGroup(tabs: ["three.cts"], selected: "three.cts"))
        ))
        XCTAssertNil(saved?.group(containing: "missing"))
        XCTAssertNil(TabLayout.group(TabGroup(tabs: ["missing"])).mapped { files[$0] })
    }

    // MARK: - 10. `zoom.test.ts` Complete 1:1 Suite

    private func makeNestedZoomFixture() throws -> SheetDocument {
        var s = Sheet.makeEmpty(cols: 2, rows: 1)
        for idx in 0..<2 {
            var sub = try Grid(cols: 2, rows: 1, styleCell: s.root.grid!.cells[idx])
            var inner = try Grid(cols: 2, rows: 1, styleCell: sub.cells[0])
            inner.cells[1].text = "Inside"
            sub.cells[0].grid = inner
            s.root.grid!.cells[idx].grid = sub
        }
        return SheetDocument(doc: s)
    }

    func testZoomRevealFoldMixedSelectionAndZoomBiasResizeUndoBoundaries() throws {
        // 1. Revealing cell unfolds route from common view without adding undo entry
        do {
            let d = try makeNestedZoomFixture()
            d.doc.root.modifyCell(at: [0]) { $0.grid?.folded = true }
            d.doc.root.modifyCell(at: [0, 0]) { $0.grid?.folded = true }
            d.markWritten(d.saveVersion)

            d.reveal([0, 0, 1])
            XCTAssertEqual(d.doc.view, [])
            XCTAssertEqual(try d.doc.selectedPath(), [0, 0, 1])
            XCTAssertEqual(d.doc.cell(at: [0])?.grid?.folded, false)
            XCTAssertEqual(d.doc.cell(at: [0, 0])?.grid?.folded, false)
            XCTAssertFalse(d.dirty)
            XCTAssertFalse(d.canUndo)

            d.doc.root.modifyCell(at: [0]) { $0.grid?.folded = true }
            d.doc.root.modifyCell(at: [0, 0]) { $0.grid?.folded = true }
            d.choose(GridSelection())
            XCTAssertTrue(d.zoom(1))
            d.reveal([0, 0, 1])
            XCTAssertEqual(d.doc.view, [0])
            XCTAssertEqual(d.doc.cell(at: [0])?.grid?.folded, true)
            XCTAssertEqual(d.doc.cell(at: [0, 0])?.grid?.folded, false)

            XCTAssertTrue(d.zoom(-1, fromRoot: true))
            XCTAssertEqual(d.doc.view, [])
            XCTAssertEqual(try d.doc.selectedPath(), [0])

            try d.enterGrid()
            XCTAssertEqual(try d.doc.selectedPath(), [0, 0])
            XCTAssertEqual(d.doc.cell(at: [0])?.grid?.folded, false)

            d.parent()
            XCTAssertEqual(try d.doc.selectedPath(), [0])
            d.parent()
            XCTAssertEqual(d.sel, GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
            XCTAssertFalse(d.dirty)
        }

        // 2. Folding mixed selection first closes every selected grid, and one undo restores mix
        do {
            let d = try makeNestedZoomFixture()
            d.doc.root.grid!.cells[0].grid!.folded = true
            d.choose(GridSelection(grid: [], x: 0, y: 0, w: 2, h: 1))
            let folds: () -> [Bool] = { d.doc.root.grid!.cells.map { $0.grid!.folded } }

            try runEdit("FOLD", on: d, thin: false)
            XCTAssertEqual(folds(), [true, true])
            d.undo()
            XCTAssertEqual(folds(), [true, false])
            d.redo()
            try runEdit("FOLD", on: d, thin: false)
            XCTAssertEqual(folds(), [false, false])
            try runEdit("FOLDALL", on: d, thin: false)
            XCTAssertEqual(d.doc.cell(at: [1, 0])?.grid?.folded, true)
            try runEdit("UNFOLDALL", on: d, thin: false)
            XCTAssertEqual(d.doc.cell(at: [1, 0])?.grid?.folded, false)
        }

        // 3. Column and text size use selection, zoom bias, and native resize undo boundaries
        do {
            let d = try makeNestedZoomFixture()
            let original = d.grid!.widths[0]
            d.resize(.width, steps: 3, recursive: false, wheel: true)
            d.endResize()
            d.resize(.width, steps: -1, recursive: true)
            XCTAssertEqual(d.grid?.widths, [original + 10, original])
            XCTAssertEqual(d.one?.grid?.widths[0], original - 5)
            d.undo()
            XCTAssertEqual(d.grid?.widths[0], original)
            XCTAssertFalse(d.canUndo)

            d.resize(.width, steps: 2, recursive: true)
            try runEdit("RESETWIDTH", on: d, thin: false)
            XCTAssertEqual(d.grid?.widths[0], 80)
            XCTAssertEqual(d.one?.grid?.widths[0], original + 10)

            d.choose(GridSelection(grid: [0, 0], x: 1, y: 0))
            d.modifyOne { $0.size = 4 }
            XCTAssertTrue(d.zoom(2))
            d.resize(.text, steps: -20, recursive: false, wheel: true)
            XCTAssertEqual(d.one?.size, 12)
            d.resize(.text, steps: 80, recursive: false, wheel: true)
            XCTAssertEqual(d.one?.size, -36)
            d.endResize()
            d.resize(.text, steps: -1, recursive: false, wheel: true)
            d.undo()
            XCTAssertEqual(d.one?.size, -36)
            d.undo()
            XCTAssertEqual(d.one?.size, 4)
        }
    }

    // MARK: - 11. Bundled Upstream `.lobster` Scripts (`Statistics.lobster` & `Export JSON.lobster`) + `ts.*` Builtins E2E

    private final class HeadlessAgentClient {
        let process: Process
        let socketPath: String
        let token: String
        private var nextID: Int = 1

        init(process: Process, socketPath: String, token: String) {
            self.process = process
            self.socketPath = socketPath
            self.token = token
        }

        private func send(_ payload: [String: Any]) throws -> [String: Any] {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: "HeadlessAgentClient", code: Int(errno))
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
                throw NSError(domain: "HeadlessAgentClient", code: Int(errno))
            }

            var line = try JSONSerialization.data(withJSONObject: payload)
            line.append(0x0a)
            try line.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var written = 0
                while written < line.count {
                    let n = Darwin.write(fd, base.advanced(by: written), line.count - written)
                    if n > 0 { written += n }
                    else if errno == EINTR { continue }
                    else { throw NSError(domain: "HeadlessAgentClient", code: Int(errno)) }
                }
            }

            var buf = Data()
            var chunk = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    buf.append(chunk, count: n)
                    if buf.contains(0x0a) { break }
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw NSError(domain: "HeadlessAgentClient", code: Int(errno))
                }
            }
            if let nl = buf.firstIndex(of: 0x0a) {
                buf = Data(buf[..<nl])
            }
            guard let obj = try JSONSerialization.jsonObject(with: buf) as? [String: Any] else {
                throw NSError(domain: "HeadlessAgentClient", code: -1)
            }
            return obj
        }

        @discardableResult
        func command(_ name: String, args: [String: Any] = [:], file: StaticString = #filePath, line: UInt = #line) throws -> [String: Any] {
            let id = "\(nextID)"
            nextID += 1
            let reply = try send(["id": id, "token": token, "cmd": "command", "name": name, "args": args])
            if (reply["ok"] as? Bool) != true {
                XCTFail("Agent command '\(name)' failed: \(reply["error"] ?? "unknown")", file: file, line: line)
            }
            return (reply["result"] as? [String: Any]) ?? [:]
        }

        func evalLobster(file scriptFile: String = "test.lobster", code: String = "") throws -> (ok: Bool, result: String, error: String) {
            let id = "\(nextID)"
            nextID += 1
            let reply = try send(["id": id, "token": token, "cmd": "eval", "file": scriptFile, "code": code])
            return (
                (reply["ok"] as? Bool) ?? false,
                (reply["result"] as? String) ?? "",
                (reply["error"] as? String) ?? ""
            )
        }

        func shutdown() {
            if process.isRunning {
                _ = try? send(["id": "quit", "token": token, "cmd": "command", "name": "EXIT", "args": [:]])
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

    private func launchHeadlessAgent(userDataDir: URL) throws -> HeadlessAgentClient {
        let testBundleURL = Bundle(for: Self.self).bundleURL
        let binDir = testBundleURL.deletingLastPathComponent()
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            binDir.appendingPathComponent("TreeSheetsApp"),
            repoRoot.appendingPathComponent(".build/debug/TreeSheetsApp"),
            repoRoot.appendingPathComponent(".build/arm64-apple-macosx/debug/TreeSheetsApp"),
            repoRoot.appendingPathComponent("release/TreeSheets.app/Contents/MacOS/TreeSheets")
        ]
        guard let execURL = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("TreeSheetsApp binary not found")
        }

        try FileManager.default.createDirectory(at: userDataDir, withIntermediateDirectories: true)
        let marker = userDataDir.appendingPathComponent("endpoint.txt")
        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = [
            "--isolated",
            "--headless",
            "--agent",
            "--user-data-dir=\(userDataDir.path)",
            "--agent-endpoint=\(marker.path)"
        ]
        try proc.run()

        let expectedSock = "/tmp/TreeSheets-agent-\(NSUserName())-\(proc.processIdentifier).sock"
        let deadline = Date().addingTimeInterval(10.0)
        var tok: String? = nil
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: expectedSock),
               let t = try? String(contentsOfFile: expectedSock + ".token", encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               t.count == 32 {
                tok = t
                break
            }
            usleep(25_000)
        }
        return HeadlessAgentClient(process: proc, socketPath: expectedSock, token: try XCTUnwrap(tok))
    }

    /// Computes exact expected `(cells, utf8Chars)` for `Statistics.lobster` on `selection`.
    private func expectedStatistics(in sheet: Sheet, selection s: GridSelection) -> (cells: Int, chars: Int) {
        let evaluated = TreeSheetsFormulas.evaluateAll(in: sheet)
        guard let g = sheet.cell(at: s.grid)?.grid else { return (0, 0) }
        var cells = 0
        var chars = 0
        func visit(_ cell: Cell, path: CellPath) {
            cells += 1
            let display = (cell.type == 6) ? (evaluated[path] ?? cell.text) : cell.text
            chars += display.utf8.count
            if let sub = cell.grid {
                for (i, child) in sub.cells.enumerated() {
                    visit(child, path: path + [i])
                }
            }
        }
        for j in 0..<g.cells.count {
            let col = j % g.cols
            let row = j / g.cols
            if col >= s.x && col < s.x + s.w && row >= s.y && row < s.y + s.h {
                visit(g.cells[j], path: s.grid + [j])
            }
        }
        return (cells, chars)
    }

    /// Computes exact expected recursive array/string structure produced by `Export JSON.lobster`.
    private func expectedExportedJSONTree(in sheet: Sheet) -> [Any] {
        let evaluated = TreeSheetsFormulas.evaluateAll(in: sheet)
        func buildArray(_ cell: Cell, path: CellPath) -> [Any] {
            let text = (cell.type == 6) ? (evaluated[path] ?? cell.text) : cell.text
            var arr: [Any] = [text]
            if let g = cell.grid {
                for (i, child) in g.cells.enumerated() {
                    let childPath = path + [i]
                    if child.grid != nil {
                        arr.append(buildArray(child, path: childPath))
                    } else {
                        let childText = (child.type == 6) ? (evaluated[childPath] ?? child.text) : child.text
                        arr.append(childText)
                    }
                }
            }
            return arr
        }
        return buildArray(sheet.root, path: [])
    }

    func testBundledStatisticsAndExportJSONLobsterScriptsAndBuiltinsEndToEnd() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ts-bundled-lobster-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let statsScriptURL = URL(fileURLWithPath: "\(Self.scriptsDirectory)/Statistics.lobster")
        let exportJSONScriptURL = URL(fileURLWithPath: "\(Self.scriptsDirectory)/Export JSON.lobster")
        let statsCode = try String(contentsOf: statsScriptURL, encoding: .utf8)
        let exportJSONCode = try String(contentsOf: exportJSONScriptURL, encoding: .utf8)

        let client = try launchHeadlessAgent(userDataDir: tempDir.appendingPathComponent("profile"))
        defer { client.shutdown() }

        // 1. Run BOTH `Statistics.lobster` AND `Export JSON.lobster` on `personel_file.cts`, `complex_eval.cts`, and `todo_calendar.cts`
        for docName in ["personel_file.cts", "complex_eval.cts", "todo_calendar.cts"] {
            let docURL = URL(fileURLWithPath: "\(Self.examplesDirectory)/\(docName)")
            let referenceSheet = try TreeSheetsCTS.readCTS(Data(contentsOf: docURL))
            let rootGrid = try XCTUnwrap(referenceSheet.root.grid)

            _ = try client.command("open", args: ["path": docURL.path])

            // A) Full root grid selection statistics
            let fullSel = GridSelection(grid: [], x: 0, y: 0, w: rootGrid.cols, h: rootGrid.rows)
            _ = try client.command("select", args: [
                "grid": [],
                "x": fullSel.x,
                "y": fullSel.y,
                "w": fullSel.w,
                "h": fullSel.h
            ])
            let statsRun = try client.evalLobster(file: statsScriptURL.path, code: statsCode)
            XCTAssertTrue(statsRun.ok, "Statistics.lobster failed on \(docName): \(statsRun.error)")
            let expectedFull = expectedStatistics(in: referenceSheet, selection: fullSel)
            let stateAfterFullStats = try client.command("getState")
            XCTAssertEqual(
                stateAfterFullStats["statusMessage"] as? String,
                "Selection contains \(expectedFull.cells) cell(s) with \(expectedFull.chars) character(s)",
                "Full-sheet Statistics.lobster mismatch on \(docName)"
            )

            // B) Single-branch `[0]` selection statistics
            let branchSel = GridSelection(grid: [], x: 0, y: 0, w: 1, h: 1)
            _ = try client.command("select", args: ["grid": [], "x": 0, "y": 0, "w": 1, "h": 1])
            let branchStatsRun = try client.evalLobster(file: "Statistics.lobster") // also exercises file-only resolution!
            XCTAssertTrue(branchStatsRun.ok, "File-only Statistics.lobster failed on \(docName): \(branchStatsRun.error)")
            let expectedBranch = expectedStatistics(in: referenceSheet, selection: branchSel)
            let stateAfterBranchStats = try client.command("getState")
            XCTAssertEqual(
                stateAfterBranchStats["statusMessage"] as? String,
                "Selection contains \(expectedBranch.cells) cell(s) with \(expectedBranch.chars) character(s)",
                "Single-branch Statistics.lobster mismatch on \(docName)"
            )

            // C) `Export JSON.lobster` end-to-end JSON file generation & structural comparison
            let jsonOutURL = tempDir.appendingPathComponent("\(docName).exported.json")
            _ = try client.command("queueFileDialog", args: ["path": jsonOutURL.path])
            let exportRun = try client.evalLobster(file: exportJSONScriptURL.path, code: exportJSONCode)
            XCTAssertTrue(exportRun.ok, "Export JSON.lobster failed on \(docName): \(exportRun.error)")

            let stateAfterExport = try client.command("getState")
            XCTAssertEqual(
                stateAfterExport["statusMessage"] as? String,
                "JSON export of \(jsonOutURL.path) successful",
                "Export JSON.lobster status mismatch on \(docName)"
            )
            let exportedBytes = try Data(contentsOf: jsonOutURL)
            let parsedJSON = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: exportedBytes) as? [Any],
                "Exported JSON was not a valid JSON array for \(docName)"
            )
            let expectedTree = expectedExportedJSONTree(in: referenceSheet)
            XCTAssertEqual(
                parsedJSON as NSArray,
                expectedTree as NSArray,
                "Exported JSON tree structure mismatch on \(docName)"
            )
        }

        // Verify `Export JSON.lobster` cancellation path when user cancels file dialog (`""`)
        let cancelRun = try client.evalLobster(file: "Export JSON.lobster")
        XCTAssertTrue(cancelRun.ok, "Cancelled Export JSON.lobster failed: \(cancelRun.error)")
        let stateAfterCancel = try client.command("getState")
        XCTAssertEqual(stateAfterCancel["statusMessage"] as? String, "export cancelled")

        // 2. Comprehensive custom Lobster script exercising `ts.*` builtins & non-root `mutateGrid` cursor/selection/view tracking
        let customBuiltinsScript = """
        import std

        ts.new_document(2, 2)
        // Zoom into [1] later to test view tracking across ancestor row insertion
        ts.goto_child(1)
        ts.set_text("ViewBranch")
        ts.create_grid(1, 1)
        ts.goto_child(0)
        ts.set_text("InsideView")
        ts.select()
        ts.zoom(1)

        // Mutate non-root cell [0] with insert_row / insert_column and verify cursor stays at [0]!
        ts.goto_root()
        ts.goto_child(0)
        ts.set_text("Grid0")
        ts.create_grid(2, 2)
        ts.insert_row(1)
        ts.insert_column(2)
        let pAfterInsert = ts.get_path()
        let dims = ts.num_columns_rows()
        assert(pAfterInsert.length == 1 and pAfterInsert[0] == 0)
        assert(dims[0] == 3 and dims[1] == 3)

        // Populate numbers + formula + decomposed Unicode text in [0]'s 3x3 grid
        ts.goto_column_row(0, 0)
        ts.set_text("30")
        ts.goto_parent()
        ts.goto_column_row(0, 1)
        ts.set_text("10")
        ts.goto_parent()
        ts.goto_column_row(0, 2)
        ts.set_formula("15 + 5")
        let fRaw = ts.get_formula()
        let fVal = ts.get_text()
        assert(fRaw == "=15 + 5" and fVal == "20")
        ts.goto_parent()

        // Grid numeric aggregates on [0] (values: 30, 10, 20)
        assert(ts.grid_count() == 3)
        assert(ts.grid_sum() == 60.0)
        assert(ts.grid_min() == 10.0)
        assert(ts.grid_max() == 30.0)
        assert(ts.grid_avg() == 20.0)
        assert(ts.grid_median() == 20.0)

        // Sort rows inside [0] and verify selection is preserved!
        ts.select_range(int2 { 0, 0 }, int2 { 3, 3 })
        ts.sort_selection(false)
        assert(ts.has_selection())
        ts.goto_column_row(0, 0)
        let firstAfterSort = ts.get_text()
        assert(firstAfterSort == "10")
        ts.goto_parent()

        // Decomposed Unicode find_text & copy_current / paste_into_current
        ts.goto_column_row(1, 0)
        ts.set_text("a\u{0301}bc")
        ts.copy_current()
        ts.goto_parent()
        let decomposedHits = ts.find_text("a", false)
        assert(decomposedHits.length == 1)
        ts.goto_column_row(2, 0)
        assert(ts.paste_into_current())
        assert(ts.get_text() == "a\u{0301}bc")

        // Insert row at root index 0 (shifting ViewBranch in 2-col root from [1] (1,0) to [3] (1,1)) and verify goto_view() tracks [3]!
        ts.goto_root()
        ts.insert_row(0)
        ts.goto_view()
        let viewPath = ts.get_path()
        assert(viewPath.length == 1 and viewPath[0] == 3 and ts.get_text() == "ViewBranch")

        // Program evaluation on a subtree cell via ts.evaluate(0)
        ts.goto_root()
        ts.goto_child(0)
        ts.create_grid(4, 1)
        ts.goto_child(0)
        ts.set_text("9")
        ts.goto_parent()
        ts.goto_child(1)
        ts.set_text("inc")
        ts.set_cell_type(1)
        ts.goto_parent()
        ts.goto_child(2)
        ts.set_text("*")
        ts.set_cell_type(1)
        ts.goto_parent()
        ts.goto_child(3)
        ts.set_text("4")
        ts.goto_parent()
        let evalText = ts.evaluate(0)

        // Undo & Redo inside Lobster
        assert(ts.undo())
        assert(ts.redo())

        ts.agent_result("{firstAfterSort}|{fVal}|{evalText}")
        """

        let customRun = try client.evalLobster(code: customBuiltinsScript)
        XCTAssertTrue(customRun.ok, "Custom ts.* builtins Lobster script failed: \(customRun.error)")
        XCTAssertEqual(customRun.result, "10|20|40")
    }
}
