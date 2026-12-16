import Foundation
import CoreGraphics
import CoreText
import TreeSheetsCore

public struct PDFPageTilingPlan: Equatable, Sendable {
    public var pageSize: CGSize
    public var printableRect: CGRect
    public var scale: Double
    public var horizontalPages: Int
    public var verticalPages: Int
    public var originX: Double
    public var originY: Double

    public var totalPages: Int {
        horizontalPages * verticalPages
    }

    public init(
        pageSize: CGSize,
        printableRect: CGRect,
        scale: Double,
        horizontalPages: Int,
        verticalPages: Int,
        originX: Double,
        originY: Double
    ) {
        self.pageSize = pageSize
        self.printableRect = printableRect
        self.scale = scale
        self.horizontalPages = max(1, horizontalPages)
        self.verticalPages = max(1, verticalPages)
        self.originX = originX
        self.originY = originY
    }

    /// Top-left page offset for tile `(col, row)` (`0 <= col < horizontalPages`, `0 <= row < verticalPages`).
    public func tileOffset(col: Int, row: Int) -> (x: Double, y: Double) {
        let tx = Double(printableRect.minX) + originX - Double(col) * Double(printableRect.width)
        let ty = Double(printableRect.minY) + originY - Double(row) * Double(printableRect.height)
        return (tx, ty)
    }

    /// Visible document-space rectangle rendered inside `printableRect` on tile `(col, row)`.
    public func visibleDocumentRect(col: Int, row: Int) -> CGRect {
        let off = tileOffset(col: col, row: row)
        let invScale = 1.0 / max(1e-9, scale)
        return CGRect(
            x: (Double(printableRect.minX) - off.x) * invScale,
            y: (Double(printableRect.minY) - off.y) * invScale,
            width: Double(printableRect.width) * invScale,
            height: Double(printableRect.height) * invScale
        )
    }
}

/// Vector PDF exporter rendering `LayoutBox` + `Sheet` via CoreGraphics PDF context with selectable `CTLineDraw` text and clickable links.
public enum TreeSheetsVectorPDFRenderer {
    private static let pieceIndexAttributeKey: CFString = "TreeSheetsPDFPieceIndex" as CFString

    /// Computes multi-page vector PDF tiling metrics for `PrintSettings` (`upstream/src/document.h:1768-1786`),
    /// supporting per-side margins, `scaleWidthPixels` auto-tiling, and explicit `printHorizontalPages × printVerticalPages`.
    public static func computeTilingPlan(
        documentSize: CGSize,
        settings: PrintSettings?
    ) throws -> PDFPageTilingPlan {
        let docW = max(1.0, Double(documentSize.width))
        let docH = max(1.0, Double(documentSize.height))
        guard let settings else {
            return PDFPageTilingPlan(
                pageSize: CGSize(width: docW, height: docH),
                printableRect: CGRect(x: 0.0, y: 0.0, width: docW, height: docH),
                scale: 1.0,
                horizontalPages: 1,
                verticalPages: 1,
                originX: 0.0,
                originY: 0.0
            )
        }

        let rawPaper = settings.paper.sizeInPoints
        let pageW = settings.landscape ? Double(rawPaper.height) : Double(rawPaper.width)
        let pageH = settings.landscape ? Double(rawPaper.width) : Double(rawPaper.height)
        let mTop = (settings.effectiveMarginTopMM * 72.0) / 25.4
        let mBottom = (settings.effectiveMarginBottomMM * 72.0) / 25.4
        let mLeft = (settings.effectiveMarginLeftMM * 72.0) / 25.4
        let mRight = (settings.effectiveMarginRightMM * 72.0) / 25.4
        guard mTop.isFinite, mBottom.isFinite, mLeft.isFinite, mRight.isFinite,
              mTop >= 0.0, mBottom >= 0.0, mLeft >= 0.0, mRight >= 0.0,
              mLeft + mRight < pageW,
              mTop + mBottom < pageH else {
            throw TreeSheetsError.invalidDimensions("The margins must leave space on the page.")
        }

        let printableW = pageW - mLeft - mRight
        let printableH = pageH - mTop - mBottom
        let requestedH = settings.effectiveHorizontalPages
        let requestedV = settings.effectiveVerticalPages

        let scale: Double
        let hPages: Int
        let vPages: Int
        let originX: Double
        let originY: Double

        if settings.scaleWidthPixels > 0.0 {
            scale = printableW / settings.scaleWidthPixels
            let scaledW = docW * scale
            let scaledH = docH * scale
            hPages = max(requestedH, max(1, Int(ceil((scaledW - 1e-4) / printableW))))
            vPages = max(requestedV, max(1, Int(ceil((scaledH - 1e-4) / printableH))))
            originX = (hPages == 1) ? ((printableW - scaledW) * 0.5) : 0.0
            originY = (vPages == 1) ? ((printableH - scaledH) * 0.5) : 0.0
        } else {
            hPages = requestedH
            vPages = requestedV
            let totalPrintableW = printableW * Double(hPages)
            let totalPrintableH = printableH * Double(vPages)
            scale = min(totalPrintableW / docW, totalPrintableH / docH)
            originX = (totalPrintableW - scale * docW) * 0.5
            originY = (totalPrintableH - scale * docH) * 0.5
        }

        return PDFPageTilingPlan(
            pageSize: CGSize(width: pageW, height: pageH),
            printableRect: CGRect(x: mLeft, y: mTop, width: printableW, height: printableH),
            scale: scale,
            horizontalPages: hPages,
            verticalPages: vPages,
            originX: originX,
            originY: originY
        )
    }

    /// Computes first-page PDF size, scale, and document offset matching `printPage()` in `printing.ts`.
    public static func computePageMetrics(
        documentSize: CGSize,
        settings: PrintSettings?
    ) throws -> (pageSize: CGSize, scale: Double, offsetX: Double, offsetY: Double) {
        let plan = try computeTilingPlan(documentSize: documentSize, settings: settings)
        let firstOffset = plan.tileOffset(col: 0, row: 0)
        return (
            pageSize: plan.pageSize,
            scale: plan.scale,
            offsetX: firstOffset.x,
            offsetY: firstOffset.y
        )
    }

    /// Convenience entry point that performs PDF-mode `TreeSheetsLayout.layout` and renders vector PDF `Data`.
    public static func renderPDF(
        sheet: Sheet,
        options: ViewOptions = ViewOptions(),
        settings: PrintSettings? = nil,
        filter: Set<CellPath>? = nil,
        formulaResults: [CellPath: String] = [:]
    ) throws -> Data {
        var pdfOptions = options
        pdfOptions.pdf = true
        let root = TreeSheetsLayout.layout(
            sheet: sheet,
            options: pdfOptions,
            filter: filter,
            formulaResults: formulaResults
        )
        return try renderPDF(
            sheet: sheet,
            layoutRoot: root,
            options: pdfOptions,
            settings: settings,
            formulaResults: formulaResults
        )
    }

    /// Renders a precomputed `LayoutBox` + `Sheet` into single- or multi-page vector PDF `Data`.
    public static func renderPDF(
        sheet: Sheet,
        layoutRoot: LayoutBox,
        options: ViewOptions = ViewOptions(),
        settings: PrintSettings? = nil,
        formulaResults: [CellPath: String] = [:]
    ) throws -> Data {
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let plan = try computeTilingPlan(documentSize: docSize, settings: settings)
        let pageW = Double(plan.pageSize.width)
        let pageH = Double(plan.pageSize.height)

        let pdfData = CFDataCreateMutable(kCFAllocatorDefault, 0)!
        guard let consumer = CGDataConsumer(data: pdfData) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        var mediaBox = CGRect(x: 0.0, y: 0.0, width: pageW, height: pageH)
        guard let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        func cgColor(_ native: UInt32, alpha: CGFloat = 1.0) -> CGColor {
            let (r, g, b) = TreeSheetsColor.normalizedComponents(native)
            let comps: [CGFloat] = [CGFloat(r), CGFloat(g), CGFloat(b), alpha]
            return CGColor(colorSpace: srgb, components: comps) ?? CGColor(gray: 0.0, alpha: alpha)
        }

        // Decode each unique embedded image at most once across all PDF pages
        var decodedImages: [Int: CGImage] = [:]
        var registeredDestinations = Set<String>()
        func pathDestinationName(_ path: CellPath) -> String {
            "ts-cell-" + path.map(String.init).joined(separator: "-")
        }

        let crumbs = TreeSheetsLayout.breadcrumbs(for: sheet, formulaResults: formulaResults)
        let isMultiPage = plan.totalPages > 1

        for tileRow in 0..<plan.verticalPages {
            for tileCol in 0..<plan.horizontalPages {
                let tileOffset = plan.tileOffset(col: tileCol, row: tileRow)
                let tileVisibleDocRect = plan.visibleDocumentRect(col: tileCol, row: tileRow)

                func docRectToPDFPageRect(_ docRect: CGRect) -> CGRect {
                    let px = tileOffset.x + Double(docRect.minX) * plan.scale
                    let pyTop = tileOffset.y + Double(docRect.minY) * plan.scale
                    let pw = Double(docRect.width) * plan.scale
                    let ph = Double(docRect.height) * plan.scale
                    return CGRect(x: px, y: pageH - (pyTop + ph), width: pw, height: ph)
                }

                func docPointToPDFPagePoint(_ docPoint: CGPoint) -> CGPoint {
                    let px = tileOffset.x + Double(docPoint.x) * plan.scale
                    let pyTop = tileOffset.y + Double(docPoint.y) * plan.scale
                    return CGPoint(x: px, y: pageH - pyTop)
                }

                ctx.beginPDFPage(nil)

                // Register named destinations on the page containing each cell's anchor (or all on single-page)
                func registerDestinations(in box: LayoutBox) {
                    let docAnchor = CGPoint(x: box.x, y: box.y)
                    let onThisTile = !isMultiPage || tileVisibleDocRect.insetBy(dx: -1.0, dy: -1.0).contains(docAnchor)
                    if onThisTile {
                        let anchorPt = docPointToPDFPagePoint(docAnchor)
                        if !box.path.isEmpty {
                            let pathDest = pathDestinationName(box.path)
                            if registeredDestinations.insert(pathDest).inserted {
                                ctx.addDestination(pathDest as CFString, at: anchorPt)
                            }
                        }
                        if let nodeId = box.cell.nodeId, !nodeId.isEmpty {
                            for key in [nodeId, "#\(nodeId)"] where registeredDestinations.insert(key).inserted {
                                ctx.addDestination(key as CFString, at: anchorPt)
                            }
                        }
                        let displayLabel = formulaResults[box.path] ?? box.cell.text
                        for candidate in [displayLabel, box.cell.text] where !candidate.isEmpty && candidate.count <= 128 {
                            for key in [candidate, "#\(candidate)"] where registeredDestinations.insert(key).inserted {
                                ctx.addDestination(key as CFString, at: anchorPt)
                            }
                        }
                    }
                    for child in box.children {
                        registerDestinations(in: child)
                    }
                }
                registerDestinations(in: layoutRoot)

                // Flip coordinate system to top-left document space with print scale, margin clipping & tile offset
                ctx.saveGState()
                ctx.translateBy(x: 0.0, y: CGFloat(pageH))
                ctx.scaleBy(x: 1.0, y: -1.0)
                if settings != nil {
                    ctx.clip(to: plan.printableRect)
                }
                ctx.translateBy(x: CGFloat(tileOffset.x), y: CGFloat(tileOffset.y))
                ctx.scaleBy(x: CGFloat(plan.scale), y: CGFloat(plan.scale))

                // Document backdrop
                ctx.setFillColor(cgColor(layoutRoot.parentBg))
                ctx.fill(CGRect(origin: .zero, size: docSize))

                // Breadcrumbs
                for (idx, crumb) in crumbs.enumerated() {
                    let piece = LayoutPiece(text: crumb, style: 0, color: 0x888888)
                    let ctLine = TreeSheetsLayout.makePieceCTLine(
                        piece: piece,
                        fontSize: 12.0,
                        options: options,
                        foregroundColor: cgColor(0x888888)
                    )
                    let cx = 6.0 + Double(idx) * 12.0
                    let cy = 14.0 + Double(idx) * 14.0
                    drawCTLineUpright(ctLine, atX: cx, baselineY: cy, in: ctx)
                }

                struct PendingLinkAnnotation {
                    let fromPath: CellPath
                    let docRect: CGRect
                    let target: String
                    let internalLink: Bool
                }
                var linkAnnotations: [PendingLinkAnnotation] = []

                func drawBox(_ box: LayoutBox, parentGap: Double, isRoot: Bool) {
                    let c = box.cell
                    let hasHeader = !c.text.isEmpty || c.image >= 0 || !box.lines.isEmpty

                    // 1. Cell background
                    if c.draw == 0 && box.bg != box.parentBg {
                        ctx.setFillColor(cgColor(box.bg))
                        ctx.fill(CGRect(x: box.x - 1.0, y: box.y - 1.0, width: box.w + 2.0, height: box.h + 2.0))
                    } else if c.draw != 0 && !box.tiny && (hasHeader || c.grid != nil) {
                        if c.draw == 1 {
                            let r = CGRect(
                                x: box.x - parentGap,
                                y: box.y - parentGap,
                                width: box.minW + 2.0 * parentGap,
                                height: box.minH + 2.0 * parentGap
                            )
                            fillRoundedRect(r, radius: options.roundness, color: cgColor(box.bg), in: ctx)
                        } else if hasHeader {
                            let r = CGRect(
                                x: box.x + 1.0 - parentGap,
                                y: box.y + 1.0 - parentGap + box.vshift,
                                width: box.tw + 2.0 * parentGap + 2.0,
                                height: box.th + 2.0 * parentGap + 2.0
                            )
                            fillRoundedRect(r, radius: options.roundness, color: cgColor(box.bg), in: ctx)
                        }
                    }

                    // 2. Folded grid badge or embedded CGImage photo
                    if let img = box.image, let imgFrame = TreeSheetsLayout.imageOrBadgeFrame(in: box) {
                        if img.imageIndex == TreeSheetsLayout.foldedGridImageIndex {
                            drawFoldBadge(in: imgFrame, cgColor: cgColor, ctx: ctx)
                        } else if img.imageIndex >= 0 && img.imageIndex < sheet.images.count {
                            let cgImg: CGImage?
                            if let existing = decodedImages[img.imageIndex] {
                                cgImg = existing
                            } else {
                                let decoded = TreeSheetsImageTextureCache.decodeOrientedCGImage(from: sheet.images[img.imageIndex])
                                if let decoded {
                                    decodedImages[img.imageIndex] = decoded
                                }
                                cgImg = decoded
                            }
                            if let cgImg {
                                ctx.saveGState()
                                if box.filtered {
                                    ctx.setAlpha(0.35)
                                }
                                ctx.translateBy(x: imgFrame.minX, y: imgFrame.maxY)
                                ctx.scaleBy(x: 1.0, y: -1.0)
                                ctx.interpolationQuality = .high
                                ctx.draw(cgImg, in: CGRect(x: 0.0, y: 0.0, width: imgFrame.width, height: imgFrame.height))
                                ctx.restoreGState()
                            }
                        }
                    }

                    // 3. Vector CoreText lines (100% selectable & searchable in PDF)
                    for (lineIdx, line) in box.lines.enumerated() {
                        let ty = box.vshift + Double(lineIdx) * box.lineH
                        if box.tiny {
                            if line.width > 0 {
                                ctx.setStrokeColor(cgColor(TreeSheetsLayout.tinyLineColor(for: box, in: sheet, searchColor: options.searchColor)))
                                ctx.setLineWidth(1.0)
                                let y = CGFloat(box.y + ty + 0.5)
                                for span in TreeSheetsLayout.tinyLineWordSpans(for: line, fast: options.fast) {
                                    ctx.move(to: CGPoint(x: CGFloat(box.x + span.start), y: y))
                                    ctx.addLine(to: CGPoint(x: CGFloat(box.x + span.end), y: y))
                                }
                                ctx.strokePath()
                            }
                        } else if !line.pieces.isEmpty {
                            let textX = box.x + TreeSheetsLayout.textOffset(in: box, line: line)
                            let baselineY = box.y + ty + 2.0 + box.ascent

                            let mutableAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
                            for (pIdx, piece) in line.pieces.enumerated() where !piece.text.isEmpty {
                                let resolvedColor: UInt32 = box.found ? options.searchColor : (box.filtered ? 0xc0c0c0 : piece.color)
                                let font = TreeSheetsLayout.ctFont(options: options, fontSize: box.fontSize, style: piece.style)
                                let attrs: [CFString: Any] = [
                                    kCTFontAttributeName: font,
                                    kCTForegroundColorAttributeName: cgColor(resolvedColor),
                                    Self.pieceIndexAttributeKey: pIdx as NSNumber
                                ]
                                let seg = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
                                let len = CFAttributedStringGetLength(mutableAttr)
                                CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: len, length: 0), seg)
                            }

                            if CFAttributedStringGetLength(mutableAttr) > 0 {
                                let ctLine = CTLineCreateWithAttributedString(mutableAttr)
                                drawCTLineUpright(ctLine, atX: textX, baselineY: baselineY, in: ctx)

                                let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
                                for run in runs {
                                    let count = CTRunGetGlyphCount(run)
                                    guard count > 0 else { continue }
                                    let attrs = CTRunGetAttributes(run) as NSDictionary
                                    let pIdx = (attrs[Self.pieceIndexAttributeKey as String] as? NSNumber)?.intValue ?? 0
                                    let piece = (pIdx >= 0 && pIdx < line.pieces.count) ? line.pieces[pIdx] : line.pieces[0]
                                    var firstPos = CGPoint.zero
                                    CTRunGetPositions(run, CFRange(location: 0, length: 1), &firstPos)
                                    let runW = Double(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
                                    guard runW > 0.25 else { continue }
                                    let runX = textX + Double(firstPos.x)
                                    let resolvedColor: UInt32 = box.found ? options.searchColor : (box.filtered ? 0xc0c0c0 : piece.color)
                                    let flags = TextStyleFlags(rawValue: piece.style)
                                    let thick = max(1.0, box.fontSize * 0.08)

                                    if flags.contains(.underline) {
                                        ctx.setFillColor(cgColor(resolvedColor))
                                        ctx.fill(
                                            CGRect(
                                                x: runX,
                                                y: baselineY + max(1.0, box.fontSize * 0.11),
                                                width: runW,
                                                height: thick
                                            )
                                        )
                                    }
                                    if flags.contains(.strikethrough) {
                                        ctx.setFillColor(cgColor(resolvedColor))
                                        ctx.fill(
                                            CGRect(
                                                x: runX,
                                                y: baselineY - box.ascent * 0.34,
                                                width: runW,
                                                height: thick
                                            )
                                        )
                                    }
                                    if let linkTarget = piece.link, !linkTarget.isEmpty {
                                        let linkDocRect = CGRect(
                                            x: runX,
                                            y: box.y + ty + 2.0,
                                            width: runW,
                                            height: max(1.0, box.lineH)
                                        )
                                        linkAnnotations.append(
                                            PendingLinkAnnotation(
                                                fromPath: box.path,
                                                docRect: linkDocRect,
                                                target: linkTarget,
                                                internalLink: piece.internalLink
                                            )
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // 4. Checkbox vector overlay
                    if !box.tiny,
                       let firstLine = box.lines.first,
                       let firstScalar = c.text.unicodeScalars.first,
                       (firstScalar.value == 0x2610 || firstScalar.value == 0x2611) {
                        let glyphW = TreeSheetsLayout.checkGlyphWidth(in: box, options: options)
                        let size = max(5.0, floor((box.lineH * 3.0) / 5.0))
                        let x = box.x + TreeSheetsLayout.textOffset(in: box, line: firstLine)
                        let y = box.y + box.vshift + 2.0
                        let left = x + max(0.0, floor((glyphW - size) / 2.0))
                        let top = y + floor((box.lineH - size) / 2.0)
                        let color = TreeSheetsLayout.resolvedCheckboxColor(for: box, searchColor: options.searchColor)
                        let checked = (firstScalar.value == 0x2611)

                        ctx.setFillColor(cgColor(box.bg))
                        ctx.fill(CGRect(x: x, y: y, width: glyphW, height: box.lineH + 1.0))

                        let circleRect = CGRect(x: left, y: top, width: size, height: size)
                        ctx.setFillColor(cgColor(checked ? color : box.bg))
                        ctx.fillEllipse(in: circleRect)
                        ctx.setStrokeColor(cgColor(color))
                        ctx.setLineWidth(CGFloat(max(1.0, size / 9.0)))
                        ctx.strokeEllipse(in: circleRect)

                        if checked {
                            let (r, g, b) = TreeSheetsColor.components(color)
                            let lum = Double(r) * 0.2126 + Double(g) * 0.7152 + Double(b) * 0.0722
                            ctx.setStrokeColor(cgColor(lum > 127.0 ? 0x000000 : 0xffffff))
                            ctx.setLineWidth(CGFloat(max(1.0, size / 6.0)))
                            ctx.setLineCap(.round)
                            ctx.setLineJoin(.round)
                            ctx.move(to: CGPoint(x: left + size * 0.30, y: top + size * 0.50))
                            ctx.addLine(to: CGPoint(x: left + size * 0.45, y: top + size * 0.65))
                            ctx.addLine(to: CGPoint(x: left + size * 0.70, y: top + size * 0.35))
                            ctx.strokePath()
                        }
                    }

                    // 5. Child sub-grid & grid lines
                    if !box.children.isEmpty {
                        for child in box.children {
                            drawBox(child, parentGap: box.gap, isRoot: false)
                        }
                        drawGridLines(for: box, options: options, cgColor: cgColor, ctx: ctx)
                    }

                    // 6. Note corner triangle
                    if !c.note.isEmpty && !box.tiny && !isRoot {
                        ctx.setFillColor(cgColor(c.color))
                        ctx.beginPath()
                        ctx.move(to: CGPoint(x: box.x + box.w - 6.0, y: box.y - 1.0))
                        ctx.addLine(to: CGPoint(x: box.x + box.w + 1.0, y: box.y - 1.0))
                        ctx.addLine(to: CGPoint(x: box.x + box.w + 1.0, y: box.y + 6.0))
                        ctx.closePath()
                        ctx.fillPath()
                    }
                }

                drawBox(layoutRoot, parentGap: 0.0, isRoot: true)
                ctx.restoreGState()

                // Emit clickable PDF link annotations in unflipped mediaBox page space (clipped to this tile)
                for link in linkAnnotations {
                    let clippedDocRect = isMultiPage ? link.docRect.intersection(tileVisibleDocRect) : link.docRect
                    guard !clippedDocRect.isNull, clippedDocRect.width > 0.25, clippedDocRect.height > 0.25 else {
                        continue
                    }
                    let pdfRect = docRectToPDFPageRect(clippedDocRect)
                    if link.internalLink {
                        var resolvedDest: String? = nil
                        if let matched = TreeSheetsHTML.linkedCell(
                            in: sheet.root,
                            from: link.fromPath,
                            label: link.target,
                            evaluated: formulaResults
                        ) {
                            // `upstream/src/document.h:2039`: only link targets currently inside the exported view.
                            let candidateDest = pathDestinationName(matched.path)
                            if registeredDestinations.contains(candidateDest) {
                                resolvedDest = candidateDest
                            }
                        }
                        if resolvedDest == nil {
                            if registeredDestinations.contains(link.target) {
                                resolvedDest = link.target
                            } else if registeredDestinations.contains("#\(link.target)") {
                                resolvedDest = "#\(link.target)"
                            }
                        }
                        if let resolvedDest {
                            ctx.setDestination(resolvedDest as CFString, for: pdfRect)
                        }
                    } else {
                        let sanitized = TreeSheetsHTML.linkURL(link.target)
                        if !sanitized.isEmpty, let url = URL(string: sanitized) {
                            ctx.setURL(url as CFURL, for: pdfRect)
                        }
                    }
                }

                ctx.endPDFPage()
            }
        }

        ctx.closePDF()
        return pdfData as Data
    }

    // MARK: - CoreGraphics Vector Helpers

    private static func drawCTLineUpright(
        _ ctLine: CTLine,
        atX x: Double,
        baselineY: Double,
        in ctx: CGContext
    ) {
        ctx.saveGState()
        ctx.translateBy(x: CGFloat(x), y: CGFloat(baselineY))
        ctx.scaleBy(x: 1.0, y: -1.0)
        ctx.textMatrix = .identity
        ctx.textPosition = .zero
        CTLineDraw(ctLine, ctx)
        ctx.restoreGState()
    }

    private static func fillRoundedRect(
        _ rect: CGRect,
        radius: Double,
        color: CGColor,
        in ctx: CGContext
    ) {
        let clampedR = CGFloat(max(0.0, min(radius, Double(min(rect.width, rect.height)) * 0.5)))
        let path = CGPath(roundedRect: rect, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
    }

    private static func strokeRoundedRect(
        _ rect: CGRect,
        radius: Double,
        lineWidth: Double,
        color: CGColor,
        in ctx: CGContext
    ) {
        let clampedR = CGFloat(max(0.0, min(radius, Double(min(rect.width, rect.height)) * 0.5)))
        let path = CGPath(roundedRect: rect, cornerWidth: clampedR, cornerHeight: clampedR, transform: nil)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(CGFloat(lineWidth))
        ctx.addPath(path)
        ctx.strokePath()
    }

    private static func drawFoldBadge(
        in rect: CGRect,
        cgColor: (UInt32, CGFloat) -> CGColor,
        ctx: CGContext
    ) {
        let u = Double(min(rect.width, rect.height)) / 16.0
        let ox = Double(rect.minX)
        let oy = Double(rect.minY)
        fillRoundedRect(
            CGRect(x: ox + 1.0 * u, y: oy + 4.0 * u, width: 14.0 * u, height: 8.0 * u),
            radius: 0.8 * u,
            color: cgColor(0x2e2e2e, 1.0),
            in: ctx
        )
        fillRoundedRect(
            CGRect(x: ox + 4.0 * u, y: oy + 1.0 * u, width: 8.0 * u, height: 14.0 * u),
            radius: 0.8 * u,
            color: cgColor(0x2e2e2e, 1.0),
            in: ctx
        )
        ctx.setFillColor(cgColor(0xffffff, 1.0))
        ctx.fill(CGRect(x: ox + 2.0 * u, y: oy + 5.0 * u, width: 12.0 * u, height: 6.0 * u))
        ctx.fill(CGRect(x: ox + 5.0 * u, y: oy + 2.0 * u, width: 6.0 * u, height: 12.0 * u))
        ctx.setFillColor(cgColor(0x505050, 1.0))
        ctx.fill(CGRect(x: ox + 3.0 * u, y: oy + 6.0 * u, width: 10.0 * u, height: 4.0 * u))
        ctx.fill(CGRect(x: ox + 6.0 * u, y: oy + 3.0 * u, width: 4.0 * u, height: 10.0 * u))
    }

    private static func drawGridLines(
        for b: LayoutBox,
        options: ViewOptions,
        cgColor: (UInt32, CGFloat) -> CGColor,
        ctx: CGContext
    ) {
        guard let g = b.cell.grid, !b.children.isEmpty else { return }
        let first = b.children[0]
        let last = b.children[b.children.count - 1]
        let right = last.x + last.w
        let bottom = last.y + last.h
        let m = b.gridMargin
        let hasBorder = (b.spacing != 0.0)

        if b.cell.draw != 0 && !b.children.allSatisfy(\.tiny) {
            guard b.cell.draw == 2 && (!b.cell.text.isEmpty || b.cell.image >= 0) && !b.tiny else {
                return
            }
            let sx = b.x + (b.cell.vertical ? 10.0 : b.tw + 6.0)
            let sy = b.y + b.vshift + (b.cell.vertical ? b.th + 4.0 : floor(b.th / 2.0) + 2.0)
            ctx.saveGState()
            ctx.setStrokeColor(cgColor(0x808080, 1.0))
            ctx.setLineWidth(1.0)
            for (idx, child) in b.children.enumerated() where idx % g.cols == 0 && !child.tiny {
                guard child.cell.grid != nil || !child.cell.text.isEmpty || child.cell.image >= 0 else {
                    continue
                }
                let dx = child.x
                let dy = child.y + child.vshift + floor(child.th / 2.0) + 2.0
                let r = min(8.0, abs(dy - sy), max(0.0, dx - sx))
                let signY = (dy >= sy) ? 1.0 : -1.0
                ctx.beginPath()
                ctx.move(to: CGPoint(x: sx, y: sy))
                ctx.addLine(to: CGPoint(x: sx, y: dy - signY * r))
                ctx.addQuadCurve(to: CGPoint(x: sx + r, y: dy), control: CGPoint(x: sx, y: dy))
                ctx.addLine(to: CGPoint(x: dx, y: dy))
                ctx.strokePath()
            }
            ctx.restoreGState()
            return
        }

        let s = hasBorder ? 1 : 0
        let innerColorNative: UInt32 = options.innerBorder
            ? g.border
            : (!options.fast && hasBorder ? 0xe5b7b0 : 0xf2dcd8)

        ctx.saveGState()
        ctx.setLineWidth(1.0)
        func traceInnerGridLines() {
            ctx.beginPath()
            if s <= g.cols - s {
                let y1 = CGFloat(first.y - m - Double(s))
                let y2 = CGFloat(bottom + m + Double(s))
                for col in s...(g.cols - s) {
                    let at = CGFloat((col == g.cols ? right : b.children[col].x - 1.0) + 0.5)
                    ctx.move(to: CGPoint(x: at, y: y1))
                    ctx.addLine(to: CGPoint(x: at, y: y2))
                }
            }
            if s <= g.rows - s {
                let x1 = CGFloat(first.x - m - Double(s))
                let x2 = CGFloat(right + m + Double(s))
                for row in s...(g.rows - s) {
                    let at = CGFloat((row == g.rows ? bottom : b.children[row * g.cols].y - 1.0) + 0.5)
                    ctx.move(to: CGPoint(x: x1, y: at))
                    ctx.addLine(to: CGPoint(x: x2, y: at))
                }
            }
        }
        // `upstream/src/grid.h:312-316`: solid white underlay beneath dashed inner grid lines on colored parent cells.
        if !options.fast && hasBorder && b.cell.background != 0xffffff {
            ctx.setStrokeColor(cgColor(0xffffff, 1.0))
            traceInnerGridLines()
            ctx.strokePath()
        }
        ctx.setStrokeColor(cgColor(innerColorNative, 1.0))
        if !options.fast && hasBorder {
            ctx.setLineDash(phase: 0.0, lengths: [1.0, 3.0])
        }
        traceInnerGridLines()
        ctx.strokePath()
        ctx.restoreGState()

        let thickness = max(0.0, b.spacing - 1.0)
        if thickness > 0.0 {
            let half = thickness * 0.5
            let gx = first.x - m - 1.0
            let gy = first.y - m - 1.0
            let borderRect = CGRect(
                x: gx + 1.0 - half,
                y: gy + 1.0 - half,
                width: right - gx + m + thickness - 1.0,
                height: bottom - gy + m + thickness - 1.0
            )
            strokeRoundedRect(
                borderRect,
                radius: options.roundness + half,
                lineWidth: thickness,
                color: cgColor(g.border, 1.0),
                in: ctx
            )
        }
    }
}
