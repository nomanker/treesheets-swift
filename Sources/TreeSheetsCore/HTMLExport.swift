import Foundation

public struct HTMLSettings {
    public var font: String
    public var fixedFont: String
    public var filename: String?
    public var selection: GridSelection?
    public var flat: ((Cell, CellPath) -> Bool)?

    public init(
        font: String = "Verdana",
        fixedFont: String = "Courier New",
        filename: String? = nil,
        selection: GridSelection? = nil,
        flat: ((Cell, CellPath) -> Bool)? = nil
    ) {
        self.font = font
        self.fixedFont = fixedFont
        self.filename = filename
        self.selection = selection
        self.flat = flat
    }
}

public enum HTMLExportMode: String, Hashable, Codable, Sendable {
    case table = "EXPHTMLT"
    case tableWithExternalImages = "EXPHTMLTE"
    case tableWithInlineImages = "EXPHTMLTI"
    case bullets = "EXPHTMLB"
    case outline = "EXPHTMLO"
}

public struct HTMLExportResult: Hashable, Sendable {
    public var page: String
    public var fragment: String
    public var images: [Picture]

    public init(page: String, fragment: String, images: [Picture] = []) {
        self.page = page
        self.fragment = fragment
        self.images = images
    }
}

public enum TreeSheetsHTML {
    private static let rtlRegex = try! NSRegularExpression(
        pattern: "^[^\\p{L}]*[\\p{Script=Arabic}\\p{Script=Hebrew}]"
    )
    private static let dangerousSchemeRegex = try! NSRegularExpression(
        pattern: "^(?:javascript|vbscript|data):",
        options: [.caseInsensitive]
    )
    private static let externalSchemeRegex = try! NSRegularExpression(
        pattern: "^[a-z][\\w+.-]+:",
        options: [.caseInsensitive]
    )
    private static let windowsDriveRegex = try! NSRegularExpression(
        pattern: "^[a-z]:[\\\\/]",
        options: [.caseInsensitive]
    )
    private static let localRootOrDriveRegex = try! NSRegularExpression(
        pattern: "^(?:/|[a-z]:/)",
        options: [.caseInsensitive]
    )
    private static let windowsNormalizedDriveRegex = try! NSRegularExpression(
        pattern: "^[a-z]:",
        options: [.caseInsensitive]
    )
    private static let relativeFilenameSuffixRegex = try! NSRegularExpression(
        pattern: "^([^?#]*\\.[\\w-]+)([?#].*)$"
    )
    private static let doubleEncodedByteRegex = try! NSRegularExpression(
        pattern: "%25([a-f0-9]{2})",
        options: [.caseInsensitive]
    )
    private static let autoURLRegex = try! NSRegularExpression(
        pattern: "^[\\p{L}]+://\\S+$"
    )

    private static func regexMatches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    public static func isRightToLeftText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return regexMatches(rtlRegex, in: text)
    }

    /// JavaScript `encodeURIComponent` equivalent (`A-Z a-z 0-9 - _ . ! ~ * ' ( )` unescaped).
    public static func encodeURIComponent(_ segment: String) -> String {
        var out = ""
        out.reserveCapacity(segment.utf8.count)
        for byte in segment.utf8 {
            let unescaped = (byte >= 0x41 && byte <= 0x5a) // A-Z
                || (byte >= 0x61 && byte <= 0x7a)          // a-z
                || (byte >= 0x30 && byte <= 0x39)          // 0-9
                || byte == 0x2d || byte == 0x5f || byte == 0x2e // - _ .
                || byte == 0x21 || byte == 0x7e || byte == 0x2a // ! ~ *
                || byte == 0x27 || byte == 0x28 || byte == 0x29 // ' ( )
            if unescaped {
                out.append(Character(UnicodeScalar(byte)))
            } else {
                out.append(String(format: "%%%02X", byte))
            }
        }
        return out
    }

    /// Sanitizes and URL-encodes external, relative (`R018`), and local `file://` hyperlink targets.
    public static func linkURL(_ target: String) -> String {
        let strippedControls = String(target.unicodeScalars.filter { $0.value > 0x20 })
        if regexMatches(dangerousSchemeRegex, in: strippedControls) {
            return ""
        }
        if regexMatches(externalSchemeRegex, in: target) && !regexMatches(windowsDriveRegex, in: target) {
            return target
        }
        let local = target.replacingOccurrences(of: "\\", with: "/")
        if !regexMatches(localRootOrDriveRegex, in: local) {
            if local.hasPrefix("?") || local.hasPrefix("#") {
                return local
            }
            let filename: String
            let suffix: String
            let nsRange = NSRange(local.startIndex..<local.endIndex, in: local)
            if let m = relativeFilenameSuffixRegex.firstMatch(in: local, options: [], range: nsRange),
               let r1 = Range(m.range(at: 1), in: local),
               let r2 = Range(m.range(at: 2), in: local) {
                filename = String(local[r1])
                suffix = String(local[r2])
            } else {
                filename = local
                suffix = ""
            }
            let encodedSegments = filename
                .components(separatedBy: "/")
                .map { seg -> String in
                    let encoded = encodeURIComponent(seg)
                    let segRange = NSRange(encoded.startIndex..<encoded.endIndex, in: encoded)
                    return doubleEncodedByteRegex.stringByReplacingMatches(
                        in: encoded,
                        options: [],
                        range: segRange,
                        withTemplate: "%$1"
                    )
                }
                .joined(separator: "/")
            return encodedSegments + suffix
        }

        let normalizedPath = regexMatches(windowsNormalizedDriveRegex, in: local) ? ("/" + local) : local
        let encodedPath = normalizedPath
            .components(separatedBy: "/")
            .map { seg in
                encodeURIComponent(seg)
                    .replacingOccurrences(of: "%3A", with: ":")
                    .replacingOccurrences(of: "%3a", with: ":")
            }
            .joined(separator: "/")
        return "file://" + encodedPath
    }

    /// Resolves an internal link label to the nearest matching cell (`R065`, `R075`).
    public static func linkedCell(
        in root: Cell,
        from path: CellPath,
        label: String,
        evaluated: [CellPath: String]? = nil
    ) -> (cell: Cell, path: CellPath)? {
        TreeSheetsFormulas.nearest(in: root, from: path) { candidate, candidatePath in
            candidatePath != path
                && !candidatePath.isEmpty
                && (evaluated?[candidatePath] ?? candidate.text) == label
        }
    }

    private static func cssColorUpper(_ native: UInt32) -> String {
        TreeSheetsColor.cssHex(native).uppercased()
    }

    private static func escapeCSSFont(_ font: String) -> String {
        var out = ""
        for scalar in font.unicodeScalars {
            switch scalar {
            case "\\", "'", "\r", "\n", "<", ">", "&":
                out += "\\" + String(scalar.value, radix: 16) + " "
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func cssFontFamily(fixed: Bool, settings: HTMLSettings) -> String {
        let name = escapeCSSFont(fixed ? settings.fixedFont : settings.font)
        return "'" + name + (fixed ? "', monospace" : "', sans-serif")
    }

    private static func effectiveAlign(_ c: Cell, displayText: String) -> Int {
        if c.align != 0 {
            return Int(c.align)
        }
        return isRightToLeftText(displayText) ? 3 : 1
    }

    private static func cssDecoration(_ bits: UInt32) -> String {
        guard (bits & 24) != 0 else { return "" }
        let u = (bits & 8) != 0 ? " underline" : ""
        let s = (bits & 16) != 0 ? " line-through" : ""
        return "text-decoration:\(u)\(s);"
    }

    private static func pictureDataURL(_ pic: Picture) -> String {
        "data:\(pic.format.mimeType);base64,\(pic.bytes.base64EncodedString())"
    }

    public static func exportHTML(
        doc: Sheet,
        view: CellPath = [],
        mode: HTMLExportMode,
        evaluated: [CellPath: String]? = nil,
        settings: HTMLSettings = HTMLSettings()
    ) -> HTMLExportResult {
        exportHTML(
            doc: doc,
            view: view,
            mode: mode.rawValue,
            evaluated: evaluated,
            settings: settings
        )
    }

    public static func exportHTML(
        doc: Sheet,
        view: CellPath = [],
        mode: String = "EXPHTMLT",
        evaluated explicitEvaluated: [CellPath: String]? = nil,
        settings o: HTMLSettings = HTMLSettings()
    ) -> HTMLExportResult {
        let results = explicitEvaluated ?? TreeSheetsFormulas.evaluateAll(in: doc)
        let viewRoot = doc.cell(at: view) ?? doc.root
        let tableMode = (mode != "EXPHTMLB" && mode != "EXPHTMLO")
        let external = (mode == "EXPHTMLTE")
        let inline = (mode == "EXPHTMLTI")

        var attachmentOrder: [String] = []
        var attachments: [String: Picture] = [:]
        var anchors: [CellPath: String] = [:]
        var emittedAnchors = Set<CellPath>()

        var includedPaths: Set<CellPath>? = nil
        if let sel = o.selection, let selGrid = doc.cell(at: sel.grid)?.grid {
            var set = Set<CellPath>()
            for y in max(0, sel.y)..<min(selGrid.rows, sel.y + sel.h) {
                for x in max(0, sel.x)..<min(selGrid.cols, sel.x + sel.w) {
                    let topIdx = y * selGrid.cols + x
                    let topPath = sel.grid + [topIdx]
                    if o.flat != nil {
                        set.insert(topPath)
                    } else {
                        selGrid.cells[topIdx].walk(prefix: topPath) { _, subPath in
                            set.insert(subPath)
                        }
                    }
                }
            }
            includedPaths = set
        }

        // Pre-pass: assign `#cell0`, `#cell1`, ... anchor IDs to internal link targets inside the export scope (`R075`).
        viewRoot.walk(prefix: view) { cell, cellPath in
            if let includedPaths, !includedPaths.contains(cellPath) { return }
            for link in cell.links where link.internalLink {
                guard let target = linkedCell(in: doc.root, from: cellPath, label: link.target, evaluated: results) else {
                    continue
                }
                let tPath = target.path
                if tPath != view
                    && doc.within(tPath, ancestor: view)
                    && (includedPaths == nil || includedPaths!.contains(tPath))
                    && !(o.flat?(target.cell, tPath) ?? false)
                    && anchors[tPath] == nil {
                    anchors[tPath] = "cell\(anchors.count)"
                }
            }
        }

        func renderImage(_ c: Cell, cellPath: CellPath) -> String {
            guard c.image >= 0, c.image < doc.images.count, (external || inline) else {
                return ""
            }
            let pic = doc.images[c.image]
            let src = inline ? pictureDataURL(pic) : TreeSheetsPictures.pictureName(pic)
            if external && attachments[src] == nil {
                attachmentOrder.append(src)
                attachments[src] = pic
            }
            let viewScale = TreeSheetsPictures.pictureViewScale(
                pic,
                pathDepth: cellPath.count,
                viewDepth: view.count
            )
            if pic.levels != nil || viewScale != pic.scale || (inline && viewScale != 1.0) {
                let (w, h) = TreeSheetsPictures.pixels(pic)
                let dispW = max(1, Int((Double(w) / viewScale).rounded(.toNearestOrAwayFromZero)))
                let dispH = max(1, Int((Double(h) / viewScale).rounded(.toNearestOrAwayFromZero)))
                return "<img src=\"\(src)\" width=\"\(dispW)\" height=\"\(dispH)\" />"
            }
            if inline {
                return "<img src=\"\(src)\" />"
            }
            let pct = "\(Int(trunc(100.0 / pic.scale)))%"
            return "<img src=\"\(src)\" width=\"\(pct)\" height=\"\(pct)\" />"
        }

        func renderText(_ c: Cell, cellPath: CellPath) -> String {
            let value = results[cellPath] ?? c.text
            let chars = Array(value.unicodeScalars)
            // Formula display results must not inherit expression runs/links (`R078`, `html.ts:105,133`).
            let useRichSpans = (value == c.text)

            func styled(from: Int, to: Int) -> String {
                let clampedFrom = max(0, min(chars.count, from))
                let clampedTo = max(clampedFrom, min(chars.count, to))
                if c.runs.isEmpty || !tableMode || !useRichSpans {
                    return TreeSheetsExchange.escapeXML(
                        TreeSheetsTextNavigation.string(from: chars[clampedFrom..<clampedTo])
                    )
                }
                var out: [String] = []
                var pos = clampedFrom

                func addSpan(start: Int, end: Int, style: UInt32, fg: UInt32?) {
                    guard end > start else { return }
                    var css = ""
                    if ((style ^ c.style) & 1) != 0 {
                        css += "font-weight: " + ((style & 1) != 0 ? "bold" : "normal") + ";"
                    }
                    if ((style ^ c.style) & 2) != 0 {
                        css += "font-style: " + ((style & 2) != 0 ? "italic" : "normal") + ";"
                    }
                    if ((style ^ c.style) & 4) != 0 {
                        css += "font-family: " + cssFontFamily(fixed: (style & 4) != 0, settings: o) + ";"
                    }
                    css += cssDecoration(style)
                    if let fg {
                        css += "color: " + cssColorUpper(fg) + ";"
                    }
                    let sliceText = TreeSheetsExchange.escapeXML(
                        TreeSheetsTextNavigation.string(from: chars[start..<end])
                    )
                    if css.isEmpty {
                        out.append(sliceText)
                    } else {
                        out.append("<span style=\"\(TreeSheetsExchange.escapeXML(css))\">\(sliceText)</span>")
                    }
                }

                for r in c.runs {
                    let start = max(clampedFrom, r.start)
                    let end = min(clampedTo, r.start + r.length)
                    if end <= start { continue }
                    addSpan(start: pos, end: start, style: c.style, fg: nil)
                    addSpan(start: start, end: end, style: r.style, fg: r.color)
                    pos = end
                }
                addSpan(start: pos, end: clampedTo, style: c.style, fg: nil)
                return out.joined()
            }

            var valueHTML = ""
            var pos = 0
            for link in (useRichSpans ? c.links : []) {
                let start = max(pos, link.start)
                let end = min(chars.count, link.start + link.length)
                if end <= start { continue }
                let href: String
                if link.internalLink {
                    if let target = linkedCell(in: doc.root, from: cellPath, label: link.target, evaluated: results),
                       let anchorId = anchors[target.path] {
                        href = "#" + anchorId
                    } else {
                        href = ""
                    }
                } else {
                    href = linkURL(link.target)
                }
                valueHTML += styled(from: pos, to: start)
                let inner = styled(from: start, to: end)
                if !href.isEmpty {
                    valueHTML += "<a href=\"\(TreeSheetsExchange.escapeXML(href))\">\(inner)</a>"
                } else {
                    valueHTML += inner
                }
                pos = end
            }
            valueHTML += styled(from: pos, to: chars.count)
            valueHTML = renderImage(c, cellPath: cellPath) + valueHTML

            if c.links.isEmpty && !value.isEmpty && regexMatches(autoURLRegex, in: value) && !linkURL(value).isEmpty {
                valueHTML = "<a href=\"\(TreeSheetsExchange.escapeXML(value))\">\(valueHTML)</a>"
            }
            if !valueHTML.isEmpty, let anchorId = anchors[cellPath], !emittedAnchors.contains(cellPath) {
                valueHTML = "<a id=\"\(anchorId)\"></a>" + valueHTML
                emittedAnchors.insert(cellPath)
            }
            if tableMode && cellPath != view && !valueHTML.isEmpty {
                let extraDec = c.runs.isEmpty ? cssDecoration(c.style) : ""
                valueHTML = "<span style=\"white-space: pre-wrap;\(extraDec)\">\(valueHTML)</span>"
            }
            return valueHTML
        }

        let inherit = (o.selection == nil)

        func cellStyle(_ c: Cell, cellPath: CellPath, parent: Cell, parentPath: CellPath) -> String {
            let borderColor = parent.grid?.border ?? TreeSheetsConstants.defaultGridBorder
            var s = "border: 1px solid \(cssColorUpper(borderColor));"
            if !inherit || ((c.style ^ parent.style) & 1) != 0 {
                s += "font-weight: " + ((c.style & 1) != 0 ? "bold" : "normal") + ";"
            }
            if !inherit || ((c.style ^ parent.style) & 2) != 0 {
                s += "font-style: " + ((c.style & 2) != 0 ? "italic" : "normal") + ";"
            }
            if !inherit || ((c.style ^ parent.style) & 4) != 0 {
                s += "font-family: " + cssFontFamily(fixed: (c.style & 4) != 0, settings: o) + ";"
            }

            let displayText = results[cellPath] ?? c.text
            let a = effectiveAlign(c, displayText: displayText)
            let parentAlign = (parentPath == view)
                ? 1
                : effectiveAlign(parent, displayText: results[parentPath] ?? parent.text)
            if !inherit || a != parentAlign {
                let alignNames = ["", "left", "center", "right"]
                let clampedA = (a >= 1 && a <= 3) ? a : 1
                s += "text-align: \(alignNames[clampedA]);"
            }

            if c.valign == 2 || c.valign == 3 {
                s += "vertical-align: " + (c.valign == 2 ? "middle" : "bottom") + ";"
            }

            let tag = doc.tagColors(for: displayText)
            let pTag = doc.tagColors(for: results[parentPath] ?? parent.text)
            let bg = tag?.background ?? c.background
            let pBg = pTag?.background ?? parent.background
            if !inherit || bg != pBg {
                s += "background-color: \(cssColorUpper(bg));"
            }
            let fg = tag?.foreground ?? c.color
            let pFg = pTag?.foreground ?? parent.color
            if !inherit || fg != pFg {
                s += "color: \(cssColorUpper(fg));"
            }
            return s
        }

        func renderTable(_ c: Cell, cellPath: CellPath, indent: Int, sel: GridSelection? = nil) -> String {
            guard let g = c.grid else { return "" }
            let pad = String(repeating: " ", count: indent)
            let fontSize = max(6, 14 - (indent / 2))
            let borderPt = cellPath.isEmpty ? 2 : max(0, g.spacing - 1)
            let left = sel?.x ?? 0
            let top = sel?.y ?? 0
            let w = sel?.w ?? g.cols
            let h = sel?.h ?? g.rows
            let flatFn = o.flat

            func isHidden(_ linearIdx: Int) -> Bool {
                guard let flatFn else { return false }
                return flatFn(g.cells[linearIdx], cellPath + [linearIdx])
            }

            let startX = max(0, min(g.cols, left))
            let endX = max(startX, min(g.cols, left + max(0, w)))
            let startY = max(0, min(g.rows, top))
            let endY = max(startY, min(g.rows, top + max(0, h)))

            let cols = (startX..<endX).filter { x in
                guard flatFn != nil else { return true }
                return (startY..<endY).contains { y in
                    !isHidden(y * g.cols + x)
                }
            }

            var out: [String] = []
            if tableMode {
                out.append("\(pad)<table style=\"border: \(borderPt)pt solid \(cssColorUpper(g.border)); border-collapse: collapse; font-size: \(fontSize)pt;\">\n")
            } else if mode == "EXPHTMLB" {
                out.append("\(pad)<ul style=\"font-size: \(fontSize)pt;\">\n")
            }

            for y in startY..<endY {
                if flatFn != nil && cols.allSatisfy({ isHidden(y * g.cols + $0) }) {
                    continue
                }
                if tableMode {
                    out.append("\(pad)<tr>\n")
                }
                for x in cols {
                    let idx = y * g.cols + x
                    out.append(renderCell(
                        g.cells[idx],
                        cellPath: cellPath + [idx],
                        parent: c,
                        parentPath: cellPath,
                        indent: indent
                    ))
                }
                if tableMode {
                    out.append("\(pad)</tr>\n")
                }
            }

            if tableMode {
                out.append("\(pad)</table>\n")
            } else if mode == "EXPHTMLB" {
                out.append("\(pad)</ul>\n")
            }
            return out.joined()
        }

        func renderCell(
            _ c: Cell,
            cellPath: CellPath,
            parent: Cell?,
            parentPath: CellPath?,
            indent: Int
        ) -> String {
            let pad = String(repeating: " ", count: indent)
            let hidden = o.flat?(c, cellPath) ?? false
            var s = (hidden ? "" : renderText(c, cellPath: cellPath)) + "\n"

            if mode == "EXPHTMLO" {
                let level = max(1, (indent / 2) + (!viewRoot.text.isEmpty ? 1 : 0))
                let trimmed = TreeSheetsTextNavigation.trimTrailingWhitespace(Array(s.unicodeScalars)[...])
                let heading: String
                if level <= 6 {
                    heading = "<h\(level)>\(trimmed)</h\(level)>"
                } else {
                    heading = "<div role=\"heading\" aria-level=\"\(level)\">\(trimmed)</div>"
                }
                let headingLine = !c.text.isEmpty ? "\(pad)\(heading)\n" : ""
                let subPart = (c.grid != nil && o.flat == nil)
                    ? renderTable(c, cellPath: cellPath, indent: indent + 2)
                    : ""
                return headingLine + subPart
            }

            if c.grid != nil && o.flat == nil {
                s += renderTable(c, cellPath: cellPath, indent: indent + 2)
            }

            if let parent, let parentPath, tableMode {
                let styleAttr = TreeSheetsExchange.escapeXML(
                    cellStyle(c, cellPath: cellPath, parent: parent, parentPath: parentPath)
                )
                s = "<td style=\"\(styleAttr)\">\(s)\(pad)</td>\n"
            } else if parent != nil && mode == "EXPHTMLB" && (!c.text.isEmpty || c.grid != nil) {
                s = "<li>\(s)\(pad)</li>\n"
            }
            return pad + s
        }

        let fragment: String
        if let sel = o.selection, let selOwner = doc.cell(at: sel.grid) {
            fragment = renderTable(selOwner, cellPath: sel.grid, indent: 0, sel: sel)
        } else {
            fragment = renderCell(viewRoot, cellPath: view, parent: nil, parentPath: nil, indent: 0)
        }

        let bodyFont = cssFontFamily(fixed: false, settings: o)
        let bodyExtraStyle = ((viewRoot.style & 1) != 0 ? "; font-weight: bold" : "")
            + ((viewRoot.style & 2) != 0 ? "; font-style: italic" : "")
            + ((viewRoot.style & 4) != 0 ? "; font-family: " + TreeSheetsExchange.escapeXML(cssFontFamily(fixed: true, settings: o)) : "")

        let page = "<!DOCTYPE html>\n<html>\n<head>\n<style>\nbody { font-family: \(bodyFont); }\ntd { padding: 3px; vertical-align: top; }\n@media (prefers-color-scheme: dark) {\n  html { filter: invert(1); }\n  img { filter: invert(1); }\n}\nli { }\n</style>\n<title>export of TreeSheets file \(TreeSheetsExchange.escapeXML(o.filename ?? ""))</title>\n<meta charset=\"UTF-8\" />\n</head>\n<body style=\"background-color: \(cssColorUpper(doc.root.background))\(bodyExtraStyle);\">\(fragment)</body>\n</html>\n"

        let deduplicatedImages = attachmentOrder.compactMap { attachments[$0] }
        return HTMLExportResult(page: page, fragment: fragment, images: deduplicatedImages)
    }
}
