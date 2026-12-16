import Foundation

public enum TreeSheetsExchange {
    // MARK: - BOM-Aware Text Decoding (R052)

    /// Decodes UTF-16 LE (`FF FE`), UTF-16 BE (`FE FF`), or UTF-8 (`EF BB BF` / unprefixed) text data (`R052`),
    /// handling odd trailing bytes and unpaired UTF-16 surrogates deterministically without failing.
    public static func decodeTextData(_ data: Data) -> String {
        let bytes = [UInt8](data)
        if bytes.count >= 2 {
            if bytes[0] == 0xff && bytes[1] == 0xfe {
                return decodeUTF16Lossy(bytes: bytes, startOffset: 2, littleEndian: true)
            }
            if bytes[0] == 0xfe && bytes[1] == 0xff {
                return decodeUTF16Lossy(bytes: bytes, startOffset: 2, littleEndian: false)
            }
        }
        if bytes.count >= 3 && bytes[0] == 0xef && bytes[1] == 0xbb && bytes[2] == 0xbf {
            return String(decoding: bytes.dropFirst(3), as: UTF8.self)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func decodeUTF16Lossy(bytes: [UInt8], startOffset: Int, littleEndian: Bool) -> String {
        guard bytes.count > startOffset else { return "" }
        let rem = bytes.count - startOffset
        let pairCount = rem / 2
        var units: [UInt16] = []
        units.reserveCapacity(pairCount + (rem % 2))
        var idx = startOffset
        for _ in 0..<pairCount {
            let b0 = UInt16(bytes[idx])
            let b1 = UInt16(bytes[idx + 1])
            units.append(littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1))
            idx += 2
        }
        if rem % 2 != 0 {
            units.append(0xfffd)
        }
        return String(decoding: units, as: UTF16.self)
    }

    // MARK: - CSV / TSV Delimited Import & Export (R006, R040, R052)

    public static func delimited(data: Data, separator: Character = ",", defaultWidth: Int = 80) throws -> Grid {
        try delimited(decodeTextData(data), separator: separator, defaultWidth: defaultWidth)
    }

    public static func delimited(_ source: String, separator: Character = ",", defaultWidth: Int = 80) throws -> Grid {
        var text = source
        if text.hasPrefix("\u{feff}") {
            text.removeFirst()
        }
        text = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let scalars = Array(text.unicodeScalars)
        let sepScalar = separator.unicodeScalars.first ?? ","
        var rows: [[String]] = []
        var row: [String] = []
        var field = String.UnicodeScalarView()
        var quote = false
        var i = 0

        while i < scalars.count {
            let ch = scalars[i]
            if quote {
                if ch == "\"" && i + 1 < scalars.count && scalars[i + 1] == "\"" {
                    field.append("\"")
                    i += 1
                } else if ch == "\"" {
                    quote = false
                } else {
                    field.append(ch == "\n" ? " " : ch)
                }
            } else if ch == "\"" && field.isEmpty {
                quote = true
            } else if ch == sepScalar {
                row.append(String(field))
                field.removeAll(keepingCapacity: true)
            } else if ch == "\n" {
                row.append(String(field))
                rows.append(row)
                row = []
                field.removeAll(keepingCapacity: true)
            } else {
                field.append(ch)
            }
            i += 1
        }

        if !row.isEmpty || !field.isEmpty || rows.isEmpty || scalars.last != "\n" {
            row.append(String(field))
            rows.append(row)
        }

        let maxCols = rows.reduce(1) { max($0, $1.count) }
        var g = try Grid(cols: maxCols, rows: max(1, rows.count), defaultWidth: defaultWidth)
        for (y, r) in rows.enumerated() {
            for (x, v) in r.enumerated() {
                g.cells[y * g.cols + x].text = cleanTreeSheetsText(v)
            }
        }
        return g
    }

    public static func csv(
        _ g: Grid,
        separator: Character = ",",
        gridPath: CellPath = [],
        evaluated: [CellPath: String]? = nil
    ) -> String {
        let sepStr = String(separator)
        func escapeCell(_ c: Cell, path: CellPath) -> String {
            let s = evaluated?[path] ?? c.text
            if separator == "\t"
                && (!s.isEmpty || g.cols > 1)
                && !s.hasPrefix("\"")
                && !s.contains("\t") {
                return s
            }
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }

        return (0..<g.rows).map { y in
            (0..<g.cols).map { x in
                let idx = y * g.cols + x
                return escapeCell(g.cells[idx], path: gridPath + [idx])
            }.joined(separator: sepStr)
        }.joined(separator: "\n")
    }

    // MARK: - Indented Text Outline Import & Export (R008, upstream/src/system.h:861-896)

    /// Exact C++ `System::CountCol` (`upstream/src/system.h:861-865`):
    /// counts leading ASCII space (`' '`) and tab (`'\t'`) indentation characters.
    public static func countLeadingIndent(_ line: String) -> Int {
        var col = 0
        for scalar in line.unicodeScalars {
            if scalar == " " || scalar == "\t" {
                col += 1
            } else {
                break
            }
        }
        return col
    }

    public static func indented(
        data: Data,
        defaultWidth: Int = 80,
        maxDepth: Int = TreeSheetsConstants.maxDepth,
        clampDepth: Bool = false
    ) throws -> Grid {
        try indented(
            decodeTextData(data),
            defaultWidth: defaultWidth,
            maxDepth: maxDepth,
            clampDepth: clampDepth
        )
    }

    /// Parses an indented text outline into a nested grid, matching C++ `System::FillRows`
    /// (`upstream/src/system.h:875-896`). When `clampDepth` is `true`, lines indented deeper
    /// than `maxDepth` become sibling rows at the deepest allowed level; when `false`, exceeding
    /// `maxDepth` throws `TreeSheetsError.invalidDimensions`.
    public static func indented(
        _ source: String,
        defaultWidth: Int = 80,
        maxDepth: Int = TreeSheetsConstants.maxDepth,
        clampDepth: Bool = false
    ) throws -> Grid {
        let limitDepth = max(1, maxDepth)
        let normalized = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        // Collect non-empty lines with exact C++ `CountCol` (`' '` and `'\t'`) + `FilterControls`.
        var parsedLines: [(col: Int, text: String)] = []
        parsedLines.reserveCapacity(rawLines.count)
        for line in rawLines {
            let scalars = Array(line.unicodeScalars)
            var col = 0
            while col < scalars.count && (scalars[col] == " " || scalars[col] == "\t") {
                col += 1
            }
            if col >= scalars.count { continue }
            let remainder = TreeSheetsTextNavigation.string(from: scalars[col..<scalars.count])
            parsedLines.append((col: col, text: TreeSheetsRichText.filterControls(remainder)))
        }

        guard let firstLine = parsedLines.first else {
            return try Grid(cols: 1, rows: 1, defaultWidth: defaultWidth)
        }

        // Build outline as an explicit tree iteratively (safe against deep nesting stack overflow)
        // mirroring `System::FillRows` (`upstream/src/system.h:875-896`).
        final class OutlineNode {
            var cell: Cell
            var children: [OutlineNode] = []

            init(cell: Cell) {
                self.cell = cell
            }

            func materialize(defaultWidth: Int) throws -> Cell {
                var out = cell
                if !children.isEmpty {
                    var g = try Grid(cols: 1, rows: children.count, styleCell: out, defaultWidth: defaultWidth)
                    g.cells = try children.map { try $0.materialize(defaultWidth: defaultWidth) }
                    out.grid = g
                }
                return out
            }
        }

        struct FillFrame {
            let owner: OutlineNode
            let column: Int
            let depth: Int // depth of `owner`; children of `owner` have `depth + 1`
        }

        let rootNode = OutlineNode(cell: Cell())
        var frames: [FillFrame] = [FillFrame(owner: rootNode, column: firstLine.col, depth: 0)]

        for entry in parsedLines {
            while frames.count > 1 && entry.col < frames[frames.count - 1].column {
                frames.removeLast()
            }
            let top = frames[frames.count - 1]
            if entry.col > top.column, let lastChild = top.owner.children.last {
                let childDepth = top.depth + 1
                if childDepth < limitDepth {
                    frames.append(FillFrame(owner: lastChild, column: entry.col, depth: childDepth))
                    var nestedCell = Cell(inheritingStyleFrom: lastChild.cell)
                    nestedCell.text = entry.text
                    lastChild.children.append(OutlineNode(cell: nestedCell))
                } else if clampDepth {
                    // `upstream/src/system.h:881-883`: lines beyond `g_max_depth` become sibling rows at that level.
                    var siblingCell = Cell(inheritingStyleFrom: top.owner.cell)
                    siblingCell.text = entry.text
                    top.owner.children.append(OutlineNode(cell: siblingCell))
                } else {
                    throw TreeSheetsError.invalidDimensions("Grid nesting is too deep.")
                }
            } else {
                var siblingCell = Cell(inheritingStyleFrom: top.owner.cell)
                siblingCell.text = entry.text
                top.owner.children.append(OutlineNode(cell: siblingCell))
            }
        }

        let materializedRoot = try rootNode.materialize(defaultWidth: defaultWidth)
        if let g = materializedRoot.grid {
            return g
        }
        return try Grid(cols: 1, rows: 1, defaultWidth: defaultWidth)
    }

    public static func plain(
        _ c: Cell,
        depth: Int = 0,
        path: CellPath = [],
        evaluated: [CellPath: String]? = nil
    ) -> String {
        let title = (evaluated?[path] ?? c.text) + (c.image >= 0 ? " " : "")
        let pad = String(repeating: "  ", count: max(0, depth))
        var out = pad + title + "\n"
        if let g = c.grid {
            for (i, child) in g.cells.enumerated() {
                out += plain(child, depth: depth + 1, path: path + [i], evaluated: evaluated)
            }
        }
        return out
    }

    public static func subtreeText(
        _ c: Cell,
        format: Int = 0,
        path: CellPath = [],
        evaluated: [CellPath: String]? = nil
    ) -> String {
        guard let g = c.grid else {
            return evaluated?[path] ?? c.text
        }
        if format == 1 {
            return csv(g, separator: ",", gridPath: path, evaluated: evaluated) + "\n"
        }
        if format == 2 {
            return xmlGrid(g, depth: 1)
        }
        return g.cells.enumerated().map { idx, child in
            plain(child, depth: 1, path: path + [idx], evaluated: evaluated)
        }.joined()
    }

    // MARK: - XML & OPML Import / Export (R012, R013, R014, R015, R051, R053)

    public static func escapeXML(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func xmlHex(_ n: UInt32) -> String {
        String(format: "0x%06X", n & 0xffffff)
    }

    /// Exact XML declaration and internal DTD header emitted by `A_EXPXML` in original C++ TreeSheets `v2.24.14`
    /// (`upstream/src/document.h:2197-2206`).
    public static let xmlDocumentHeader: String =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        + "<!DOCTYPE cell [\n"
        + "<!ELEMENT cell (grid)>\n"
        + "<!ELEMENT grid (row*)>\n"
        + "<!ELEMENT row (cell*)>\n"
        + "]>\n"

    public static func xml(_ c: Cell, depth: Int = 0, includeHeader: Bool = false) -> String {
        let header = includeHeader ? Self.xmlDocumentHeader : ""
        let pad = String(repeating: "  ", count: max(0, depth))
        var attrs: [String] = []

        func addIntAttr(_ name: String, _ value: Int, _ def: Int) {
            if value != def {
                attrs.append("\(name)=\"\(value)\"")
            }
        }
        func addColorAttr(_ name: String, _ value: UInt32, _ def: UInt32) {
            if (value & 0xffffff) != (def & 0xffffff) {
                attrs.append("\(name)=\"\(xmlHex(value))\"")
            }
        }

        addIntAttr("valign", Int(c.valign), 0)
        addIntAttr("align", Int(c.align), 0)
        addIntAttr("type", Int(c.type), 0)
        addColorAttr("colorfg", c.color, 0)
        addColorAttr("colorbg", c.background, 0xffffff)
        addIntAttr("stylebits", Int(c.style), 0)
        addIntAttr("relsize", -Int(c.size), 0)

        var value = ""
        var end = 0
        let chars = Array(c.text.unicodeScalars)
        for r in c.runs {
            let rStart = max(end, min(chars.count, r.start))
            let rEnd = max(rStart, min(chars.count, r.start + r.length))
            value += escapeXML(TreeSheetsTextNavigation.string(from: chars[end..<rStart]))
            let colorPart = r.color.map { " colorfg=\"\(xmlHex($0))\"" } ?? ""
            value += "<run stylebits=\"\(r.style)\"\(colorPart)>"
                + escapeXML(TreeSheetsTextNavigation.string(from: chars[rStart..<rEnd]))
                + "</run>"
            end = rEnd
        }
        value += escapeXML(TreeSheetsTextNavigation.string(from: chars[end..<chars.count]))
        let tagAttrs = attrs.isEmpty ? "" : (" " + attrs.joined(separator: " "))
        let gridPart = c.grid.map { xmlGrid($0, depth: depth + 1) } ?? ""
        return header + pad + "<cell" + tagAttrs + ">" + value + "\n" + gridPart + pad + "</cell>\n"
    }

    public static func xmlGrid(_ g: Grid, depth: Int) -> String {
        let pad = String(repeating: "  ", count: max(0, depth))
        let attrs = (g.folded ? " folded=\"1\"" : "")
            + ((g.border & 0xffffff) != 0xa0a0a0 ? " bordercolor=\"\(xmlHex(g.border))\"" : "")
            + (g.spacing != 3 ? " outerspacing=\"\(g.spacing)\"" : "")

        var rowsOut = ""
        for y in 0..<g.rows {
            rowsOut += pad + "<row>\n"
            for x in 0..<g.cols {
                rowsOut += xml(g.cells[y * g.cols + x], depth: depth)
            }
            rowsOut += pad + "</row>\n"
        }
        return pad + "<grid" + attrs + ">\n" + rowsOut + pad + "</grid>\n"
    }

    private static func parseXMLNumber(_ raw: String?) -> Int {
        guard let raw else { return 0 }
        let trimmed = TreeSheetsFormulas.trimJSWhitespace(raw)
        if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
            guard let u = UInt64(trimmed.dropFirst(2), radix: 16) else { return 0 }
            return Int(min(u, UInt64(Int32.max)))
        }
        if trimmed.hasPrefix("-0x") || trimmed.hasPrefix("-0X") {
            guard let u = UInt64(trimmed.dropFirst(3), radix: 16) else { return 0 }
            let clamped = min(u, UInt64(Int32.max) + 1)
            return -Int(clamped)
        }
        if let i64 = Int64(trimmed) {
            return Int(max(Int64(Int32.min), min(Int64(Int32.max), i64)))
        }
        if let dblVal = Double(trimmed), dblVal.isFinite {
            let truncated = trunc(dblVal)
            if truncated <= Double(Int32.min) { return Int(Int32.min) }
            if truncated >= Double(Int32.max) { return Int(Int32.max) }
            return Int(truncated)
        }
        return 0
    }

    private static func stripTrailingNewlineIndent(_ s: String) -> String {
        // Matches `/(?:\n[ \t]*)+$/` in `exchange.ts` without touching spaces before the trailing newline (`R013`).
        let scalars = Array(s.unicodeScalars)
        var end = scalars.count
        while true {
            var cursor = end
            while cursor > 0 && (scalars[cursor - 1] == " " || scalars[cursor - 1] == "\t") {
                cursor -= 1
            }
            if cursor > 0 && scalars[cursor - 1] == "\n" {
                end = cursor - 1
            } else {
                break
            }
        }
        if end == scalars.count { return s }
        return TreeSheetsTextNavigation.string(from: scalars[0..<end])
    }

    private final class ParsedXMLElement {
        let name: String
        let attributes: [(name: String, value: String)]
        var children: [ParsedXMLChild] = []

        init(name: String, attributes: [(name: String, value: String)]) {
            self.name = name
            self.attributes = attributes
        }

        var elementChildren: [ParsedXMLElement] {
            children.compactMap { child in
                if case .element(let el) = child { return el }
                return nil
            }
        }

        var fullTextContent: String {
            var out = ""
            for child in children {
                switch child {
                case .text(let s):
                    out += s
                case .element(let el):
                    out += el.fullTextContent
                }
            }
            return out
        }

        func attributeValue(_ key: String) -> String? {
            attributes.first(where: { $0.name == key })?.value
        }
    }

    private enum ParsedXMLChild {
        case element(ParsedXMLElement)
        case text(String)
    }

    private final class ExactXMLTreeBuilder: NSObject, XMLParserDelegate {
        var root: ParsedXMLElement?
        var stack: [ParsedXMLElement] = []
        var parseError: Error?
        var depthExceeded: Bool = false
        var elementCountExceeded: Bool = false
        private var elementCount: Int = 0
        private static let maxXMLParseDepth = TreeSheetsConstants.maxDepth + 16
        private static let maxXMLElements = TreeSheetsConstants.maxCells + 1024

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            if stack.count >= Self.maxXMLParseDepth {
                depthExceeded = true
                parser.abortParsing()
                return
            }
            elementCount += 1
            if elementCount > Self.maxXMLElements {
                elementCountExceeded = true
                parser.abortParsing()
                return
            }
            let sortedAttrs = attributeDict.keys.sorted().map { (name: $0, value: attributeDict[$0]!) }
            let el = ParsedXMLElement(name: elementName, attributes: sortedAttrs)
            if let parent = stack.last {
                parent.children.append(.element(el))
            } else {
                root = el
            }
            stack.append(el)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            _ = stack.popLast()
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard let current = stack.last else { return }
            if case .text(let prev)? = current.children.last {
                current.children[current.children.count - 1] = .text(prev + string)
            } else {
                current.children.append(.text(string))
            }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            guard let current = stack.last else { return }
            let str = String(decoding: CDATABlock, as: UTF8.self)
            if case .text(let prev)? = current.children.last {
                current.children[current.children.count - 1] = .text(prev + str)
            } else {
                current.children.append(.text(str))
            }
        }

        func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
            if self.parseError == nil {
                self.parseError = parseError
            }
        }
    }

    public static func fromXML(data: Data, includeAttributes: Bool = false) throws -> Sheet {
        try fromXML(decodeTextData(data), includeAttributes: includeAttributes)
    }

    public static func fromXML(_ source: String, includeAttributes: Bool = false) throws -> Sheet {
        guard let xmlData = source.data(using: .utf8) else {
            throw TreeSheetsError.corruptedFile("Cannot parse XML.")
        }
        let parser = XMLParser(data: xmlData)
        parser.shouldProcessNamespaces = false
        parser.shouldResolveExternalEntities = false
        let builder = ExactXMLTreeBuilder()
        parser.delegate = builder
        let ok = parser.parse()
        if builder.depthExceeded {
            throw TreeSheetsError.invalidDimensions("Grid nesting is too deep.")
        }
        if builder.elementCountExceeded {
            throw TreeSheetsError.invalidDimensions("XML document contains too many elements.")
        }
        guard ok, builder.parseError == nil, let rootElement = builder.root else {
            throw TreeSheetsError.corruptedFile("Cannot parse XML.")
        }

        func intField(_ el: ParsedXMLElement, _ name: String, fallback: Int) -> Int {
            guard let raw = el.attributeValue(name) else { return fallback }
            return parseXMLNumber(raw)
        }

        func fill(_ c: inout Cell, element el: ParsedXMLElement, depth: Int) throws {
            if depth > TreeSheetsConstants.maxDepth {
                throw TreeSheetsError.invalidDimensions("Grid nesting is too deep.")
            }
            let tagName = el.name
            var children = el.elementChildren.filter { !(tagName == "cell" && $0.name == "run") }

            if tagName == "cell" {
                var scalarLen = 0
                var rawText = ""
                for child in el.children {
                    switch child {
                    case .element(let childEl):
                        if childEl.name != "run" {
                            break
                        }
                        let runText = childEl.fullTextContent
                        let size = runText.unicodeScalars.count
                        // `upstream/src/system.h:757`: skip empty `<run>` nodes.
                        if size == 0 {
                            continue
                        }
                        let fgColor: UInt32? = (childEl.attributeValue("colorfg") != nil)
                            ? UInt32(bitPattern: Int32(truncatingIfNeeded: intField(childEl, "colorfg", fallback: 0))) & 0xffffff
                            : nil
                        c.runs.append(TextRun(
                            start: scalarLen,
                            length: size,
                            style: UInt32(clamping: max(0, intField(childEl, "stylebits", fallback: 0))),
                            color: fgColor
                        ))
                        rawText += runText
                        scalarLen += size
                    case .text(let piece):
                        // Comments are never emitted into `.children` (`R014`), and leading spaces before `<run>` are preserved (`R013`).
                        rawText += piece
                        scalarLen += piece.unicodeScalars.count
                    }
                    if case .element(let childEl) = child, childEl.name != "run" {
                        break
                    }
                }
                c.text = cleanTreeSheetsText(stripTrailingNewlineIndent(rawText))
            } else {
                let directPieces = el.children.compactMap { child -> String? in
                    if case .text(let t) = child { return t }
                    return nil
                }.joined()
                let trimmed = TreeSheetsFormulas.trimJSWhitespace(directPieces)
                if !trimmed.isEmpty {
                    var collapsed = ""
                    var prevSpace = false
                    for scalar in trimmed.unicodeScalars {
                        if TreeSheetsTextNavigation.isJSWhitespace(scalar) {
                            if !prevSpace {
                                collapsed.append(" ")
                                prevSpace = true
                            }
                        } else {
                            collapsed.unicodeScalars.append(scalar)
                            prevSpace = false
                        }
                    }
                    c.text = collapsed
                }
            }

            if tagName == "cell" {
                c.color = UInt32(bitPattern: Int32(truncatingIfNeeded: intField(el, "colorfg", fallback: 0))) & 0xffffff
                c.background = UInt32(bitPattern: Int32(truncatingIfNeeded: intField(el, "colorbg", fallback: 0xffffff))) & 0xffffff
                let parsedType = intField(el, "type", fallback: 0)
                c.type = (0...6).contains(parsedType) ? UInt8(parsedType) : 0
                // `upstream/src/system.h:802` + `cell.h:486` (`SyncFormula`): ensure formula cells start with `=`.
                if c.type == 6 && !c.text.hasPrefix("=") {
                    c.text = "=" + c.text
                }
                c.style = UInt32(clamping: max(0, intField(el, "stylebits", fallback: 0)))
                let relSize = max(-512, min(512, intField(el, "relsize", fallback: 0)))
                c.size = Int32(-relSize)
                // `upstream/src/system.h:803-808`: reject out-of-range align/valign back to AUTO (0).
                let parsedAlign = intField(el, "align", fallback: 0)
                c.align = (0...3).contains(parsedAlign) ? UInt8(parsedAlign) : 0
                let parsedVAlign = intField(el, "valign", fallback: 0)
                c.valign = (0...3).contains(parsedVAlign) ? UInt8(parsedVAlign) : 0
            }
            // `upstream/src/system.h:810`: normalize imported runs against cell style.
            TreeSheetsRichText.normalizeRuns(&c)

            var ge = el
            if children.count == 1 && children[0].name == "grid" {
                ge = children[0]
                children = ge.elementChildren
            }

            if ge.name == "grid" && !children.isEmpty && children.allSatisfy({ $0.name == "row" }) {
                let maxCols = children.reduce(1) { max($0, $1.elementChildren.count) }
                var g = try Grid(cols: maxCols, rows: children.count)
                for (y, rowEl) in children.enumerated() {
                    let rowCells = rowEl.elementChildren
                    for (x, cellEl) in rowCells.prefix(g.cols).enumerated() {
                        try fill(&g.cells[y * g.cols + x], element: cellEl, depth: depth + 1)
                    }
                }
                g.folded = intField(ge, "folded", fallback: 0) != 0
                g.spacing = min(32, max(0, intField(ge, "outerspacing", fallback: 3)))
                g.border = UInt32(bitPattern: Int32(truncatingIfNeeded: intField(ge, "bordercolor", fallback: 0xa0a0a0))) & 0xffffff
                c.grid = g
            } else {
                let attributes = (includeAttributes && tagName != "cell") ? el.attributes : []
                if children.count == 1 && c.text.isEmpty && attributes.isEmpty {
                    try fill(&c, element: children[0], depth: depth + 1)
                    return
                }
                if children.isEmpty && attributes.isEmpty {
                    return
                }
                let (totalRows, rowOverflow) = attributes.count.addingReportingOverflow(children.count)
                guard !rowOverflow else {
                    throw TreeSheetsError.invalidDimensions("Invalid grid dimensions.")
                }
                var g = try Grid(cols: 1, rows: totalRows)
                for (idx, attrItem) in attributes.enumerated() {
                    g.cells[idx].text = cleanTreeSheetsText(attrItem.value)
                }
                for (idx, childEl) in children.enumerated() {
                    try fill(&g.cells[attributes.count + idx], element: childEl, depth: depth + 1)
                }
                c.grid = g
            }
        }

        var doc = Sheet.makeEmpty(cols: 1, rows: 1)
        if rootElement.name.lowercased() == "opml" {
            func importOutlines(from parentEl: ParsedXMLElement, into owner: inout Cell, depth: Int) throws {
                if depth > TreeSheetsConstants.maxDepth {
                    throw TreeSheetsError.invalidDimensions("Grid nesting is too deep.")
                }
                let items = parentEl.elementChildren.filter { $0.name.lowercased() == "outline" }
                guard !items.isEmpty else { return }
                var g = try Grid(cols: 1, rows: items.count, styleCell: owner)
                for (idx, itemEl) in items.enumerated() {
                    let label = itemEl.attributeValue("text") ?? itemEl.attributeValue("title") ?? ""
                    g.cells[idx].text = cleanTreeSheetsText(label)
                    if let opmlNote = itemEl.attributeValue("_note"), !opmlNote.isEmpty {
                        g.cells[idx].note = cleanTreeSheetsText(opmlNote)
                    }
                    try importOutlines(from: itemEl, into: &g.cells[idx], depth: depth + 1)
                }
                owner.grid = g
            }

            if let body = rootElement.elementChildren.first(where: { $0.name.lowercased() == "body" }) {
                try importOutlines(from: body, into: &doc.root, depth: 0)
            }
            return doc
        }

        var parsedRoot = Cell()
        try fill(&parsedRoot, element: rootElement, depth: 0)
        if parsedRoot.grid != nil {
            doc.root = parsedRoot
        } else {
            doc.root.grid?.cells[0] = parsedRoot
        }
        return doc
    }

    // MARK: - JSON & Markdown Outline Export

    public struct OutlineJSONNode: Codable, Hashable, Sendable {
        public var text: String
        public var evaluatedText: String?
        public var note: String?
        public var markdown: String?
        public var cols: Int?
        public var rows: Int?
        public var children: [[OutlineJSONNode]]?

        public init(
            text: String,
            evaluatedText: String? = nil,
            note: String? = nil,
            markdown: String? = nil,
            cols: Int? = nil,
            rows: Int? = nil,
            children: [[OutlineJSONNode]]? = nil
        ) {
            self.text = text
            self.evaluatedText = evaluatedText
            self.note = note
            self.markdown = markdown
            self.cols = cols
            self.rows = rows
            self.children = children
        }
    }

    public static func exportJSON(
        _ sheet: Sheet,
        view: CellPath? = nil,
        evaluated explicitEvaluated: [CellPath: String]? = nil
    ) throws -> String {
        let basePath = view ?? sheet.view
        let rootCell = sheet.cell(at: basePath) ?? sheet.root
        let results = explicitEvaluated ?? TreeSheetsFormulas.evaluateAll(in: sheet)

        func buildNode(_ c: Cell, path: CellPath) -> OutlineJSONNode {
            let evalVal = results[path]
            let rows: [[OutlineJSONNode]]?
            if let g = c.grid {
                rows = (0..<g.rows).map { y in
                    (0..<g.cols).map { x in
                        let idx = y * g.cols + x
                        return buildNode(g.cells[idx], path: path + [idx])
                    }
                }
            } else {
                rows = nil
            }
            return OutlineJSONNode(
                text: c.text,
                evaluatedText: (evalVal != nil && evalVal != c.text) ? evalVal : nil,
                note: c.note.isEmpty ? nil : c.note,
                markdown: c.markdown,
                cols: c.grid?.cols,
                rows: c.grid?.rows,
                children: rows
            )
        }

        let tree = buildNode(rootCell, path: basePath)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(tree)
        return String(decoding: data, as: UTF8.self)
    }

    public static func exportMarkdown(
        _ sheet: Sheet,
        view: CellPath? = nil,
        evaluated explicitEvaluated: [CellPath: String]? = nil
    ) -> String {
        let basePath = view ?? sheet.view
        let rootCell = sheet.cell(at: basePath) ?? sheet.root
        let results = explicitEvaluated ?? TreeSheetsFormulas.evaluateAll(in: sheet)
        var lines: [String] = []

        func escapeMDTable(_ s: String) -> String {
            s.replacingOccurrences(of: "|", with: "\\|")
                .replacingOccurrences(of: "\n", with: "<br>")
        }

        func renderCell(_ c: Cell, path: CellPath, headingDepth: Int, bulletDepth: Int?) {
            let display = results[path] ?? c.text
            if !display.isEmpty {
                if let bDepth = bulletDepth {
                    lines.append(String(repeating: "  ", count: bDepth) + "- " + display)
                } else if headingDepth > 0 {
                    let hashes = String(repeating: "#", count: min(6, headingDepth))
                    lines.append("\(hashes) \(display)")
                    lines.append("")
                }
            }
            if !c.note.isEmpty {
                let indent = bulletDepth.map { String(repeating: "  ", count: $0 + 1) } ?? ""
                for noteLine in c.note.components(separatedBy: "\n") {
                    lines.append("\(indent)> \(noteLine)")
                }
                if bulletDepth == nil { lines.append("") }
            }
            if let md = c.markdown, !md.isEmpty {
                lines.append(md)
                lines.append("")
            }
            guard let g = c.grid else { return }

            let isFlatMultiColTable = g.cols > 1 && g.cells.allSatisfy { $0.grid == nil }
            if isFlatMultiColTable {
                if bulletDepth != nil { lines.append("") }
                let headerCells = (0..<g.cols).map { x -> String in
                    escapeMDTable(results[path + [x]] ?? g.cells[x].text)
                }
                lines.append("| " + headerCells.joined(separator: " | ") + " |")
                lines.append("| " + Array(repeating: "---", count: g.cols).joined(separator: " | ") + " |")
                if g.rows > 1 {
                    for y in 1..<g.rows {
                        let rowCells = (0..<g.cols).map { x -> String in
                            let idx = y * g.cols + x
                            return escapeMDTable(results[path + [idx]] ?? g.cells[idx].text)
                        }
                        lines.append("| " + rowCells.joined(separator: " | ") + " |")
                    }
                }
                lines.append("")
            } else {
                let nextHeading = display.isEmpty ? max(1, headingDepth) : (headingDepth + 1)
                let useBullets = (bulletDepth != nil) || (nextHeading > 3 && g.cols == 1)
                let nextBullet: Int? = useBullets ? ((bulletDepth ?? -1) + 1) : nil
                for (idx, child) in g.cells.enumerated() {
                    renderCell(
                        child,
                        path: path + [idx],
                        headingDepth: nextHeading,
                        bulletDepth: nextBullet
                    )
                }
                if bulletDepth == nil && nextBullet != nil {
                    lines.append("")
                }
            }
        }

        let rootDisplay = results[basePath] ?? rootCell.text
        renderCell(rootCell, path: basePath, headingDepth: rootDisplay.isEmpty ? 0 : 1, bulletDepth: nil)
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }
}
