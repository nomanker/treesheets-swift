import Foundation
import CoreGraphics

/// Full vector SVG 1.1 / SVG 2 exporter matching `Drawing.tsx` and `io.ts` (`svgSource`) 1:1.
/// Supports full-view `EXPSVG`, selection-cropped `COPYSVG` (`cropRect`), internal `#ts-cell-...` & external/relative `R018` hyperlinks,
/// quadratic-Bezier (`draw == 2`) & bubble (`draw == 1`) tree layouts, rounded borders (`ROUND0`..`ROUND6`), checkboxes, notes (`<title>`),
/// embedded `fold.svg` badges, base64 PNG/JPEG `<image>` elements at view-level display sizes, and `TreeSheetsPrinting.printPage(svg:...)`.
public enum TreeSheetsVectorSVGRenderer {
    /// Exact upstream `images/render/fold.svg` badge markup embedded as `data:image/svg+xml;base64,...` (`io.ts` lines 92–97).
    public static let foldSVGMarkup: String = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16">
    <path d="M4.5,1.5h7v3h3v7h-3v3h-7v-3h-3v-7h3z" fill="#fff" stroke="#2e2e2e" stroke-linejoin="round"/>
    <path d="M6,3h4v3h3v4h-3v3h-4v-3h-3v-4h3z" fill="#505050"/>
    </svg>
    """

    public static let foldSVGDataURI: String = "data:image/svg+xml;base64," + Data(foldSVGMarkup.utf8).base64EncodedString()

    /// Convenience entry point that performs `TreeSheetsLayout.layout` and renders a vector SVG document string.
    public static func renderSVG(
        sheet: Sheet,
        options: ViewOptions = ViewOptions(),
        filter: Set<CellPath>? = nil,
        formulaResults: [CellPath: String]? = nil,
        cropRect: CGRect? = nil,
        includeLinks: Bool = true
    ) -> String {
        let evaluated = formulaResults ?? TreeSheetsFormulas.evaluateAll(in: sheet)
        let root = TreeSheetsLayout.layout(
            sheet: sheet,
            options: options,
            filter: filter,
            formulaResults: evaluated
        )
        return renderSVG(
            sheet: sheet,
            layoutRoot: root,
            options: options,
            formulaResults: evaluated,
            cropRect: cropRect,
            includeLinks: includeLinks
        )
    }

    /// Convenience UTF-8 `Data` entry point that performs `TreeSheetsLayout.layout` and encodes the SVG string as UTF-8.
    public static func renderSVGData(
        sheet: Sheet,
        options: ViewOptions = ViewOptions(),
        filter: Set<CellPath>? = nil,
        formulaResults: [CellPath: String]? = nil,
        cropRect: CGRect? = nil,
        includeLinks: Bool = true
    ) -> Data {
        Data(
            renderSVG(
                sheet: sheet,
                options: options,
                filter: filter,
                formulaResults: formulaResults,
                cropRect: cropRect,
                includeLinks: includeLinks
            ).utf8
        )
    }

    /// UTF-8 `Data` helper for a precomputed `LayoutBox` + `Sheet`.
    public static func renderSVGData(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        formulaResults: [CellPath: String] = [:],
        cropRect: CGRect? = nil,
        includeLinks: Bool = true
    ) -> Data {
        Data(
            renderSVG(
                sheet: sheet,
                layoutRoot: layoutRoot,
                options: options,
                formulaResults: formulaResults,
                cropRect: cropRect,
                includeLinks: includeLinks
            ).utf8
        )
    }

    /// Renders selection-cropped vector SVG (`COPYSVG` / `GetSubSVG`, `upstream/src/document.h:1966-1989`) for
    /// `selection` (or the active `sheet.selection`), falling back to the full view when `selection` is `nil`.
    public static func renderSelectionSVG(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        formulaResults: [CellPath: String] = [:],
        selection explicitSelection: GridSelection? = nil,
        includeLinks: Bool = true
    ) throws -> String {
        let sel = explicitSelection ?? sheet.selection
        var cropRect: CGRect? = nil
        if let sel {
            if sel.isThin {
                throw TreeSheetsError.invalidDimensions("This operation doesn't work on thin selections.")
            }
            cropRect = TreeSheetsLayout.selectionRect(for: sel, in: layoutRoot, sheet: sheet)
        }
        return renderSVG(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: options,
            formulaResults: formulaResults,
            cropRect: cropRect,
            selection: sel,
            includeLinks: includeLinks
        )
    }

    /// Computes the selection-crop backdrop color and whether selected `DS_GRID` cells completely cover it
    /// (`upstream/src/document.h:1970-1983`).
    /// Walks up ancestor cells while `cell.draw == 2` (`DS_BLOBLINE`), stopping at `layoutRoot` (`view` root)
    /// and falling back to the document background (`layoutRoot.parentBg`).
    public static func selectionBackdrop(
        for selection: GridSelection,
        in layoutRoot: LayoutBox,
        sheet: Sheet
    ) -> (color: UInt32, covered: Bool) {
        var ancestorPath: CellPath? = selection.grid
        var resolvedBox: LayoutBox? = nil
        while let path = ancestorPath {
            guard let box = TreeSheetsLayout.box(for: path, in: layoutRoot) else {
                resolvedBox = nil
                break
            }
            if box.cell.draw != 2 {
                resolvedBox = box
                break
            }
            if path == layoutRoot.path {
                resolvedBox = nil
                break
            }
            ancestorPath = Array(path.dropLast())
        }
        let bg = resolvedBox?.bg ?? layoutRoot.parentBg

        var covered = false
        if let gridBox = TreeSheetsLayout.box(for: selection.grid, in: layoutRoot),
           let g = gridBox.cell.grid,
           selection.w > 0, selection.h > 0 {
            let maxX = min(g.cols, selection.x + selection.w)
            let maxY = min(g.rows, selection.y + selection.h)
            if selection.x >= 0, selection.y >= 0, selection.x < maxX, selection.y < maxY {
                covered = true
                for y in selection.y..<maxY {
                    for x in selection.x..<maxX {
                        let idx = y * g.cols + x
                        guard idx >= 0 && idx < gridBox.children.count else {
                            covered = false
                            break
                        }
                        let childBox = gridBox.children[idx]
                        if !(childBox.cell.draw == 0 && childBox.bg != bg) {
                            covered = false
                            break
                        }
                    }
                    if !covered { break }
                }
            }
        }
        return (bg, covered)
    }

    /// Renders a precomputed `LayoutBox` + `Sheet` into a standalone well-formed SVG string matching `Drawing.tsx` & `io.ts` `svgSource`.
    public static func renderSVG(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        formulaResults: [CellPath: String] = [:],
        cropRect: CGRect? = nil,
        selection: GridSelection? = nil,
        includeLinks: Bool = true
    ) -> String {
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let docW = max(1.0, Double(docSize.width))
        let docH = max(1.0, Double(docSize.height))

        let viewX: Double
        let viewY: Double
        let viewW: Double
        let viewH: Double
        if let cropRect, cropRect.width > 0.0, cropRect.height > 0.0 {
            viewX = Double(cropRect.origin.x)
            viewY = Double(cropRect.origin.y)
            viewW = max(1.0, Double(cropRect.size.width))
            viewH = max(1.0, Double(cropRect.size.height))
        } else {
            viewX = 0.0
            viewY = 0.0
            viewW = docW
            viewH = docH
        }

        // Pre-pass when `includeLinks == true`: collect all laid-out cell paths and resolve internal hyperlink targets (`R065`).
        var laidOutPaths = Set<CellPath>()
        var linkedTargetPaths = Set<CellPath>()
        var resolvedInternalAnchors: [InternalLinkKey: String] = [:]

        if includeLinks {
            func indexLaidOutBoxes(_ box: LayoutBox) {
                laidOutPaths.insert(box.path)
                for child in box.children {
                    indexLaidOutBoxes(child)
                }
            }
            indexLaidOutBoxes(layoutRoot)

            func collectInternalLinks(_ box: LayoutBox) {
                if !box.tiny {
                    for line in box.lines {
                        for piece in line.pieces where piece.internalLink {
                            guard let label = piece.link, !label.isEmpty else { continue }
                            let lookupKey = InternalLinkKey(fromPath: box.path, targetLabel: label)
                            if resolvedInternalAnchors[lookupKey] != nil { continue }
                            if let matched = TreeSheetsHTML.linkedCell(
                                in: sheet.root,
                                from: box.path,
                                label: label,
                                evaluated: formulaResults
                            ),
                            laidOutPaths.contains(matched.path),
                            !matched.path.isEmpty {
                                linkedTargetPaths.insert(matched.path)
                                resolvedInternalAnchors[lookupKey] = "#" + cellAnchorID(for: matched.path)
                            }
                        }
                    }
                }
                for child in box.children {
                    collectInternalLinks(child)
                }
            }
            collectInternalLinks(layoutRoot)
        }

        var imageDataURICache: [Int: String] = [:]
        var emittedAnchorIDs = Set<String>()

        var out = ""
        out.reserveCapacity(4096)

        out += "<svg xmlns=\"http://www.w3.org/2000/svg\""
        out += " viewBox=\"\(fmt(viewX)) \(fmt(viewY)) \(fmt(viewW)) \(fmt(viewH))\""
        out += " width=\"\(fmt(viewW))\" height=\"\(fmt(viewH))\">"

        let subSelectionGridBox: LayoutBox? = {
            guard let sel = selection, cropRect != nil, !sel.isThin else { return nil }
            return TreeSheetsLayout.box(for: sel.grid, in: layoutRoot)
        }()

        if let sel = selection, let gridBox = subSelectionGridBox, gridBox.cell.grid != nil {
            // Selection-cropped `COPYSVG` (`GetSubSVG`, `upstream/src/document.h:1970-1988`):
            // Walk up `DS_BLOBLINE` ancestors stopping at `view` root, and omit backdrop rect only when
            // every selected cell is `DS_GRID` with a contrasting background color.
            let backdrop = selectionBackdrop(for: sel, in: layoutRoot, sheet: sheet)
            if !backdrop.covered {
                out += "<rect x=\"\(fmt(viewX))\" y=\"\(fmt(viewY))\" width=\"\(fmt(viewW))\" height=\"\(fmt(viewH))\" fill=\"\(TreeSheetsColor.cssHex(backdrop.color))\"/>"
            }
            out += "<g transform=\"translate(\(fmt(gridBox.x)) \(fmt(gridBox.y)))\">"
        } else {
            // 1. Canvas backdrop (`Drawing.tsx` line 403)
            out += "<rect width=\"\(fmt(docW))\" height=\"\(fmt(docH))\" fill=\"\(TreeSheetsColor.cssHex(layoutRoot.parentBg))\"/>"

            // 2. Zoomed view breadcrumbs (`Drawing.tsx` lines 404–408)
            let crumbs = TreeSheetsLayout.breadcrumbs(for: sheet, formulaResults: formulaResults)
            for (idx, crumb) in crumbs.enumerated() {
                let cx = 6 + idx * 12
                let cy = 14 + idx * 14
                out += "<text x=\"\(cx)\" y=\"\(cy)\" font-size=\"12\" font-family=\"\(escapeXMLAttribute(options.font))\" fill=\"#888\">\(escapeXMLText(crumb))</text>"
            }

            // 3. Root gutter translation group + recursive `CellDrawing` (`Drawing.tsx` lines 409–411)
            out += "<g transform=\"translate(\(fmt(layoutRoot.x)) \(fmt(layoutRoot.y)))\">"
        }

        func appendCellDrawing(
            _ b: LayoutBox,
            parentOriginX: Double,
            parentOriginY: Double,
            gap: Double,
            isRoot: Bool
        ) {
            let c = b.cell
            let relX = isRoot ? 0.0 : (b.x - parentOriginX)
            let relY = isRoot ? 0.0 : (b.y - parentOriginY)
            let pathKey = b.path.map(String.init).joined(separator: ".")
            let displayText = formulaResults[b.path] ?? c.text
            let hasHeader = !c.text.isEmpty || c.image >= 0 || !displayText.isEmpty
            let bgHex = TreeSheetsColor.cssHex(b.bg)

            out += "<g transform=\"translate(\(fmt(relX)) \(fmt(relY)))\""
            if includeLinks && linkedTargetPaths.contains(b.path) {
                let anchorID = cellAnchorID(for: b.path)
                if emittedAnchorIDs.insert(anchorID).inserted {
                    out += " id=\"\(escapeXMLAttribute(anchorID))\""
                }
            }
            out += " data-cell=\"\(pathKey)\""
            if !isRoot {
                let aria = displayText.isEmpty ? "Empty cell" : displayText
                out += " role=\"gridcell\" aria-label=\"\(escapeXMLAttribute(aria))\""
            }
            out += ">"

            // Cell background (`Drawing.tsx` lines 108–134)
            if c.draw == 0 && b.bg != b.parentBg {
                out += "<rect x=\"-1\" y=\"-1\" width=\"\(fmt(b.w + 2.0))\" height=\"\(fmt(b.h + 2.0))\" fill=\"\(bgHex)\"/>"
            } else if c.draw != 0 && !b.tiny && (hasHeader || c.grid != nil) {
                let rStr = fmt(max(0.0, options.roundness))
                if c.draw == 1 {
                    out += "<rect x=\"\(fmt(-gap))\" y=\"\(fmt(-gap))\" width=\"\(fmt(b.minW + 2.0 * gap))\" height=\"\(fmt(b.minH + 2.0 * gap))\" rx=\"\(rStr)\" ry=\"\(rStr)\" fill=\"\(bgHex)\"/>"
                } else if hasHeader {
                    out += "<rect x=\"\(fmt(1.0 - gap))\" y=\"\(fmt(1.0 - gap + b.vshift))\" width=\"\(fmt(b.tw + 2.0 * gap + 2.0))\" height=\"\(fmt(b.th + 2.0 * gap + 2.0))\" rx=\"\(rStr)\" ry=\"\(rStr)\" fill=\"\(bgHex)\"/>"
                }
            }

            // Folded grid badge (`fold.svg`) or embedded base64 photo (`Drawing.tsx` lines 135–145)
            if let img = b.image, let docImgRect = TreeSheetsLayout.imageOrBadgeFrame(in: b) {
                let localImgX = Double(docImgRect.minX) - b.x
                let localImgY = Double(docImgRect.minY) - b.y
                if img.imageIndex == TreeSheetsLayout.foldedGridImageIndex {
                    out += "<image href=\"\(foldSVGDataURI)\" x=\"\(fmt(localImgX))\" y=\"\(fmt(localImgY))\" width=\"\(fmt(img.width))\" height=\"\(fmt(img.height))\" data-fold=\"true\"/>"
                } else if img.imageIndex >= 0 && img.imageIndex < sheet.images.count {
                    let dataURI: String
                    if let cached = imageDataURICache[img.imageIndex] {
                        dataURI = cached
                    } else {
                        let pic = sheet.images[img.imageIndex]
                        let encoded = "data:\(pic.format.mimeType);base64,\(pic.bytes.base64EncodedString())"
                        imageDataURICache[img.imageIndex] = encoded
                        dataURI = encoded
                    }
                    out += "<image href=\"\(dataURI)\" x=\"\(fmt(localImgX))\" y=\"\(fmt(localImgY))\" width=\"\(fmt(img.width))\" height=\"\(fmt(img.height))\"/>"
                }
            }

            // Text lines, tiny micro-bars & `<a href="...">` hyperlink wrappers (`Drawing.tsx` lines 146–189, `io.ts` lines 67–81)
            for (lineIdx, line) in b.lines.enumerated() {
                let ty = b.vshift + Double(lineIdx) * b.lineH
                if b.tiny {
                    let barStroke = TreeSheetsColor.cssHex(TreeSheetsLayout.tinyLineColor(for: b, in: sheet, searchColor: options.searchColor))
                    var segPath = ""
                    for span in TreeSheetsLayout.tinyLineWordSpans(for: line, fast: options.fast) {
                        segPath += "M\(fmt(span.start)) \(fmt(ty + 0.5))h\(fmt(span.end - span.start))"
                    }
                    if !segPath.isEmpty {
                        out += "<path d=\"\(segPath)\" stroke=\"\(barStroke)\"/>"
                    }
                } else {
                    let localTextX = TreeSheetsLayout.textOffset(in: b, line: line)
                    let rtl = TreeSheetsLayout.isRTL(line.text)
                    let xPos = localTextX + (rtl ? line.width : 0.0)
                    let yPos = ty + 2.0 + b.ascent
                    // Deliberately omit `textLength` on `<text>` elements (`upstream/src/document.h:1947-1962`)
                    // so SVG viewers like Inkscape never stretch and tear right-to-left (Hebrew/Arabic) glyphs apart.
                    out += "<text x=\"\(fmt(xPos))\" y=\"\(fmt(yPos))\" direction=\"\(rtl ? "rtl" : "ltr")\" font-size=\"\(fmt(b.fontSize))\" xml:space=\"preserve\" style=\"white-space:pre\">"

                    for piece in line.pieces {
                        let resolvedColor: UInt32 = b.found ? options.searchColor : (b.filtered ? 0xc0c0c0 : piece.color)
                        let fillHex = TreeSheetsColor.cssHex(resolvedColor)
                        let flags = TextStyleFlags(rawValue: piece.style)
                        let fontFamily = (flags.contains(.fixed) ? options.fixedFont : options.font) + ", sans-serif"

                        var tspan = "<tspan fill=\"\(fillHex)\" font-family=\"\(escapeXMLAttribute(fontFamily))\""
                        if flags.contains(.bold) {
                            tspan += " font-weight=\"bold\""
                        }
                        if flags.contains(.italic) {
                            tspan += " font-style=\"italic\""
                        }
                        if flags.contains(.underline) && flags.contains(.strikethrough) {
                            tspan += " text-decoration=\"underline line-through\""
                        } else if flags.contains(.underline) {
                            tspan += " text-decoration=\"underline\""
                        } else if flags.contains(.strikethrough) {
                            tspan += " text-decoration=\"line-through\""
                        }
                        tspan += ">\(escapeXMLText(piece.text))</tspan>"

                        if includeLinks, let rawTarget = piece.link, !rawTarget.isEmpty {
                            let href: String
                            if piece.internalLink {
                                href = resolvedInternalAnchors[InternalLinkKey(fromPath: b.path, targetLabel: rawTarget)] ?? ""
                            } else {
                                href = TreeSheetsHTML.linkURL(rawTarget)
                            }
                            if !href.isEmpty {
                                out += "<a href=\"\(escapeXMLAttribute(href))\">\(tspan)</a>"
                            } else {
                                out += tspan
                            }
                        } else {
                            out += tspan
                        }
                    }

                    out += "</text>"
                }
            }

            // Checkbox vector overlay (`Drawing.tsx` lines 92, 190–226)
            if !b.tiny,
               let firstLine = b.lines.first,
               let firstScalar = c.text.unicodeScalars.first,
               (firstScalar.value == 0x2610 || firstScalar.value == 0x2611) {
                let glyphW = TreeSheetsLayout.checkGlyphWidth(in: b, options: options)
                let size = max(5.0, floor((b.lineH * 3.0) / 5.0))
                let x = TreeSheetsLayout.textOffset(in: b, line: firstLine)
                let y = b.vshift + 2.0
                let left = x + max(0.0, floor((glyphW - size) / 2.0))
                let top = y + floor((b.lineH - size) / 2.0)
                let color = TreeSheetsLayout.resolvedCheckboxColor(for: b, searchColor: options.searchColor)
                let fgHex = TreeSheetsColor.cssHex(color)
                let checked = (firstScalar.value == 0x2611)
                let (r, g, bl) = TreeSheetsColor.components(color)
                let light = (Double(r) * 0.2126 + Double(g) * 0.7152 + Double(bl) * 0.0722) > 127.0

                out += "<g data-checkbox=\"\" role=\"checkbox\" aria-checked=\"\(checked ? "true" : "false")\">"
                out += "<rect x=\"\(fmt(x))\" y=\"\(fmt(y))\" width=\"\(fmt(glyphW))\" height=\"\(fmt(b.lineH + 1.0))\" fill=\"\(bgHex)\"/>"
                out += "<circle cx=\"\(fmt(left + size / 2.0))\" cy=\"\(fmt(top + size / 2.0))\" r=\"\(fmt(size / 2.0))\" fill=\"\(checked ? fgHex : bgHex)\" stroke=\"\(fgHex)\" stroke-width=\"\(fmt(max(1.0, size / 9.0)))\"/>"
                if checked {
                    out += "<path d=\"M\(fmt(left + size * 0.30)) \(fmt(top + size * 0.50))L\(fmt(left + size * 0.45)) \(fmt(top + size * 0.65))L\(fmt(left + size * 0.70)) \(fmt(top + size * 0.35))\" fill=\"none\" stroke=\"\(light ? "black" : "white")\" stroke-width=\"\(fmt(max(1.0, size / 6.0)))\" stroke-linecap=\"round\" stroke-linejoin=\"round\"/>"
                }
                out += "</g>"
            }

            // Child sub-grid & `GridLines` (`Drawing.tsx` lines 4–71, 93–100, 227)
            if !b.children.isEmpty {
                for child in b.children {
                    appendCellDrawing(
                        child,
                        parentOriginX: b.x,
                        parentOriginY: b.y,
                        gap: b.gap,
                        isRoot: false
                    )
                }
                appendGridLines(for: b, options: options, into: &out)
            }

            // Top-right note corner indicator triangle + `<title>` tooltip (`Drawing.tsx` lines 228–232)
            if !c.note.isEmpty && !b.tiny && !isRoot {
                out += "<path data-note=\"true\" d=\"M\(fmt(b.w - 6.0)) -1h7v7z\" fill=\"\(TreeSheetsColor.cssHex(c.color))\"><title>\(escapeXMLText(c.note))</title></path>"
            }

            out += "</g>"
        }

        if let sel = selection, let gridBox = subSelectionGridBox, let g = gridBox.cell.grid {
            let maxX = min(g.cols, sel.x + sel.w)
            let maxY = min(g.rows, sel.y + sel.h)
            if sel.x >= 0, sel.y >= 0, sel.x < maxX, sel.y < maxY {
                for y in sel.y..<maxY {
                    for x in sel.x..<maxX {
                        let idx = y * g.cols + x
                        guard idx >= 0 && idx < gridBox.children.count else { continue }
                        appendCellDrawing(
                            gridBox.children[idx],
                            parentOriginX: gridBox.x,
                            parentOriginY: gridBox.y,
                            gap: gridBox.gap,
                            isRoot: false
                        )
                    }
                }
            }
            if gridBox.cell.draw == 0 && (sel.w > 1 || sel.h > 1) {
                appendGridLines(for: gridBox, options: options, into: &out)
            }
        } else {
            appendCellDrawing(
                layoutRoot,
                parentOriginX: layoutRoot.x,
                parentOriginY: layoutRoot.y,
                gap: 0.0,
                isRoot: true
            )
        }

        out += "</g></svg>"
        return out
    }

    // MARK: - Grid Lines & Quadratic-Bezier Tree Connectors (`Drawing.tsx` lines 4–71)

    private static func appendGridLines(
        for b: LayoutBox,
        options: ViewOptions,
        into out: inout String
    ) {
        guard let g = b.cell.grid, !b.children.isEmpty else { return }
        let first = b.children[0]
        let last = b.children[b.children.count - 1]
        let firstX = first.x - b.x
        let firstY = first.y - b.y
        let right = (last.x - b.x) + last.w
        let bottom = (last.y - b.y) + last.h
        let m = b.gridMargin
        let hasBorder = (b.spacing != 0.0)

        if b.cell.draw != 0 && !b.children.allSatisfy(\.tiny) {
            guard b.cell.draw == 2 && (!b.cell.text.isEmpty || b.cell.image >= 0) && !b.tiny else {
                return
            }
            let sx = b.cell.vertical ? 10.0 : (b.tw + 6.0)
            let sy = b.vshift + (b.cell.vertical ? (b.th + 4.0) : (floor(b.th / 2.0) + 2.0))
            out += "<g fill=\"none\" stroke=\"#808080\" pointer-events=\"none\">"
            for (idx, child) in b.children.enumerated() where idx % g.cols == 0 && !child.tiny {
                guard child.cell.grid != nil || !child.cell.text.isEmpty || child.cell.image >= 0 else {
                    continue
                }
                let dx = child.x - b.x
                let dy = (child.y - b.y) + child.vshift + floor(child.th / 2.0) + 2.0
                let r = min(8.0, abs(dy - sy), max(0.0, dx - sx))
                let sign: Double = (dy > sy) ? 1.0 : ((dy < sy) ? -1.0 : 0.0)
                out += "<path d=\"M\(fmt(sx)) \(fmt(sy)) V\(fmt(dy - sign * r)) Q\(fmt(sx)) \(fmt(dy)) \(fmt(sx + r)) \(fmt(dy)) H\(fmt(dx))\"/>"
            }
            out += "</g>"
            return
        }

        let s = hasBorder ? 1 : 0
        var d = ""
        if s <= g.cols - s {
            let y1 = fmt(firstY - m - Double(s))
            let y2 = fmt(bottom + m + Double(s))
            for col in s...(g.cols - s) {
                let childRelX = (col < b.children.count) ? (b.children[col].x - b.x) : right
                let at = (col == g.cols ? right : (childRelX - 1.0)) + 0.5
                d += "M\(fmt(at)) \(y1)V\(y2)"
            }
        }
        if s <= g.rows - s {
            let x1 = fmt(firstX - m - Double(s))
            let x2 = fmt(right + m + Double(s))
            for row in s...(g.rows - s) {
                let rowIdx = row * g.cols
                let childRelY = (rowIdx < b.children.count) ? (b.children[rowIdx].y - b.y) : bottom
                let at = (row == g.rows ? bottom : (childRelY - 1.0)) + 0.5
                d += "M\(x1) \(fmt(at))H\(x2)"
            }
        }

        let thickness = max(0.0, b.spacing - 1.0)
        let half = thickness * 0.5
        let gx = firstX - m - 1.0
        let gy = firstY - m - 1.0
        let shapeRendering = options.pdf ? "geometricPrecision" : "crispEdges"
        let innerStroke = TreeSheetsColor.cssHex(
            options.innerBorder ? g.border : (!options.fast && hasBorder ? 0xe5b7b0 : 0xf2dcd8)
        )

        out += "<g pointer-events=\"none\" fill=\"none\">"
        if !options.fast && hasBorder && b.cell.background != 0xffffff {
            out += "<path d=\"\(d)\" shape-rendering=\"\(shapeRendering)\" stroke=\"#ffffff\"/>"
        }
        out += "<path d=\"\(d)\" shape-rendering=\"\(shapeRendering)\" stroke=\"\(innerStroke)\""
        if !options.fast && hasBorder {
            out += " stroke-dasharray=\"1 3\""
        }
        out += "/>"

        if thickness > 0.0 {
            let radius = fmt(max(0.0, options.roundness) + half)
            out += "<rect x=\"\(fmt(gx + 1.0 - half))\" y=\"\(fmt(gy + 1.0 - half))\""
            out += " width=\"\(fmt(right - gx + m + thickness - 1.0))\""
            out += " height=\"\(fmt(bottom - gy + m + thickness - 1.0))\""
            out += " rx=\"\(radius)\" ry=\"\(radius)\""
            out += " stroke-width=\"\(fmt(thickness))\" stroke=\"\(TreeSheetsColor.cssHex(g.border))\"/>"
        }
        out += "</g>"
    }

    // MARK: - Anchor ID, Number Formatting & XML 1.0 Escaping Helpers

    private struct InternalLinkKey: Hashable {
        let fromPath: CellPath
        let targetLabel: String
    }

    public static func cellAnchorID(for path: CellPath) -> String {
        if path.isEmpty {
            return "ts-cell-root"
        }
        return "ts-cell-" + path.map(String.init).joined(separator: "-")
    }

    @inline(__always)
    private static func isValidXML10Scalar(_ v: UInt32) -> Bool {
        v == 0x09
            || v == 0x0a
            || v == 0x0d
            || (v >= 0x20 && v <= 0xd7ff)
            || (v >= 0xe000 && v <= 0xfffd)
            || (v >= 0x10000 && v <= 0x10ffff)
    }

    public static func escapeXMLText(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(input.utf8.count)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x26: // &
                out += "&amp;"
            case 0x3c: // <
                out += "&lt;"
            case 0x3e: // >
                out += "&gt;"
            default:
                if isValidXML10Scalar(scalar.value) {
                    out.unicodeScalars.append(scalar)
                } else {
                    out.append(" ")
                }
            }
        }
        return out
    }

    public static func escapeXMLAttribute(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity(input.utf8.count)
        for scalar in input.unicodeScalars {
            switch scalar.value {
            case 0x26: // &
                out += "&amp;"
            case 0x3c: // <
                out += "&lt;"
            case 0x3e: // >
                out += "&gt;"
            case 0x22: // "
                out += "&quot;"
            default:
                if isValidXML10Scalar(scalar.value) {
                    out.unicodeScalars.append(scalar)
                } else {
                    out.append(" ")
                }
            }
        }
        return out
    }

    private static func fmt(_ value: Double) -> String {
        guard value.isFinite else { return "0" }
        if abs(value) < 1e-9 { return "0" }
        let roundedInt = value.rounded(.toNearestOrAwayFromZero)
        if abs(value - roundedInt) < 1e-9, abs(roundedInt) < 1e15 {
            return String(Int64(roundedInt))
        }
        let fixed = String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), value)
        var trimmed = fixed
        while trimmed.hasSuffix("0") {
            trimmed.removeLast()
        }
        if trimmed.hasSuffix(".") {
            trimmed.removeLast()
        }
        return (trimmed == "-0" || trimmed.isEmpty) ? "0" : trimmed
    }
}
