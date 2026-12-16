import Foundation
import CoreGraphics
import CoreText

/// Eight interactive resize handles around a selected cell's embedded picture (`PictureResizer.tsx`).
public enum PictureResizeHandle: String, CaseIterable, Hashable, Codable, Sendable {
    case topLeft
    case top
    case topRight
    case right
    case bottomRight
    case bottom
    case bottomLeft
    case left

    /// Directional normal `(dx, dy)` in `-1...1` matching `PictureResizer.tsx`.
    public var axis: (dx: Int, dy: Int) {
        switch self {
        case .topLeft:     return (-1, -1)
        case .top:         return (0, -1)
        case .topRight:    return (1, -1)
        case .right:       return (1, 0)
        case .bottomRight: return (1, 1)
        case .bottom:      return (0, 1)
        case .bottomLeft:  return (-1, 1)
        case .left:        return (-1, 0)
        }
    }

    /// Fixed opposite anchor `(0...1, 0...1)` that stays stationary while dragging this handle.
    public var fixedAnchor: (fx: Double, fy: Double) {
        let (dx, dy) = axis
        return (Double(1 - dx) * 0.5, Double(1 - dy) * 0.5)
    }

    /// Center point of this handle on `rect` in document space.
    public func position(in rect: CGRect) -> CGPoint {
        switch self {
        case .topLeft:     return CGPoint(x: rect.minX, y: rect.minY)
        case .top:         return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight:    return CGPoint(x: rect.maxX, y: rect.minY)
        case .right:       return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom:      return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft:  return CGPoint(x: rect.minX, y: rect.maxY)
        case .left:        return CGPoint(x: rect.minX, y: rect.midY)
        }
    }
}

// MARK: - Thread-Safe CoreText Metrics & Soft-Wrap Cache

private final class CoreTextLayoutCache: @unchecked Sendable {
    struct FontKey: Hashable {
        let family: String
        let size64: Int
        let bold: Bool
        let italic: Bool
    }

    struct FontEntry {
        let font: CTFont
        let attributes: CFDictionary
    }

    struct PieceExtentKey: Hashable {
        let fontKey: FontKey
        let text: String
    }

    struct MetricKey: Hashable {
        let family: String
        let bold: Bool
        let italic: Bool
    }

    struct NormalizedFontMetrics {
        let ascentRatio: Double
        let heightRatio: Double
    }

    struct FallbackLineKey: Hashable {
        let family: String
        let bold: Bool
        let italic: Bool
        let text: String
    }

    struct SoftWrapPieceKey: Hashable {
        let text: String
        let styleMask: UInt32
    }

    struct SoftWrapKey: Hashable {
        let width64: Int
        let size64: Int
        let font: String
        let fixedFont: String
        let pieces: [SoftWrapPieceKey]
    }

    struct WrappedSpan: Sendable {
        let text: String
        let start: Int
    }

    private let lock = NSLock()
    private var fonts: [FontKey: FontEntry] = [:]
    private var pieceExtents: [PieceExtentKey: Double] = [:]
    private var refMetrics: [MetricKey: NormalizedFontMetrics] = [:]
    private var fallbackRatios: [FallbackLineKey: Double] = [:]
    private var softWraps: [SoftWrapKey: [WrappedSpan]] = [:]

    @inline(__always)
    static func makeFontKey(family: String, size: Double, bold: Bool, italic: Bool) -> FontKey {
        let clampedSize = max(1.0, size)
        return FontKey(
            family: family,
            size64: Int((clampedSize * 64.0).rounded()),
            bold: bold,
            italic: italic
        )
    }

    func fontEntry(for key: FontKey) -> FontEntry {
        lock.lock()
        if let cached = fonts[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = Self.makeFont(family: key.family, size: CGFloat(key.size64) / 64.0, bold: key.bold, italic: key.italic)
        let attrs = Self.makeFontOnlyDictionary(font: resolved)
        let entry = FontEntry(font: resolved, attributes: attrs)

        lock.lock()
        if fonts.count >= 2048 {
            fonts.removeAll(keepingCapacity: true)
        }
        fonts[key] = entry
        lock.unlock()
        return entry
    }

    func font(family: String, size: Double, bold: Bool, italic: Bool) -> CTFont {
        fontEntry(for: Self.makeFontKey(family: family, size: size, bold: bold, italic: italic)).font
    }

    func measureExtent(text: String, fontKey: FontKey) -> Double {
        guard !text.isEmpty else { return 0.0 }
        let extentKey = PieceExtentKey(fontKey: fontKey, text: text)
        lock.lock()
        if let cached = pieceExtents[extentKey] {
            lock.unlock()
            return cached
        }
        let cachedFontEntry = fonts[fontKey]
        lock.unlock()

        let entry = cachedFontEntry ?? fontEntry(for: fontKey)
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, entry.attributes)!
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        let width = Double(CTLineGetTypographicBounds(ctLine, nil, nil, nil))

        if text.utf8.count <= 192 {
            lock.lock()
            if pieceExtents.count >= 32768 {
                pieceExtents.removeAll(keepingCapacity: true)
            }
            pieceExtents[extentKey] = width
            lock.unlock()
        }
        return width
    }

    private static func makeFontOnlyDictionary(font: CTFont) -> CFDictionary {
        var keyPtr: UnsafeRawPointer? = UnsafeRawPointer(Unmanaged.passUnretained(kCTFontAttributeName).toOpaque())
        var valPtr: UnsafeRawPointer? = UnsafeRawPointer(Unmanaged.passUnretained(font).toOpaque())
        var keyCallbacks = kCFTypeDictionaryKeyCallBacks
        var valCallbacks = kCFTypeDictionaryValueCallBacks
        return CFDictionaryCreate(
            kCFAllocatorDefault,
            &keyPtr,
            &valPtr,
            1,
            &keyCallbacks,
            &valCallbacks
        )!
    }

    func normalizedMetrics(family: String, bold: Bool, italic: Bool) -> NormalizedFontMetrics {
        let key = MetricKey(family: family, bold: bold, italic: italic)
        lock.lock()
        if let cached = refMetrics[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let refSize: CGFloat = 4096.0
        let refFont = Self.makeFont(family: family, size: refSize, bold: bold, italic: italic)
        let ascent = Double(CTFontGetAscent(refFont))
        let descent = Double(CTFontGetDescent(refFont))
        let leading = max(0.0, Double(CTFontGetLeading(refFont)))
        let computed = NormalizedFontMetrics(
            ascentRatio: ascent / Double(refSize),
            heightRatio: (ascent + descent + leading) / Double(refSize)
        )

        lock.lock()
        if refMetrics.count >= 512 {
            refMetrics.removeAll(keepingCapacity: true)
        }
        refMetrics[key] = computed
        lock.unlock()
        return computed
    }

    func fallbackHeightRatio(family: String, bold: Bool, italic: Bool, text: String) -> Double {
        let key = FallbackLineKey(family: family, bold: bold, italic: italic, text: text)
        lock.lock()
        if let cached = fallbackRatios[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let probeSize: CGFloat = 1024.0
        let probeFont = Self.makeFont(family: family, size: probeSize, bold: bold, italic: italic)
        let attrs: [CFString: Any] = [kCTFontAttributeName: probeFont]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let ctLine = CTLineCreateWithAttributedString(attrStr)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
        let total = Double(ascent + descent + max(0, leading))
        let ratio = total / Double(probeSize)

        lock.lock()
        if fallbackRatios.count >= 2048 {
            fallbackRatios.removeAll(keepingCapacity: true)
        }
        fallbackRatios[key] = ratio
        lock.unlock()
        return ratio
    }

    func cachedSoftWrap(for key: SoftWrapKey) -> [WrappedSpan]? {
        lock.lock()
        defer { lock.unlock() }
        return softWraps[key]
    }

    func storeSoftWrap(_ spans: [WrappedSpan], for key: SoftWrapKey) {
        lock.lock()
        if softWraps.count >= 512 {
            softWraps.removeAll(keepingCapacity: true)
        }
        softWraps[key] = spans
        lock.unlock()
    }

    private static func makeFont(family: String, size: CGFloat, bold: Bool, italic: Bool) -> CTFont {
        let base = CTFontCreateWithName(family as CFString, size, nil)
        guard bold || italic else { return base }

        var traits: CTFontSymbolicTraits = []
        if bold { traits.insert(.traitBold) }
        if italic { traits.insert(.traitItalic) }

        if let exact = CTFontCreateCopyWithSymbolicTraits(base, size, nil, traits, traits) {
            return exact
        }

        var working = base
        if bold, let boldOnly = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .traitBold, .traitBold) {
            working = boldOnly
        }
        if italic {
            let existingTraits = CTFontGetSymbolicTraits(working)
            if !existingTraits.contains(.traitItalic) {
                var slant = CGAffineTransform(
                    a: 1.0,
                    b: 0.0,
                    c: CGFloat(tan(12.0 * Double.pi / 180.0)),
                    d: 1.0,
                    tx: 0.0,
                    ty: 0.0
                )
                working = CTFontCreateCopyWithAttributes(working, size, &slant, nil)
            }
        }
        return working
    }
}

// MARK: - TreeSheetsLayout Engine

public enum TreeSheetsLayout {
    /// Sentinel `LayoutImageInfo.imageIndex` indicating a folded-grid badge (`fold.svg`) rather than `Sheet.images[i]`.
    public static let foldedGridImageIndex: Int = -1

    private static let cache = CoreTextLayoutCache()

    // MARK: - Main Layout Entry Point

    public static func layout(
        sheet: Sheet,
        options: ViewOptions = ViewOptions(),
        filter: Set<CellPath>? = nil,
        formulaResults: [CellPath: String] = [:]
    ) -> LayoutBox {
        let viewPath: CellPath = (sheet.cell(at: sheet.view) != nil) ? sheet.view : []
        let rootCell = sheet.cell(at: viewPath) ?? sheet.root
        let bias = Int(sheet.viewSizeBias())
        let hasFilter = (filter != nil)
        let hasFormulaResults = !formulaResults.isEmpty
        let hasSearch = !options.search.isEmpty
        let hasTags = !sheet.tags.isEmpty
        var tagLookup: [String: (background: UInt32, foreground: UInt32)] = [:]
        if hasTags {
            tagLookup.reserveCapacity(sheet.tags.count)
            for entry in sheet.tags where tagLookup[entry.name] == nil {
                tagLookup[entry.name] = (entry.background, entry.foreground)
            }
        }

        struct LocalMetricKey: Hashable {
            let sizeBits: UInt64
            let styleMask: UInt32
        }
        struct LocalPieceExtentKey: Hashable {
            let size64AndStyle: Int
            let text: String
        }
        var localMetrics: [LocalMetricKey: (ascent: Double, height: Double)] = [:]
        localMetrics.reserveCapacity(16)
        var localExtents: [LocalPieceExtentKey: Double] = [:]

        @inline(__always)
        func fastFontMetrics(size: Double, style: UInt32) -> (ascent: Double, height: Double) {
            let key = LocalMetricKey(sizeBits: size.bitPattern, styleMask: style & 7)
            if let hit = localMetrics[key] {
                return hit
            }
            let computed = fontMetrics(options: options, size: size, style: style)
            localMetrics[key] = computed
            return computed
        }

        @inline(__always)
        func fastPieceExtent(text: String, fontSize: Double, style: UInt32) -> Double {
            guard !text.isEmpty else { return 0.0 }
            let size64 = Int((max(1.0, fontSize) * 64.0).rounded())
            let localKey = LocalPieceExtentKey(size64AndStyle: (size64 << 3) | Int(style & 7), text: text)
            if let hit = localExtents[localKey] {
                return hit
            }
            let flags = TextStyleFlags(rawValue: style)
            let family = flags.contains(.fixed) ? options.fixedFont : options.font
            let fontKey = CoreTextLayoutCache.FontKey(
                family: family,
                size64: size64,
                bold: flags.contains(.bold),
                italic: flags.contains(.italic)
            )
            let w = cache.measureExtent(text: text, fontKey: fontKey)
            if localExtents.count < 16384 && text.utf8.count <= 192 {
                localExtents[localKey] = w
            }
            return w
        }

        func measure(
            cell c: Cell,
            path: CellPath,
            depth: Int,
            width: Int,
            forceTiny: Bool,
            parentBg: UInt32,
            textWidth: Double? = nil
        ) -> LayoutBox {
            let rawPt = options.baseSize - (options.shrink ? Double(depth) : 0.0) - Double(c.size) + Double(bias)
            let pt = max(options.baseSize - 8.0, min(options.baseSize + 32.0, rawPt))
            let fontSize = pt // macOS factor == 1.0
            let filtered = hasFilter && !(filter!.contains(path))
            var tiny = forceTiny || (pt == options.baseSize - 8.0) || (filtered && c.grid == nil)

            let text = hasFormulaResults ? (formulaResults[path] ?? c.text) : c.text
            // R078: Evaluated formula result does NOT inherit partial runs/links meant for `=...` source formula.
            var title = c
            if text != c.text {
                title.runs = []
                title.links = []
            }

            let found = hasSearch
                ? TreeSheetsSearch.matches(
                    text: text,
                    term: options.search,
                    caseSensitive: options.caseSensitive
                )
                : false
            let tag = (hasTags && !text.isEmpty) ? tagLookup[text] : nil
            var bg: UInt32
            if let tagBg = tag?.background {
                bg = tagBg
            } else {
                switch c.type {
                case 1: bg = options.operationColor  // CT_CODE (`upstream/src/cell.h:168`)
                case 2: bg = options.varAssignColor  // CT_VARD (`upstream/src/cell.h:164`)
                case 3: bg = options.viewColor       // CT_VIEWH (`upstream/src/cell.h:166-167`)
                case 4: bg = options.varReadColor    // CT_VARU (`upstream/src/cell.h:165`)
                case 5: bg = options.viewColor       // CT_VIEWV (`upstream/src/cell.h:166-167`)
                default: bg = c.background
                }
            }
            if hasSearch && options.darken && !found {
                bg = TreeSheetsColor.dimmed(bg, factor: 0.8)
            }
            let hasHeader = !text.isEmpty || c.image >= 0
            if c.draw != 0 && bg == parentBg && (hasHeader || c.grid != nil) && !tiny {
                bg = TreeSheetsColor.dimmed(bg, factor: 0.85)
            }

            let fm = fastFontMetrics(size: fontSize, style: c.style)
            var ascent = fm.ascent
            var descent = fm.height - fm.ascent
            for r in title.runs {
                let m = fastFontMetrics(size: fontSize, style: r.style)
                ascent = max(ascent, m.ascent)
                descent = max(descent, m.height - m.ascent)
            }
            let charH = ceil(ascent + descent)
            let lineH = tiny ? 1.0 : charH

            var textHeight = 0.0
            var lastLineHeight = lineH

            let wrapped: [CoreTextLayoutCache.WrappedSpan]
            if text.isEmpty {
                wrapped = []
            } else if let pixelLimit = textWidth {
                wrapped = wrapToWidth(cell: title, text: text, options: options, fontSize: fontSize, width: pixelLimit)
            } else {
                wrapped = wrapLines(text: text, limit: width)
            }

            let baseTextColor = tag?.foreground ?? c.color
            let isPlainText = title.runs.isEmpty && title.links.isEmpty
            var lines: [LayoutLine] = []
            lines.reserveCapacity(wrapped.count)
            for span in wrapped {
                let pieces: [LayoutPiece]
                var measuredWidth = 0.0
                if isPlainText {
                    pieces = [LayoutPiece(text: span.text, style: title.style, color: baseTextColor)]
                    if !tiny {
                        let extent = fastPieceExtent(text: span.text, fontSize: fontSize, style: title.style)
                        measuredWidth = options.pdf ? extent.rounded() : ceil(extent)
                    }
                } else {
                    pieces = linePieces(
                        cell: title,
                        text: span.text,
                        start: span.start,
                        defaultColor: baseTextColor,
                        linkColor: options.linkColor
                    )
                    if !tiny {
                        for p in pieces {
                            let extent = fastPieceExtent(text: p.text, fontSize: fontSize, style: p.style)
                            measuredWidth += options.pdf ? extent.rounded() : ceil(extent)
                        }
                    }
                }
                if options.pdf || tiny || !isPlainText {
                    lastLineHeight = lineH
                } else {
                    lastLineHeight = plainLineHeight(
                        options: options,
                        size: fontSize,
                        style: c.style,
                        text: span.text,
                        base: charH
                    )
                }
                textHeight += lastLineHeight
                let finalLineWidth = tiny ? Double(span.text.unicodeScalars.count) : measuredWidth
                lines.append(LayoutLine(pieces: pieces, start: span.start, text: span.text, width: finalLineWidth))
            }

            // R080: When zoomed into a folded cell (path == viewPath), show its photo and unfold its grid.
            var imageInfo: LayoutImageInfo? = nil
            if !tiny, let g = c.grid, g.folded, path != viewPath {
                let side = ((16.0 * pt) / max(1.0, options.baseSize)).rounded()
                imageInfo = LayoutImageInfo(imageIndex: foldedGridImageIndex, width: side, height: side)
            } else if !tiny, c.image >= 0, c.image < sheet.images.count {
                let pic = sheet.images[c.image]
                let (pxW, pxH) = TreeSheetsPictures.pixels(pic)
                let scale = TreeSheetsPictures.pictureViewScale(pic, pathDepth: path.count, viewDepth: viewPath.count)
                if scale > 0 {
                    let displayW = Double(pxW) / scale
                    let displayH = Double(pxH) / scale
                    if displayW >= 1.0 && displayH >= 1.0 {
                        imageInfo = LayoutImageInfo(imageIndex: c.image, width: displayW, height: displayH)
                    }
                }
            }

            let maxLineW = lines.reduce(0.0) { max($0, $1.width) }
            var tw: Double
            if !text.isEmpty {
                tw = (tiny ? 0.0 : 4.0) + maxLineW
            } else if imageInfo != nil {
                tw = 0.0
            } else {
                tw = lineH
            }
            if let img = imageInfo {
                tw += Double(Int(img.width)) + 2.0
            }
            let th = max(textHeight, imageInfo != nil ? Double(Int(imageInfo!.height)) + 2.0 : lineH)

            var w = tw
            var h = th
            var gridStart = 0.0
            var gridEnd = 0.0
            var spacing = 0.0
            var gridMargin = 0.0
            var gap = 0.0
            var children: [LayoutBox] = []

            if let g = c.grid, (!g.folded || path == viewPath) {
                var colSizes = Array(repeating: 0.0, count: g.cols)
                var rowSizes = Array(repeating: 0.0, count: g.rows)
                var photoWidths = Array(repeating: 0.0, count: g.cols)
                let childTiny = forceTiny || (hasHeader && tiny)
                let childBg = (c.draw == 2) ? parentBg : bg

                children.reserveCapacity(g.cells.count)
                for i in 0..<g.cells.count {
                    let col = i % g.cols
                    let colWidth = col < g.widths.count ? g.widths[col] : 80
                    let child = measure(
                        cell: g.cells[i],
                        path: path + [i],
                        depth: depth + 1,
                        width: colWidth,
                        forceTiny: childTiny,
                        parentBg: childBg,
                        textWidth: nil
                    )
                    children.append(child)
                    colSizes[col] = max(colSizes[col], child.w)
                    if let childImg = child.image,
                       childImg.imageIndex >= 0,
                       child.cell.image >= 0,
                       !(child.cell.grid?.folded ?? false) {
                        photoWidths[col] = max(photoWidths[col], childImg.width)
                    }
                }

                // Once a photo widens a column, multi-line captions in that column reflow into the wider space.
                for i in 0..<children.count {
                    let col = i % g.cols
                    let row = i / g.cols
                    var child = children[i]
                    if c.draw == 0
                        && !child.tiny
                        && child.children.isEmpty
                        && child.lines.count > 1
                        && photoWidths[col] > child.tw {
                        let imageRoom = child.image != nil ? Double(Int(child.image!.width)) + 2.0 : 0.0
                        let available = colSizes[col] - 8.0 - imageRoom
                        if available > 0 {
                            let colWidth = col < g.widths.count ? g.widths[col] : 80
                            child = measure(
                                cell: child.cell,
                                path: child.path,
                                depth: depth + 1,
                                width: colWidth,
                                forceTiny: childTiny,
                                parentBg: childBg,
                                textWidth: available
                            )
                            children[i] = child
                        }
                    }
                    rowSizes[row] = max(rowSizes[row], child.h)
                }

                let small = children.allSatisfy(\.tiny)
                if !hasHeader {
                    tiny = small
                }
                spacing = (small || c.draw != 0) ? 0.0 : Double(g.spacing)
                gridMargin = (small || c.draw != 0) ? 0.0 : 1.0
                gap = (small || c.draw == 0) ? 0.0 : 2.0
                gridStart = !hasHeader
                    ? 0.0
                    : (c.vertical ? lastLineHeight : tw + (c.draw == 2 && !tiny ? 18.0 : 0.0))
                let startY = (hasHeader && c.vertical)
                    ? th + (c.draw == 2 && !tiny ? 4.0 : 0.0)
                    : 0.0
                let base = spacing + gridMargin + 1.0 + gap + (tiny ? 0.0 : 2.0)

                func computeOffsets(_ sizes: [Double], start: Double) -> [Double] {
                    var pos = base + start
                    var result: [Double] = []
                    result.reserveCapacity(sizes.count)
                    for size in sizes {
                        result.append(pos)
                        pos += size + 1.0 + 2.0 * gap
                    }
                    return result
                }

                let xs = computeOffsets(colSizes, start: gridStart)
                let ys = computeOffsets(rowSizes, start: startY)
                for i in 0..<children.count {
                    let col = i % g.cols
                    let row = i / g.cols
                    children[i].x = xs[col]
                    children[i].y = ys[row]
                    children[i].w = colSizes[col]
                    children[i].h = rowSizes[row]
                }

                func computeExtent(_ sizes: [Double], start: Double) -> Double {
                    sizes.reduce(start + 1.0 + 2.0 * (spacing + gridMargin)) { total, n in
                        total + n + 1.0 + 2.0 * gap
                    }
                }

                gridEnd = computeExtent(colSizes, start: gridStart)
                w = max(gridEnd, (hasHeader && c.vertical) ? tw : 0.0)
                h = max(computeExtent(rowSizes, start: startY), (hasHeader && !c.vertical) ? th : 0.0)
            }

            let pad = tiny ? 0.0 : 4.0
            let resolvedAlign: UInt8 = c.align != 0 ? c.align : (isRTL(text) ? 3 : 1)
            for i in 0..<children.count {
                alignBox(&children[i])
            }

            return LayoutBox(
                cell: c,
                path: path,
                x: 0.0,
                y: 0.0,
                w: w + pad,
                h: h + pad,
                minW: w + pad,
                minH: h + pad,
                tw: tw,
                th: th,
                ascent: ascent,
                lineH: lineH,
                charH: charH,
                fontSize: fontSize,
                tiny: tiny,
                vshift: c.vertical ? 0.0 : floor((h - th) / 2.0),
                image: imageInfo,
                lines: lines,
                align: resolvedAlign,
                alignRoom: 0.0,
                textWidth: textWidth,
                gridStart: gridStart,
                gridEnd: gridEnd,
                gridMargin: gridMargin,
                spacing: spacing,
                gap: gap,
                children: children,
                bg: bg,
                parentBg: parentBg,
                found: found,
                filtered: filtered
            )
        }

        let rootColWidth: Int
        if !viewPath.isEmpty,
           let parentGrid = sheet.cell(at: Array(viewPath.dropLast()))?.grid,
           parentGrid.cols > 0,
           let lastIdx = viewPath.last {
            let col = lastIdx % parentGrid.cols
            rootColWidth = col < parentGrid.widths.count ? parentGrid.widths[col] : 80
        } else {
            rootColWidth = 80
        }

        var rootBox = measure(
            cell: rootCell,
            path: viewPath,
            depth: 0,
            width: rootColWidth,
            forceTiny: false,
            parentBg: sheet.root.background
        )
        alignBox(&rootBox)

        let crumbs = breadcrumbs(for: sheet, formulaResults: formulaResults)
        let gutter = 6.0 + ceil(options.baseSize * 1.3) * Double(crumbs.count)
        bakeAbsoluteCoordinates(&rootBox, originX: gutter, originY: gutter)
        return rootBox
    }

    private static func alignBox(_ b: inout LayoutBox) {
        let c = b.cell
        let room = (c.draw == 1) ? 0.0 : (b.h - b.minH)
        let vert: UInt8 = c.valign != 0 ? c.valign : ((c.draw == 2 && c.grid == nil) ? 2 : 1)
        let dy: Double
        if vert == 3 {
            dy = room
        } else if vert == 2 {
            dy = floor(room / 2.0)
        } else {
            dy = 0.0
        }
        b.vshift += dy

        let width = (c.draw == 0 ? b.w : b.minW) - (b.tiny ? 0.0 : 4.0)
        let from = (c.vertical && c.draw == 0) ? 0.0 : b.gridStart
        let spare = width - from - (b.gridEnd - b.gridStart)
        let left: Double
        if b.align == 3 {
            left = from + spare
        } else if b.align == 2 {
            left = from + floor(spare / 2.0)
        } else {
            left = b.gridStart
        }
        let dx = max(left, from) - b.gridStart
        for i in 0..<b.children.count {
            b.children[i].x += dx
            b.children[i].y += dy
        }
        if c.draw != 0 {
            b.alignRoom = b.tw
        } else if !b.children.isEmpty && !c.vertical {
            b.alignRoom = b.tw + max(0.0, spare)
        } else {
            b.alignRoom = width
        }
    }

    private static func bakeAbsoluteCoordinates(_ box: inout LayoutBox, originX: Double, originY: Double) {
        box.x += originX
        box.y += originY
        let bx = box.x
        let by = box.y
        for i in 0..<box.children.count {
            bakeAbsoluteCoordinates(&box.children[i], originX: bx, originY: by)
        }
    }

    // MARK: - Document & Box Geometry Helpers

    /// Total document page size matching `layout.ts` (`width: box.w + gutter + 6, height: box.h + gutter + 6`).
    public static func documentSize(for root: LayoutBox) -> CGSize {
        CGSize(width: root.x + root.w + 6.0, height: root.y + root.h + 6.0)
    }

    /// Non-empty ancestor cell titles when `sheet.view` is zoomed into a nested sub-grid.
    public static func breadcrumbs(for sheet: Sheet, formulaResults: [CellPath: String] = [:]) -> [String] {
        guard !sheet.view.isEmpty, sheet.cell(at: sheet.view) != nil else { return [] }
        var crumbs: [String] = []
        for i in 0..<sheet.view.count {
            let ancestorPath = Array(sheet.view.prefix(i))
            guard let ancestor = sheet.cell(at: ancestorPath) else { continue }
            let label = formulaResults[ancestorPath] ?? ancestor.text
            if !label.isEmpty {
                crumbs.append(label)
            }
        }
        return crumbs
    }

    /// Document-space frame of any image or folded-grid badge inside `box` (`imageRect` in `layout.ts`).
    public static func imageOrBadgeFrame(in box: LayoutBox) -> CGRect? {
        guard !box.tiny, let img = box.image else { return nil }
        let ix = box.x + 3.0
        let iy = box.y + box.vshift + Double(Int((box.th - Double(Int(img.height))) / 2.0)) + 2.0
        return CGRect(x: ix, y: iy, width: img.width, height: img.height)
    }

    /// Document-space frame of an embedded photo inside `box` (excludes folded-grid badges).
    public static func pictureFrame(in box: LayoutBox) -> CGRect? {
        guard !box.tiny, let img = box.image, img.imageIndex >= 0 else { return nil }
        return imageOrBadgeFrame(in: box)
    }

    /// Local X offset from `box.x` to the start of `line` (`textOffset` in `layout.ts`).
    public static func textOffset(in box: LayoutBox, line: LayoutLine) -> Double {
        let imgRoom = box.image != nil ? Double(Int(box.image!.width)) + 2.0 : 0.0
        let room = max(0.0, box.alignRoom - imgRoom - 4.0 - line.width)
        let alignShift: Double
        if box.align == 2 {
            alignShift = floor(room / 2.0)
        } else if box.align == 3 {
            alignShift = room
        } else {
            alignShift = 0.0
        }
        return 4.0 + imgRoom + alignShift
    }

    /// First-character glyph width used for TreeSheets circular checkboxes (`checkWidth` in `layout.ts`).
    public static func checkGlyphWidth(in box: LayoutBox, options: ViewOptions) -> Double {
        guard let firstScalar = box.cell.text.unicodeScalars.first else { return 0.0 }
        let style = box.lines.first?.pieces.first?.style ?? box.cell.style
        let extent = measurePieceExtent(
            text: String(firstScalar),
            fontSize: box.fontSize,
            style: style,
            options: options
        )
        return ceil(extent)
    }

    /// RTL paragraph direction detector (`R074`: `/^[^\p{L}]*[\p{Script=Arabic}\p{Script=Hebrew}]/u`).
    public static func isRTL(_ text: String) -> Bool {
        // Every Hebrew/Arabic scalar is >= U+0590 (UTF-8 lead byte >= 0xD6).
        guard !text.isEmpty, text.utf8.contains(where: { $0 >= 0xD6 }) else {
            return false
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            let isHebrewOrArabic =
                (v >= 0x0590 && v <= 0x05FF) ||
                (v >= 0x0600 && v <= 0x06FF) ||
                (v >= 0x0750 && v <= 0x077F) ||
                (v >= 0x08A0 && v <= 0x08FF) ||
                (v >= 0xFB1D && v <= 0xFDFF) ||
                (v >= 0xFE70 && v <= 0xFEFF) ||
                (v >= 0x1EE00 && v <= 0x1EEFF)
            if isHebrewOrArabic {
                return true
            }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
                return false
            default:
                continue
            }
        }
        return false
    }

    // MARK: - Hit-Testing & Geometry Queries

    /// Fast O(depth) lookup of the `LayoutBox` for `path` inside `root`.
    public static func box(for path: CellPath, in root: LayoutBox) -> LayoutBox? {
        if path == root.path { return root }
        guard path.count > root.path.count else { return nil }
        for i in 0..<root.path.count where path[i] != root.path[i] {
            return nil
        }
        var current = root
        for depth in root.path.count..<path.count {
            let childIdx = path[depth]
            if childIdx >= 0 && childIdx < current.children.count && current.children[childIdx].path.last == childIdx {
                current = current.children[childIdx]
            } else if let found = current.children.first(where: { $0.path.count == depth + 1 && $0.path[depth] == childIdx }) {
                current = found
            } else {
                return nil
            }
        }
        return current.path == path ? current : nil
    }

    /// Returns the deepest laid-out cell box whose document-space `frame` contains `point`.
    public static func hitTestCell(in root: LayoutBox, at point: CGPoint) -> LayoutBox? {
        guard root.frame.contains(point) else { return nil }
        if let g = root.cell.grid,
           g.cols >= 1,
           g.rows >= 1,
           root.children.count == g.cols * g.rows,
           root.children.count >= 16 {
            let px = Double(point.x)
            let py = Double(point.y)
            // Binary-search column with x <= px < x + w
            var loCol = 0
            var hiCol = g.cols - 1
            var matchedCol: Int? = nil
            while loCol <= hiCol {
                let mid = (loCol + hiCol) >> 1
                let cBox = root.children[mid]
                if px < cBox.x {
                    hiCol = mid - 1
                } else if px >= cBox.x + cBox.w {
                    loCol = mid + 1
                } else {
                    matchedCol = mid
                    break
                }
            }
            if let col = matchedCol {
                var loRow = 0
                var hiRow = g.rows - 1
                var matchedRow: Int? = nil
                while loRow <= hiRow {
                    let mid = (loRow + hiRow) >> 1
                    let rBox = root.children[mid * g.cols + col]
                    if py < rBox.y {
                        hiRow = mid - 1
                    } else if py >= rBox.y + rBox.h {
                        loRow = mid + 1
                    } else {
                        matchedRow = mid
                        break
                    }
                }
                if let row = matchedRow {
                    let child = root.children[row * g.cols + col]
                    if let hit = hitTestCell(in: child, at: point) {
                        return hit
                    }
                    return child
                }
            }
            return root
        }
        for child in root.children where child.frame.contains(point) {
            if let hit = hitTestCell(in: child, at: point) {
                return hit
            }
            return child
        }
        return root
    }

    /// Detects thin row/column insertion selections (`w == 0` or `h == 0`) within `tolerance` points of cell edges.
    public static func hitTestThinSelection(
        in root: LayoutBox,
        sheet: Sheet,
        at point: CGPoint,
        tolerance: Double = 2.0
    ) -> GridSelection? {
        guard let g = root.cell.grid, !root.children.isEmpty else { return nil }
        let tol = max(0.5, tolerance)
        let outer = tol + 1.5
        let px = Double(point.x)
        let py = Double(point.y)

        for i in 0..<root.children.count {
            let k = root.children[i]
            let bx = px - k.x
            let by = py - k.y
            if bx < -outer || by < -outer || bx >= k.w + outer || by >= k.h + outer {
                continue
            }
            let col = i % g.cols
            let row = i / g.cols
            if bx >= 0.0 && bx < k.w && by >= -outer && by < tol {
                return GridSelection(grid: root.path, x: col, y: row, w: 1, h: 0)
            }
            if bx >= 0.0 && bx < k.w && by >= k.h - tol && by < k.h + outer {
                return GridSelection(grid: root.path, x: col, y: row + 1, w: 1, h: 0)
            }
            if by >= 0.0 && by < k.h && bx >= -outer && bx < tol {
                return GridSelection(grid: root.path, x: col, y: row, w: 0, h: 1)
            }
            if by >= 0.0 && by < k.h && bx >= k.w - tol && bx < k.w + outer {
                return GridSelection(grid: root.path, x: col + 1, y: row, w: 0, h: 1)
            }
            if bx >= 0.0 && by >= 0.0 && bx < k.w && by < k.h {
                if let nested = hitTestThinSelection(in: k, sheet: sheet, at: point, tolerance: tolerance) {
                    return nested
                }
            }
        }
        return nil
    }

    /// Combined cell + thin-selection hit test matching `hit()` in `Drawing.tsx`.
    public static func hitTestSelection(
        in root: LayoutBox,
        sheet: Sheet,
        at point: CGPoint,
        thinEnabled: Bool = true,
        tolerance: Double = 2.0
    ) -> GridSelection? {
        if thinEnabled, let thin = hitTestThinSelection(in: root, sheet: sheet, at: point, tolerance: tolerance) {
            return thin
        }
        guard let hitBox = hitTestCell(in: root, at: point), hitBox.path != root.path else { return nil }
        return sheet.selectionFor(path: hitBox.path)
    }

    /// Hit-tests vertical column dividers for interactive column width dragging (`g.widths[col]`).
    public static func hitTestColumnDivider(
        in root: LayoutBox,
        sheet: Sheet,
        at point: CGPoint,
        tolerance: Double = 4.0
    ) -> (gridPath: CellPath, col: Int, currentWidth: Int)? {
        // Prefer deepest nested grid first when cursor is inside a child cell.
        for child in root.children where !child.children.isEmpty {
            if child.frame.insetBy(dx: -CGFloat(tolerance), dy: -CGFloat(tolerance)).contains(point),
               let nested = hitTestColumnDivider(in: child, sheet: sheet, at: point, tolerance: tolerance) {
                return nested
            }
        }
        guard let g = root.cell.grid, !root.children.isEmpty, g.cols >= 1 else { return nil }
        let first = root.children[0]
        let last = root.children[root.children.count - 1]
        let top = first.y - root.gridMargin - 1.0
        let bottom = last.y + last.h + root.gridMargin + 1.0
        let px = Double(point.x)
        let py = Double(point.y)
        guard py >= top - tolerance && py <= bottom + tolerance else { return nil }

        var bestCol: Int? = nil
        var bestDist = tolerance + 0.0001
        for col in 0..<g.cols {
            guard col < root.children.count else { break }
            let colBox = root.children[col]
            let dividerX: Double
            if col + 1 < g.cols && col + 1 < root.children.count {
                let nextColBox = root.children[col + 1]
                dividerX = (colBox.x + colBox.w + nextColBox.x) * 0.5
            } else {
                dividerX = colBox.x + colBox.w + 0.5
            }
            let dist = abs(px - dividerX)
            if dist <= tolerance && dist < bestDist {
                bestDist = dist
                bestCol = col
            }
        }

        guard let col = bestCol else { return nil }
        let liveGrid = sheet.cell(at: root.path)?.grid ?? g
        let currentWidth = col < liveGrid.widths.count ? liveGrid.widths[col] : 80
        return (gridPath: root.path, col: col, currentWidth: currentWidth)
    }

    /// Hit-tests hyperlinks (`LayoutPiece.link`) inside `box` (or any descendant of `box`) at document-space `point`.
    public static func hitTestLink(
        in box: LayoutBox,
        at point: CGPoint,
        options: ViewOptions = ViewOptions()
    ) -> (target: String, internalLink: Bool)? {
        if !box.tiny && !box.lines.isEmpty {
            let px = Double(point.x)
            let py = Double(point.y)
            for (row, line) in box.lines.enumerated() {
                guard line.pieces.contains(where: { $0.link != nil }) else { continue }
                let lineTop = box.y + box.vshift + 2.0 + Double(row) * box.lineH
                let lineBottom = lineTop + box.lineH
                guard py >= lineTop - 1.0 && py <= lineBottom + 1.0 else { continue }

                let lineOriginX = box.x + textOffset(in: box, line: line)
                let built = buildIndexedCTLine(for: line, fontSize: box.fontSize, options: options)
                var pieceScalarStart = 0
                for piece in line.pieces {
                    let pieceScalarLen = piece.text.unicodeScalars.count
                    defer { pieceScalarStart += pieceScalarLen }
                    guard let target = piece.link, pieceScalarLen > 0 else { continue }
                    let u16Start = built.utf16Offsets[min(built.utf16Offsets.count - 1, pieceScalarStart)]
                    let u16End = built.utf16Offsets[min(built.utf16Offsets.count - 1, pieceScalarStart + pieceScalarLen)]
                    let x0 = lineOriginX + Double(CTLineGetOffsetForStringIndex(built.ctLine, u16Start, nil))
                    let x1 = lineOriginX + Double(CTLineGetOffsetForStringIndex(built.ctLine, u16End, nil))
                    let minX = min(x0, x1) - 1.0
                    let maxX = max(x0, x1) + 1.0
                    if px >= minX && px <= maxX {
                        return (target: target, internalLink: piece.internalLink)
                    }
                }
            }
        }
        for child in box.children where child.frame.contains(point) {
            if let hit = hitTestLink(in: child, at: point, options: options) {
                return hit
            }
        }
        return nil
    }

    /// Hit-tests the 8 resize handles for a single picture rectangle at document-space `point`
    /// without recursing into child cells.
    /// Matches `PictureResizer.tsx` & `style.css:206-224` (`--hit: min(12px, 25%)` interior 3x3 border grid)
    /// plus optional `outerTolerance` on the 6×6 visible handle squares.
    public static func hitTestPictureHandle(
        inPictureRect rect: CGRect,
        at point: CGPoint,
        zoom: Double = 1.0,
        outerTolerance: Double = 2.0
    ) -> PictureResizeHandle? {
        guard rect.width >= 1.0, rect.height >= 1.0 else { return nil }
        let safeZoom = max(0.1, zoom)
        let pad = max(0.0, outerTolerance / safeZoom)

        // First check the exact `TreeSheets TS` interior 3x3 `--hit: min(12px, 25%)` grid inside `rect`.
        if rect.contains(point) {
            let hitW = min(12.0 / safeZoom, Double(rect.width) * 0.25)
            let hitH = min(12.0 / safeZoom, Double(rect.height) * 0.25)
            let localX = Double(point.x - rect.minX)
            let localY = Double(point.y - rect.minY)
            let col: Int
            if localX <= hitW {
                col = -1
            } else if localX >= Double(rect.width) - hitW {
                col = 1
            } else {
                col = 0
            }
            let row: Int
            if localY <= hitH {
                row = -1
            } else if localY >= Double(rect.height) - hitH {
                row = 1
            } else {
                row = 0
            }
            switch (col, row) {
            case (-1, -1): return .topLeft
            case (0, -1): return .top
            case (1, -1): return .topRight
            case (1, 0): return .right
            case (1, 1): return .bottomRight
            case (0, 1): return .bottom
            case (-1, 1): return .bottomLeft
            case (-1, 0): return .left
            default: return nil // Center of picture: plain click, not a resize handle!
            }
        }

        // Allow grabbing the visible 6×6 handle squares protruding slightly (`<= pad`) on the perimeter.
        guard pad > 0.0, rect.insetBy(dx: -CGFloat(pad), dy: -CGFloat(pad)).contains(point) else {
            return nil
        }
        let orderedHandles: [PictureResizeHandle] = [
            .topLeft, .topRight, .bottomRight, .bottomLeft,
            .top, .right, .bottom, .left
        ]
        let visualHalf = min(3.0, pad) + 1.0
        var bestHandle: PictureResizeHandle? = nil
        var bestDist = visualHalf + 0.0001
        for handle in orderedHandles {
            let hp = handle.position(in: rect)
            let dist = hypot(Double(point.x - hp.x), Double(point.y - hp.y))
            if dist <= visualHalf && dist < bestDist {
                bestDist = dist
                bestHandle = handle
            }
        }
        return bestHandle
    }

    /// Hit-tests the 8 resize handles around `box`'s picture frame at document-space `point`.
    public static func hitTestPictureHandle(
        in box: LayoutBox,
        at point: CGPoint,
        handleRadius: Double = 6.0
    ) -> PictureResizeHandle? {
        if let rect = pictureFrame(in: box) {
            let r = max(1.0, handleRadius)
            // Prioritize corners slightly if image is small so corner handles remain easily selectable.
            let orderedHandles: [PictureResizeHandle] = [
                .topLeft, .topRight, .bottomRight, .bottomLeft,
                .top, .right, .bottom, .left
            ]
            var bestHandle: PictureResizeHandle? = nil
            var bestDist = r + 0.0001
            for handle in orderedHandles {
                let hp = handle.position(in: rect)
                let dist = hypot(Double(point.x - hp.x), Double(point.y - hp.y))
                if dist <= r && dist < bestDist {
                    bestDist = dist
                    bestHandle = handle
                }
            }
            if let bestHandle { return bestHandle }
        }
        for child in box.children {
            if child.frame.insetBy(dx: -CGFloat(handleRadius + 2), dy: -CGFloat(handleRadius + 2)).contains(point),
               let nested = hitTestPictureHandle(in: child, at: point, handleRadius: handleRadius) {
                return nested
            }
        }
        return nil
    }

    /// Document-space bounding rectangle of `selection` (`w == 0` or `h == 0` yields zero width/height thin rect), matching `selectionRect` in `Drawing.tsx`.
    public static func selectionRect(
        for selection: GridSelection,
        in root: LayoutBox,
        sheet: Sheet
    ) -> CGRect? {
        if selection.w == 1 && selection.h == 1 {
            guard let g = sheet.cell(at: selection.grid)?.grid,
                  selection.x >= 0, selection.x < g.cols,
                  selection.y >= 0, selection.y < g.rows else {
                return nil
            }
            let onePath = selection.grid + [selection.y * g.cols + selection.x]
            guard let one = box(for: onePath, in: root) else { return nil }
            let gap: Double
            if onePath == root.path || onePath.isEmpty {
                gap = 0.0
            } else {
                gap = box(for: Array(onePath.dropLast()), in: root)?.gap ?? 0.0
            }
            return CGRect(
                x: one.x - gap,
                y: one.y - gap,
                width: one.w + 2.0 * gap,
                height: one.h + 2.0 * gap
            )
        }

        guard let parent = box(for: selection.grid, in: root),
              let g = parent.cell.grid,
              !parent.children.isEmpty else {
            return nil
        }

        let clampedY = max(0, min(selection.y, g.rows - 1))
        let clampedX = max(0, min(selection.x, g.cols - 1))
        let firstIdx = clampedY * g.cols + clampedX
        guard firstIdx >= 0 && firstIdx < parent.children.count else { return nil }
        let first = parent.children[firstIdx]

        if selection.w == 0 {
            let x = first.x + (selection.x == g.cols ? first.w : 0.0)
            return CGRect(x: x, y: first.y, width: 0.0, height: first.h)
        }
        if selection.h == 0 {
            let y = first.y + (selection.y == g.rows ? first.h : 0.0)
            return CGRect(x: first.x, y: y, width: first.w, height: 0.0)
        }

        let endY = selection.y + selection.h - 1
        let endX = selection.x + selection.w - 1
        guard selection.x >= 0, selection.y >= 0, endX < g.cols, endY < g.rows else { return nil }
        let brIdx = endY * g.cols + endX
        guard brIdx >= 0 && brIdx < parent.children.count else { return nil }
        let br = parent.children[brIdx]
        return CGRect(
            x: first.x - parent.gap,
            y: first.y - parent.gap,
            width: br.x + br.w - first.x + 2.0 * parent.gap,
            height: br.y + br.h - first.y + 2.0 * parent.gap
        )
    }

    // MARK: - CoreText Caret & Inline Selection Queries

    /// Maps document-space `point` inside `box` to the nearest Unicode scalar index (`0...cell.text.unicodeScalars.count`).
    public static func characterScalarIndex(
        in box: LayoutBox,
        at point: CGPoint,
        options: ViewOptions = ViewOptions()
    ) -> Int {
        guard !box.lines.isEmpty else { return 0 }
        let totalScalars = box.cell.text.unicodeScalars.count
        let lineH = max(1.0, box.lineH)
        let relY = Double(point.y) - (box.y + box.vshift + 2.0)
        let row = max(0, min(box.lines.count - 1, Int(floor(relY / lineH))))
        let line = box.lines[row]
        if line.text.isEmpty {
            return min(totalScalars, line.start)
        }

        let lineOriginX = box.x + textOffset(in: box, line: line)
        let localX = Double(point.x) - lineOriginX
        let built = buildIndexedCTLine(for: line, fontSize: box.fontSize, options: options)
        let rawUTF16 = CTLineGetStringIndexForPosition(
            built.ctLine,
            CGPoint(x: localX, y: box.ascent * 0.5)
        )
        if rawUTF16 == kCFNotFound {
            return min(totalScalars, line.start)
        }
        let clampedU16 = max(0, min(built.scalarAtUTF16.count - 1, rawUTF16))
        let localScalar = built.scalarAtUTF16[clampedU16]
        return min(totalScalars, line.start + localScalar)
    }

    /// Document-space caret beam rectangle for `scalarIndex` inside `box`.
    public static func caretRect(
        in box: LayoutBox,
        scalarIndex: Int,
        options: ViewOptions = ViewOptions()
    ) -> CGRect {
        let height = max(1.0, box.lineH)
        let caretWidth = 1.5
        if box.lines.isEmpty {
            let emptyLine = LayoutLine(pieces: [], start: 0, text: "", width: 0.0)
            let cx = box.x + textOffset(in: box, line: emptyLine)
            let cy = box.y + box.vshift + 2.0
            return CGRect(x: cx, y: cy, width: caretWidth, height: height)
        }

        let maxLineScalar = box.lines.last.map { $0.start + $0.text.unicodeScalars.count } ?? 0
        let totalScalars = max(box.cell.text.unicodeScalars.count, maxLineScalar)
        let clamped = max(0, min(totalScalars, scalarIndex))

        var chosenRow = 0
        for (idx, line) in box.lines.enumerated() where line.start <= clamped {
            chosenRow = idx
        }
        let line = box.lines[chosenRow]
        let lineScalarLen = line.text.unicodeScalars.count
        let localScalar = max(0, min(lineScalarLen, clamped - line.start))
        let built = buildIndexedCTLine(for: line, fontSize: box.fontSize, options: options)
        let u16 = built.utf16Offsets[min(built.utf16Offsets.count - 1, localScalar)]
        let xOffset = Double(CTLineGetOffsetForStringIndex(built.ctLine, u16, nil))
        let cx = box.x + textOffset(in: box, line: line) + xOffset
        let cy = box.y + box.vshift + 2.0 + Double(chosenRow) * box.lineH
        return CGRect(x: cx, y: cy, width: caretWidth, height: height)
    }

    /// Document-space per-line highlight rectangles for Unicode scalar selection `[scalarStart, scalarEnd)`.
    public static func selectionHighlightRects(
        in box: LayoutBox,
        scalarStart: Int,
        scalarEnd: Int,
        options: ViewOptions = ViewOptions()
    ) -> [CGRect] {
        let lo = max(0, min(scalarStart, scalarEnd))
        let hi = max(lo, max(scalarStart, scalarEnd))
        guard hi > lo, !box.lines.isEmpty else { return [] }

        let totalScalars = max(
            box.cell.text.unicodeScalars.count,
            box.lines.last.map { $0.start + $0.text.unicodeScalars.count } ?? 0
        )
        var rects: [CGRect] = []
        for (row, line) in box.lines.enumerated() {
            let lineStart = line.start
            let lineVisibleLen = line.text.unicodeScalars.count
            let nextStart = (row + 1 < box.lines.count)
                ? box.lines[row + 1].start
                : max(lineStart + lineVisibleLen, totalScalars)
            let segStart = max(lo, lineStart)
            let segEnd = min(hi, nextStart)
            guard segEnd > segStart else { continue }

            let localStart = max(0, min(lineVisibleLen, segStart - lineStart))
            let localEnd = max(localStart, min(lineVisibleLen, segEnd - lineStart))
            let built = buildIndexedCTLine(for: line, fontSize: box.fontSize, options: options)
            let u16Start = built.utf16Offsets[min(built.utf16Offsets.count - 1, localStart)]
            let u16End = built.utf16Offsets[min(built.utf16Offsets.count - 1, localEnd)]
            let x1 = Double(CTLineGetOffsetForStringIndex(built.ctLine, u16Start, nil))
            var x2 = Double(CTLineGetOffsetForStringIndex(built.ctLine, u16End, nil))
            if segEnd > lineStart + lineVisibleLen && abs(x2 - x1) < 1.0 {
                x2 = x1 + 4.0
            }
            let minX = min(x1, x2)
            let width = max(2.0, abs(x2 - x1))
            let originX = box.x + textOffset(in: box, line: line)
            let originY = box.y + box.vshift + 2.0 + Double(row) * box.lineH
            rects.append(CGRect(x: originX + minX, y: originY, width: width, height: max(1.0, box.lineH)))
        }
        return rects
    }

    // MARK: - Public CoreText Helpers Shared with Metal & VectorPDF Renderers

    public static func ctFont(options: ViewOptions, fontSize: Double, style: UInt32) -> CTFont {
        let flags = TextStyleFlags(rawValue: style)
        let family = flags.contains(.fixed) ? options.fixedFont : options.font
        return cache.font(
            family: family,
            size: fontSize,
            bold: flags.contains(.bold),
            italic: flags.contains(.italic)
        )
    }

    public static func ctFontAndAttributes(
        options: ViewOptions,
        fontSize: Double,
        style: UInt32
    ) -> (font: CTFont, attributes: CFDictionary) {
        let flags = TextStyleFlags(rawValue: style)
        let family = flags.contains(.fixed) ? options.fixedFont : options.font
        let key = CoreTextLayoutCache.makeFontKey(
            family: family,
            size: fontSize,
            bold: flags.contains(.bold),
            italic: flags.contains(.italic)
        )
        let entry = cache.fontEntry(for: key)
        return (entry.font, entry.attributes)
    }

    public static func measurePieceExtent(
        text: String,
        fontSize: Double,
        style: UInt32,
        options: ViewOptions
    ) -> Double {
        guard !text.isEmpty else { return 0.0 }
        let flags = TextStyleFlags(rawValue: style)
        let family = flags.contains(.fixed) ? options.fixedFont : options.font
        let key = CoreTextLayoutCache.makeFontKey(
            family: family,
            size: fontSize,
            bold: flags.contains(.bold),
            italic: flags.contains(.italic)
        )
        return cache.measureExtent(text: text, fontKey: key)
    }

    public static func makePieceCTLine(
        piece: LayoutPiece,
        fontSize: Double,
        options: ViewOptions,
        foregroundColor: CGColor? = nil
    ) -> CTLine {
        let font = ctFont(options: options, fontSize: fontSize, style: piece.style)
        var attrs: [CFString: Any] = [kCTFontAttributeName: font]
        if let fg = foregroundColor {
            attrs[kCTForegroundColorAttributeName] = fg
        }
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
        return CTLineCreateWithAttributedString(attrStr)
    }

    // MARK: - Internal Metrics, Piece Slicing & Line Wrapping

    private static func fontMetrics(
        options: ViewOptions,
        size: Double,
        style: UInt32
    ) -> (ascent: Double, height: Double) {
        let flags = TextStyleFlags(rawValue: style)
        let family = flags.contains(.fixed) ? options.fixedFont : options.font
        let norm = cache.normalizedMetrics(
            family: family,
            bold: flags.contains(.bold),
            italic: flags.contains(.italic)
        )
        if options.pdf {
            return (
                ascent: (norm.ascentRatio * size).rounded(),
                height: (norm.heightRatio * size).rounded()
            )
        }
        return (
            ascent: norm.ascentRatio * size,
            height: ceil(norm.heightRatio * size)
        )
    }

    private static func plainLineHeight(
        options: ViewOptions,
        size: Double,
        style: UInt32,
        text: String,
        base: Double
    ) -> Double {
        // Unicode scalar > U+02FF <=> at least one UTF-8 byte >= 0xCC (U+0300 == 0xCC 0x80).
        guard text.utf8.contains(where: { $0 >= 0xCC }) else {
            return base
        }
        let flags = TextStyleFlags(rawValue: style)
        let family = flags.contains(.fixed) ? options.fixedFont : options.font
        let ratio = cache.fallbackHeightRatio(
            family: family,
            bold: flags.contains(.bold),
            italic: flags.contains(.italic),
            text: text
        )
        return max(base, ceil(ratio * size))
    }

    private static func linePieces(
        cell: Cell,
        text: String,
        start: Int,
        defaultColor: UInt32,
        linkColor: UInt32 = TreeSheetsConstants.defaultLinkColor
    ) -> [LayoutPiece] {
        if cell.runs.isEmpty && cell.links.isEmpty {
            return [LayoutPiece(text: text, style: cell.style, color: defaultColor)]
        }
        let scalars = Array(text.unicodeScalars)
        let stop = start + scalars.count
        var cuts = Set<Int>([start, stop])
        for r in cell.runs {
            if r.start > start && r.start < stop { cuts.insert(r.start) }
            let end = r.start + r.length
            if end > start && end < stop { cuts.insert(end) }
        }
        for l in cell.links {
            if l.start > start && l.start < stop { cuts.insert(l.start) }
            let end = l.start + l.length
            if end > start && end < stop { cuts.insert(end) }
        }
        let positions = cuts.sorted()
        guard positions.count >= 2 else {
            return [LayoutPiece(text: text, style: cell.style, color: defaultColor)]
        }

        var pieces: [LayoutPiece] = []
        pieces.reserveCapacity(positions.count - 1)
        for i in 0..<(positions.count - 1) {
            let p = positions[i]
            let nextP = positions[i + 1]
            let run = cell.runs.first(where: { $0.start <= p && $0.start + $0.length > p })
            let link = cell.links.first(where: { $0.start <= p && $0.start + $0.length > p })
            let slice = String(String.UnicodeScalarView(scalars[(p - start)..<(nextP - start)]))
            let pieceStyle = (run?.style ?? cell.style) | (link != nil ? TextStyleFlags.underline.rawValue : 0)
            let pieceColor = run?.color ?? (link != nil ? linkColor : defaultColor)
            pieces.append(
                LayoutPiece(
                    text: slice,
                    style: pieceStyle,
                    color: pieceColor,
                    link: link?.target,
                    internalLink: link?.internalLink ?? false
                )
            )
        }
        return pieces
    }

    private struct IndexedCTLine {
        let ctLine: CTLine
        let utf16Offsets: [Int]
        let scalarAtUTF16: [Int]
    }

    private static func buildIndexedCTLine(
        for line: LayoutLine,
        fontSize: Double,
        options: ViewOptions
    ) -> IndexedCTLine {
        let mutableAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        if line.pieces.isEmpty {
            let font = ctFont(options: options, fontSize: fontSize, style: 0)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font]
            let part = CFAttributedStringCreate(kCFAllocatorDefault, line.text as CFString, attrs as CFDictionary)!
            CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: 0, length: 0), part)
        } else {
            for piece in line.pieces where !piece.text.isEmpty {
                let font = ctFont(options: options, fontSize: fontSize, style: piece.style)
                let attrs: [CFString: Any] = [kCTFontAttributeName: font]
                let part = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
                let len = CFAttributedStringGetLength(mutableAttr)
                CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: len, length: 0), part)
            }
        }
        let ctLine = CTLineCreateWithAttributedString(mutableAttr)
        let fullText = line.pieces.isEmpty ? line.text : line.pieces.map(\.text).joined()
        let (utf16Offsets, scalarAtUTF16) = buildScalarUTF16Tables(for: fullText)
        return IndexedCTLine(ctLine: ctLine, utf16Offsets: utf16Offsets, scalarAtUTF16: scalarAtUTF16)
    }

    private static func buildScalarUTF16Tables(for text: String) -> (utf16Offsets: [Int], scalarAtUTF16: [Int]) {
        let scalars = Array(text.unicodeScalars)
        var utf16Offsets: [Int] = []
        utf16Offsets.reserveCapacity(scalars.count + 1)
        var scalarAtUTF16: [Int] = []
        scalarAtUTF16.reserveCapacity(text.utf16.count + 1)
        var u16 = 0
        for (idx, scalar) in scalars.enumerated() {
            utf16Offsets.append(u16)
            let w = scalar.utf16.count
            for _ in 0..<w {
                scalarAtUTF16.append(idx)
            }
            u16 += w
        }
        utf16Offsets.append(u16)
        scalarAtUTF16.append(scalars.count)
        return (utf16Offsets, scalarAtUTF16)
    }

    /// Soft pixel-width line wrapper using CoreText `CTTypesetterSuggestLineBreak` + `CTTypesetterSuggestClusterBreak` fallback for unbroken words.
    private static func wrapToWidth(
        cell: Cell,
        text: String,
        options: ViewOptions,
        fontSize: Double,
        width: Double
    ) -> [CoreTextLayoutCache.WrappedSpan] {
        let pieces = linePieces(cell: cell, text: text, start: 0, defaultColor: cell.color, linkColor: options.linkColor)
        let cacheKey = CoreTextLayoutCache.SoftWrapKey(
            width64: Int((max(1.0, width) * 64.0).rounded()),
            size64: Int((max(1.0, fontSize) * 64.0).rounded()),
            font: options.font,
            fixedFont: options.fixedFont,
            pieces: pieces.map { CoreTextLayoutCache.SoftWrapPieceKey(text: $0.text, styleMask: $0.style & 7) }
        )
        if let cached = cache.cachedSoftWrap(for: cacheKey) {
            return cached
        }

        let mutableAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        for piece in pieces where !piece.text.isEmpty {
            let font = ctFont(options: options, fontSize: fontSize, style: piece.style)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font]
            let part = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
            let len = CFAttributedStringGetLength(mutableAttr)
            CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: len, length: 0), part)
        }

        let totalUTF16 = CFAttributedStringGetLength(mutableAttr)
        if totalUTF16 == 0 {
            let empty = [CoreTextLayoutCache.WrappedSpan(text: "", start: 0)]
            cache.storeSoftWrap(empty, for: cacheKey)
            return empty
        }

        let scalars = Array(text.unicodeScalars)
        let (utf16Offsets, scalarAtUTF16) = buildScalarUTF16Tables(for: text)

        // Precompute grapheme cluster boundaries in UTF-16 so character fallback never splits ZWJ emoji sequences.
        var clusterUTF16Ends: [Int] = []
        var runningU16 = 0
        for ch in text {
            runningU16 += ch.utf16.count
            clusterUTF16Ends.append(runningU16)
        }

        let targetWidth = max(1.0, width)
        let typesetter = CTTypesetterCreateWithAttributedString(mutableAttr)
        var starts: [Int] = []
        var utf16Pos = 0

        while utf16Pos < totalUTF16 {
            let scalarStart = scalarAtUTF16[utf16Pos]
            starts.append(scalarStart)

            var breakLen = CTTypesetterSuggestLineBreak(typesetter, utf16Pos, targetWidth)
            if breakLen <= 0 {
                breakLen = 1
            }

            // CTTypesetterSuggestLineBreak refuses to break inside an unbroken word wider than targetWidth;
            // fall back to CTTypesetterSuggestClusterBreak when the visible width overflows targetWidth.
            let candidateLine = CTTypesetterCreateLine(typesetter, CFRange(location: utf16Pos, length: breakLen))
            let fullLineWidth = Double(CTLineGetTypographicBounds(candidateLine, nil, nil, nil))
            let trailingWS = Double(CTLineGetTrailingWhitespaceWidth(candidateLine))
            let visibleWidth = fullLineWidth - trailingWS
            if visibleWidth > targetWidth && breakLen > 1 {
                let clusterLen = CTTypesetterSuggestClusterBreak(typesetter, utf16Pos, targetWidth)
                if clusterLen > 0 && clusterLen < breakLen {
                    breakLen = clusterLen
                }
            }

            var nextUTF16 = min(totalUTF16, utf16Pos + breakLen)
            if nextUTF16 <= utf16Pos {
                nextUTF16 = clusterUTF16Ends.first(where: { $0 > utf16Pos }) ?? totalUTF16
            } else {
                // Snap to valid Unicode scalar / grapheme boundary if needed.
                let nextScalar = scalarAtUTF16[nextUTF16]
                if utf16Offsets[nextScalar] != nextUTF16 {
                    nextUTF16 = clusterUTF16Ends.first(where: { $0 > utf16Pos }) ?? totalUTF16
                }
            }
            utf16Pos = nextUTF16
        }

        var spans: [CoreTextLayoutCache.WrappedSpan] = []
        spans.reserveCapacity(starts.count)
        for idx in 0..<starts.count {
            let sStart = starts[idx]
            let isLast = (idx + 1 == starts.count)
            let sEnd = isLast ? scalars.count : starts[idx + 1]
            var trimEnd = sEnd
            if !isLast {
                while trimEnd > sStart && scalars[trimEnd - 1].properties.isWhitespace {
                    trimEnd -= 1
                }
            }
            let slice = String(String.UnicodeScalarView(scalars[sStart..<trimEnd]))
            spans.append(CoreTextLayoutCache.WrappedSpan(text: slice, start: sStart))
        }

        cache.storeSoftWrap(spans, for: cacheKey)
        return spans
    }

    /// Character-count column wrapper matching `wrapLines(text, limit)` in `text-navigation.ts`.
    private static func wrapLines(text: String, limit: Int) -> [CoreTextLayoutCache.WrappedSpan] {
        if text.isEmpty {
            return [CoreTextLayoutCache.WrappedSpan(text: "", start: 0)]
        }
        let effectiveLimit = max(1, limit)

        // Zero-allocation fast path 1: pure single-line printable ASCII within column limit.
        let utf8View = text.utf8
        let utf8Count = utf8View.count
        if utf8Count <= effectiveLimit {
            var pureSingleLineASCII = true
            for b in utf8View {
                if b < 0x20 || b >= 0x80 {
                    pureSingleLineASCII = false
                    break
                }
            }
            if pureSingleLineASCII {
                return [CoreTextLayoutCache.WrappedSpan(text: text, start: 0)]
            }
        }

        // Zero-allocation fast path 2: scan scalars once without heap-allocating `[Unicode.Scalar]`.
        var scalarCount = 0
        var hasExplicitNewline = false
        var allBelow1100 = true
        for s in text.unicodeScalars {
            scalarCount += 1
            let v = s.value
            if v == 0x0A || v == 0x0D {
                hasExplicitNewline = true
            } else if v > 0x10ff {
                allBelow1100 = false
            }
        }
        if scalarCount == 0 {
            return [CoreTextLayoutCache.WrappedSpan(text: "", start: 0)]
        }
        if !hasExplicitNewline {
            if scalarCount <= effectiveLimit / 2 || (scalarCount <= effectiveLimit && allBelow1100) {
                return [CoreTextLayoutCache.WrappedSpan(text: text, start: 0)]
            }
        }

        let scalars = Array(text.unicodeScalars)

        var isGraphemeBoundary = Array(repeating: false, count: scalars.count + 1)
        isGraphemeBoundary[0] = true
        var cursor = 0
        for ch in text {
            cursor += ch.unicodeScalars.count
            isGraphemeBoundary[cursor] = true
        }

        var result: [CoreTextLayoutCache.WrappedSpan] = []
        var i = 0
        while i < scalars.count {
            var end = i
            var count = 0
            var split = -1
            while end < scalars.count {
                if scalars[end].value == 0x0A {
                    split = end
                    break
                }
                let w = eastAsianCellWidth(scalars[end])
                if count + w > effectiveLimit {
                    break
                }
                count += w
                end += 1
                if canBreakBetween(scalars: scalars, at: end, graphemeBoundaries: isGraphemeBoundary)
                    || (end < scalars.count && scalars[end].properties.isWhitespace) {
                    split = end
                }
            }

            var stop: Int
            if end == scalars.count {
                stop = end
            } else if scalars[end].value == 0x0A {
                stop = end
            } else {
                stop = max(i + 1, split > i ? split : end)
            }

            if !isGraphemeBoundary[stop] {
                while stop > i && !isGraphemeBoundary[stop] {
                    stop -= 1
                }
                if stop == i {
                    repeat {
                        stop += 1
                    } while stop < scalars.count && !isGraphemeBoundary[stop]
                }
            }

            var next = stop
            if next < scalars.count && scalars[next].value == 0x0A {
                next += 1
            } else {
                while next < scalars.count && scalars[next].properties.isWhitespace {
                    next += 1
                }
            }

            let content: String
            if next < scalars.count {
                var trimStop = stop
                while trimStop > i && scalars[trimStop - 1].properties.isWhitespace {
                    trimStop -= 1
                }
                if trimStop > i {
                    content = String(String.UnicodeScalarView(scalars[i..<trimStop]))
                } else {
                    var clusterEnd = min(scalars.count, i + 1)
                    while clusterEnd < scalars.count && !isGraphemeBoundary[clusterEnd] {
                        clusterEnd += 1
                    }
                    content = String(String.UnicodeScalarView(scalars[i..<clusterEnd]))
                }
            } else {
                content = String(String.UnicodeScalarView(scalars[i..<scalars.count]))
            }

            result.append(CoreTextLayoutCache.WrappedSpan(text: content, start: i))
            i = next
        }
        return result
    }

    /// UAX #11 East Asian Width (`ambiguousAsWide = false`) matching `get-east-asian-width`.
    private static func eastAsianCellWidth(_ scalar: Unicode.Scalar) -> Int {
        let v = scalar.value
        if v < 0x1100 { return 1 }
        let isWide =
            (v >= 0x1100 && v <= 0x115F) ||
            v == 0x2329 || v == 0x232A ||
            (v >= 0x2E80 && v <= 0x303E) ||
            (v >= 0x3040 && v <= 0x3247) ||
            (v >= 0x3250 && v <= 0x4DBF) ||
            (v >= 0x4E00 && v <= 0xA4C6) ||
            (v >= 0xA960 && v <= 0xA97C) ||
            (v >= 0xAC00 && v <= 0xD7A3) ||
            (v >= 0xF900 && v <= 0xFAFF) ||
            (v >= 0xFE10 && v <= 0xFE19) ||
            (v >= 0xFE30 && v <= 0xFE6B) ||
            (v >= 0xFF01 && v <= 0xFF60) ||
            (v >= 0xFFE0 && v <= 0xFFE6) ||
            (v >= 0x1F300 && v <= 0x1F64F) ||
            (v >= 0x1F680 && v <= 0x1F6FF) ||
            (v >= 0x1F900 && v <= 0x1FAFF) ||
            (v >= 0x20000 && v <= 0x2FFFD) ||
            (v >= 0x30000 && v <= 0x3FFFD)
        return isWide ? 2 : 1
    }

    /// UAX #14 line-break opportunity predicate between `scalars[pos - 1]` and `scalars[pos]`.
    private static func canBreakBetween(
        scalars: [Unicode.Scalar],
        at pos: Int,
        graphemeBoundaries: [Bool]
    ) -> Bool {
        if pos >= scalars.count { return true }
        guard pos > 0, graphemeBoundaries[pos] else { return false }
        let prev = scalars[pos - 1]
        let curr = scalars[pos]

        // Non-breaking glue
        if prev.value == 0x00A0 || curr.value == 0x00A0 || prev.value == 0x2060 || curr.value == 0x2060 {
            return false
        }
        if prev.properties.isWhitespace {
            return true
        }

        // Prohibit break before closing / non-starter punctuation (UAX #14 CL, CP, EX, IS, NS)
        if isProhibitedLineStart(curr) {
            return false
        }
        // Prohibit break after opening punctuation (UAX #14 OP)
        if isProhibitedLineEnd(prev) {
            return false
        }

        // Hyphens, dashes, zero-width space, solidus
        switch prev.value {
        case 0x002D, 0x200B, 0x2010, 0x2012, 0x2013, 0x2014, 0x002F:
            return true
        default:
            break
        }

        // Ideographic / CJK / Kana / Hangul Syllables / Wide Emoji allow breaks on either side
        if isIdeographicBreakable(prev) || isIdeographicBreakable(curr) {
            return true
        }
        return false
    }

    private static func isIdeographicBreakable(_ s: Unicode.Scalar) -> Bool {
        if s.properties.isIdeographic { return true }
        let v = s.value
        return (v >= 0x2E80 && v <= 0x30FF) ||
            (v >= 0x31F0 && v <= 0x33FF) ||
            (v >= 0xAC00 && v <= 0xD7A3) ||
            (v >= 0xF900 && v <= 0xFAFF) ||
            (v >= 0xFE30 && v <= 0xFE4F) ||
            (v >= 0xFF01 && v <= 0xFF60) ||
            (v >= 0x1F300 && v <= 0x1FAFF)
    }

    private static func isProhibitedLineStart(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x0021, 0x0029, 0x002C, 0x002E, 0x003A, 0x003B, 0x003F, 0x005D, 0x007D,
             0x2019, 0x201D, 0x2026, 0x3001, 0x3002, 0x3005, 0x3009, 0x300B, 0x300D,
             0x300F, 0x3011, 0x3015, 0x3017, 0x3019, 0x301B, 0x309B, 0x309C, 0x30FB,
             0x30FC, 0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F, 0xFF3D,
             0xFF5D, 0xFF61, 0xFF63, 0xFF64:
            return true
        default:
            return false
        }
    }

    private static func isProhibitedLineEnd(_ s: Unicode.Scalar) -> Bool {
        switch s.value {
        case 0x0028, 0x005B, 0x007B, 0x2018, 0x201C,
             0x3008, 0x300A, 0x300C, 0x300E, 0x3010, 0x3014, 0x3016, 0x3018, 0x301A,
             0xFF08, 0xFF3B, 0xFF5B, 0xFF62:
            return true
        default:
            return false
        }
    }

    // MARK: - C++ Rendering Parity Helpers (`upstream/src/text.h:848-975, 1028-1040`)

    /// Resolves tiny micro-bar stroke color matching `upstream/src/text.h:942-952`:
    /// search match (`options.searchColor`, default `0x0000ff` bright red) > filtered (`0xc0c0c0`) > tag foreground > default gray (`0x808080`).
    public static func tinyLineColor(
        for box: LayoutBox,
        in sheet: Sheet,
        searchColor: UInt32 = TreeSheetsConstants.defaultSearchColor
    ) -> UInt32 {
        if box.found { return searchColor }
        if box.filtered { return 0xc0c0c0 }
        if let tag = sheet.tagColors(for: box.cell.text) { return tag.foreground }
        return 0x808080
    }

    /// Computes horizontal `[start, end)` micro-bar segments for a tiny text line (`upstream/src/text.h:953-974`).
    /// When `fast` is true, returns a single continuous bar; otherwise breaks at spaces/tabs into per-word bars.
    public static func tinyLineWordSpans(for line: LayoutLine, fast: Bool) -> [(start: Double, end: Double)] {
        guard line.width > 0 else { return [] }
        if fast {
            return [(0.0, line.width)]
        }
        var spans: [(Double, Double)] = []
        var segStart: Int? = nil
        var idx = 0
        for scalar in line.text.unicodeScalars {
            if scalar.value == 0x20 || scalar.value == 0x09 {
                if let s = segStart {
                    spans.append((Double(s), Double(idx)))
                    segStart = nil
                }
            } else if segStart == nil {
                segStart = idx
            }
            idx += 1
        }
        if let s = segStart {
            spans.append((Double(s), Double(idx)))
        }
        return spans
    }

    /// Resolves checkbox foreground color matching `upstream/src/text.h:1028-1040` (`setforeground` before checkbox draw):
    /// search match (`options.searchColor`, default `0x0000ff`) > filtered (`0xc0c0c0`) > first line piece color / cell color.
    public static func resolvedCheckboxColor(
        for box: LayoutBox,
        searchColor: UInt32 = TreeSheetsConstants.defaultSearchColor
    ) -> UInt32 {
        if box.found { return searchColor }
        if box.filtered { return 0xc0c0c0 }
        return box.lines.first?.pieces.first?.color ?? box.cell.color
    }
}
