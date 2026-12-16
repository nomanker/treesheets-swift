import Foundation
import CoreGraphics
import CoreText
import Metal
import simd
import TreeSheetsCore

public struct PositionedGlyphQuad: Sendable {
    public let isColor: Bool
    public let pageIndex: Int
    public let instance: GlyphInstance
}

public struct TextDecorationSegment: Sendable {
    public let rect: CGRect
    public let color: UInt32
}

/// CoreText -> Metal dynamic shelf-packed glyph texture atlas (`r8Unorm` monochrome + `bgra8Unorm` color emoji).
public final class TreeSheetsGlyphAtlas {
    public static let pageSize: Int = 2048
    private static let padding: Int = 2
    private static let maxRasterFontSize: Double = 256.0
    private static let maxTotalPagesBeforeReset: Int = 36
    private static let maxCachedShapedLines: Int = 16384
    private static let pieceIndexAttributeKey: CFString = "TreeSheetsPieceIndex" as CFString

    private final class ShelfPage {
        let texture: MTLTexture
        var cursorX: Int = 2
        var cursorY: Int = 2
        var shelfHeight: Int = 0

        init(device: MTLDevice, pixelFormat: MTLPixelFormat, label: String) throws {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: TreeSheetsGlyphAtlas.pageSize,
                height: TreeSheetsGlyphAtlas.pageSize,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            guard let tex = device.makeTexture(descriptor: desc) else {
                throw TreeSheetsMetalError.textureCreationFailed
            }
            tex.label = label
            self.texture = tex
        }

        func allocate(width: Int, height: Int) -> (x: Int, y: Int)? {
            let limit = TreeSheetsGlyphAtlas.pageSize - TreeSheetsGlyphAtlas.padding
            guard width > 0, height > 0, width + 2 <= limit, height + 2 <= limit else {
                return nil
            }
            if cursorX + width + TreeSheetsGlyphAtlas.padding > limit {
                cursorY += shelfHeight + TreeSheetsGlyphAtlas.padding
                cursorX = TreeSheetsGlyphAtlas.padding
                shelfHeight = 0
            }
            if cursorY + height + TreeSheetsGlyphAtlas.padding > limit {
                return nil
            }
            let pos = (x: cursorX, y: cursorY)
            cursorX += width + TreeSheetsGlyphAtlas.padding
            shelfHeight = max(shelfHeight, height)
            return pos
        }
    }

    private struct GlyphKey: Hashable {
        let postScriptName: String
        let slantMillirad: Int
        let glyph: CGGlyph
        let quantizedSizeQuarterPx: Int
        let isColor: Bool
    }

    private struct GlyphEntry {
        let isEmpty: Bool
        let isColor: Bool
        let pageIndex: Int
        let uvRect: SIMD4<Float>
        /// Offset in raster pixels from glyph origin to left edge of padded bitmap.
        let minX: Int
        /// Offset in raster pixels from baseline (+Y up) to top edge of padded bitmap.
        let maxY: Int
        let bitmapWidth: Int
        let bitmapHeight: Int
    }

    private struct ShapedPieceKey: Hashable {
        let text: String
        let styleMask: UInt32
    }

    private struct ShapedLineKey: Hashable {
        let font: String
        let fixedFont: String
        let size64: Int
        let pieces: [ShapedPieceKey]
    }

    private struct ShapedRun {
        let font: CTFont
        let postScriptName: String
        let matrix: CGAffineTransform
        let slantMillirad: Int
        let isColorFont: Bool
        let pieceIndex: Int
        let glyphs: [CGGlyph]
        let positions: [CGPoint]
        let typographicWidth: Double
    }

    public struct FontCacheConfiguration: Equatable, Sendable {
        public var fontFamily: String
        public var fixedFontFamily: String
        public var baseSize: Double
        public var backingScale: Double

        public init(
            fontFamily: String,
            fixedFontFamily: String,
            baseSize: Double,
            backingScale: Double
        ) {
            self.fontFamily = fontFamily
            self.fixedFontFamily = fixedFontFamily
            self.baseSize = baseSize
            self.backingScale = backingScale
        }
    }

    private let device: MTLDevice
    private var monoPages: [ShelfPage] = []
    private var colorPages: [ShelfPage] = []
    private var entries: [GlyphKey: GlyphEntry] = [:]
    private var shapedLines: [ShapedLineKey: [ShapedRun]] = [:]
    public private(set) var activeFontConfiguration: FontCacheConfiguration?
    public private(set) var fontConfigurationResetCount: Int = 0

    public var monoPageCount: Int { monoPages.count }
    public var colorPageCount: Int { colorPages.count }
    public var cachedGlyphCount: Int { entries.count }
    public var cachedShapedLineCount: Int { shapedLines.count }

    private let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init(device: MTLDevice) throws {
        self.device = device
        self.monoPages.append(try ShelfPage(device: device, pixelFormat: .r8Unorm, label: "TreeSheets.MonoGlyphAtlas.0"))
        self.colorPages.append(try ShelfPage(device: device, pixelFormat: .bgra8Unorm, label: "TreeSheets.ColorGlyphAtlas.0"))
    }

    /// Resets cached shaped runs, glyph lookup entries, and GPU atlas pages back to 1 mono + 1 color page.
    public func reset() throws {
        entries.removeAll(keepingCapacity: true)
        shapedLines.removeAll(keepingCapacity: true)
        monoPages.removeAll()
        colorPages.removeAll()
        monoPages.append(try ShelfPage(device: device, pixelFormat: .r8Unorm, label: "TreeSheets.MonoGlyphAtlas.0"))
        colorPages.append(try ShelfPage(device: device, pixelFormat: .bgra8Unorm, label: "TreeSheets.ColorGlyphAtlas.0"))
    }

    /// Synchronizes active font family, fixed font family, base text size, and display backing scale
    /// (`upstream/src/document.h:1850-1864`). When any of those parameters changes relative to the
    /// previous frame, clears the shaped-line cache and resets GPU atlas pages so font switches,
    /// base-size changes, or moving between 1× and 2× Retina displays never bloat atlas memory.
    @discardableResult
    public func syncFontConfiguration(
        font: String,
        fixedFont: String,
        baseSize: Double,
        backingScale: Double
    ) throws -> Bool {
        let sanitizedBaseSize = max(1.0, baseSize.isFinite ? baseSize : 12.0)
        let sanitizedScale = max(0.25, backingScale.isFinite ? backingScale : 1.0)
        let next = FontCacheConfiguration(
            fontFamily: font,
            fixedFontFamily: fixedFont,
            baseSize: sanitizedBaseSize,
            backingScale: sanitizedScale
        )
        if let current = activeFontConfiguration {
            let same = current.fontFamily == next.fontFamily
                && current.fixedFontFamily == next.fixedFontFamily
                && abs(current.baseSize - next.baseSize) < 1e-6
                && abs(current.backingScale - next.backingScale) < 1e-6
            if !same {
                try reset()
                activeFontConfiguration = next
                fontConfigurationResetCount += 1
                return true
            }
            return false
        }
        activeFontConfiguration = next
        return false
    }

    /// Resets atlas pages cleanly between frames only if multi-zoom exploration allocated many pages.
    public func beginFrame() throws {
        if monoPages.count + colorPages.count > Self.maxTotalPagesBeforeReset {
            try reset()
        }
    }

    public func monoTexture(at pageIndex: Int) -> MTLTexture? {
        guard pageIndex >= 0 && pageIndex < monoPages.count else { return nil }
        return monoPages[pageIndex].texture
    }

    public func colorTexture(at pageIndex: Int) -> MTLTexture? {
        guard pageIndex >= 0 && pageIndex < colorPages.count else { return nil }
        return colorPages[pageIndex].texture
    }

    /// Shapes a `LayoutLine` with CoreText (resolving CJK & Apple Color Emoji fallback `CTFont`s per `CTRun`)
    /// and emits positioned `GlyphInstance` quads plus underline/strikethrough segments in document space.
    public func layoutLineQuads(
        line: LayoutLine,
        originX: Double,
        baselineY: Double,
        fontSize: Double,
        ascent: Double,
        options: ViewOptions,
        found: Bool,
        filtered: Bool,
        effectivePixelScale: Double,
        snapBaselineToPixelGrid: Bool = false,
        intoQuads quads: inout [PositionedGlyphQuad],
        intoDecorations decorations: inout [TextDecorationSegment]
    ) throws {
        guard !line.pieces.isEmpty, fontSize > 0 else { return }

        let size64 = Int((max(1.0, fontSize) * 64.0).rounded())
        var shapedPieceKeys: [ShapedPieceKey] = []
        shapedPieceKeys.reserveCapacity(line.pieces.count)
        var hasNonEmptyPiece = false
        for piece in line.pieces {
            if !piece.text.isEmpty {
                hasNonEmptyPiece = true
            }
            // Keep key index-aligned with `line.pieces` so cached `ShapedRun.pieceIndex` never drifts across empty pieces.
            shapedPieceKeys.append(ShapedPieceKey(text: piece.text, styleMask: piece.style & 31))
        }
        guard hasNonEmptyPiece else { return }

        let lineKey = ShapedLineKey(
            font: options.font,
            fixedFont: options.fixedFont,
            size64: size64,
            pieces: shapedPieceKeys
        )

        let shapedRuns: [ShapedRun]
        if let cachedRuns = shapedLines[lineKey] {
            shapedRuns = cachedRuns
        } else {
            let computedRuns = shapeLineRuns(line: line, fontSize: fontSize, options: options)
            if shapedLines.count >= Self.maxCachedShapedLines {
                shapedLines.removeAll(keepingCapacity: true)
            }
            shapedLines[lineKey] = computedRuns
            shapedRuns = computedRuns
        }
        guard !shapedRuns.isEmpty else { return }

        let clampedScale = max(0.25, effectivePixelScale)
        let rawRasterFontSize = min(Self.maxRasterFontSize, max(4.0, fontSize * clampedScale))
        let quantizedQuarter = max(16, Int((rawRasterFontSize * 4.0).rounded()))
        let rasterFontSize = Double(quantizedQuarter) / 4.0
        let scaleRatio = rasterFontSize / fontSize

        let alignedBaselineY = snapBaselineToPixelGrid
            ? (baselineY * clampedScale).rounded() / clampedScale
            : baselineY

        for run in shapedRuns {
            let glyphCount = run.glyphs.count
            guard glyphCount > 0 else { continue }

            let piece = (run.pieceIndex >= 0 && run.pieceIndex < line.pieces.count)
                ? line.pieces[run.pieceIndex]
                : line.pieces[0]

            let resolvedColor: UInt32
            if found {
                resolvedColor = options.searchColor // `upstream/src/text.h:929` (default 0x0000ff bright red)
            } else if filtered {
                resolvedColor = 0xc0c0c0
            } else {
                resolvedColor = piece.color
            }

            let (cr, cg, cb) = TreeSheetsColor.normalizedComponents(resolvedColor)
            let opacity: Float = filtered ? 0.65 : 1.0
            let monoTint = SIMD4<Float>(cr, cg, cb, 1.0)
            let emojiTint = SIMD4<Float>(1.0, 1.0, 1.0, opacity)

            var matrix = run.matrix
            var scaledFontCache: CTFont? = nil

            for i in 0..<glyphCount {
                let g = run.glyphs[i]
                let key = GlyphKey(
                    postScriptName: run.postScriptName,
                    slantMillirad: run.slantMillirad,
                    glyph: g,
                    quantizedSizeQuarterPx: quantizedQuarter,
                    isColor: run.isColorFont
                )

                let entry: GlyphEntry
                if let cached = entries[key] {
                    entry = cached
                } else {
                    let rasterFont: CTFont
                    if let sf = scaledFontCache {
                        rasterFont = sf
                    } else {
                        let created = CTFontCreateCopyWithAttributes(run.font, CGFloat(rasterFontSize), &matrix, nil)
                        scaledFontCache = created
                        rasterFont = created
                    }
                    let rasterized = try rasterizeGlyph(glyph: g, font: rasterFont, isColor: run.isColorFont)
                    entries[key] = rasterized
                    entry = rasterized
                }

                if entry.isEmpty { continue }

                let pos = run.positions[i]
                let glyphOriginDocX = originX + Double(pos.x)
                let glyphBaselineDocY = alignedBaselineY - Double(pos.y)

                let quadX = glyphOriginDocX + Double(entry.minX) / scaleRatio
                let quadY = glyphBaselineDocY - Double(entry.maxY) / scaleRatio
                let quadW = Double(entry.bitmapWidth) / scaleRatio
                let quadH = Double(entry.bitmapHeight) / scaleRatio

                let instance = GlyphInstance(
                    rect: SIMD4<Float>(Float(quadX), Float(quadY), Float(quadW), Float(quadH)),
                    uvRect: entry.uvRect,
                    color: entry.isColor ? emojiTint : monoTint
                )
                quads.append(
                    PositionedGlyphQuad(
                        isColor: entry.isColor,
                        pageIndex: entry.pageIndex,
                        instance: instance
                    )
                )
            }

            let styleFlags = TextStyleFlags(rawValue: piece.style)
            if styleFlags.contains(.underline) || styleFlags.contains(.strikethrough) {
                let runWidth = run.typographicWidth
                if runWidth > 0.25 {
                    let segX = originX + Double(run.positions[0].x)
                    let thickness = max(1.0, fontSize * 0.08)
                    if styleFlags.contains(.underline) {
                        decorations.append(
                            TextDecorationSegment(
                                rect: CGRect(x: segX, y: alignedBaselineY + max(1.0, fontSize * 0.11), width: runWidth, height: thickness),
                                color: resolvedColor
                            )
                        )
                    }
                    if styleFlags.contains(.strikethrough) {
                        decorations.append(
                            TextDecorationSegment(
                                rect: CGRect(x: segX, y: alignedBaselineY - ascent * 0.34, width: runWidth, height: thickness),
                                color: resolvedColor
                            )
                        )
                    }
                }
            }
        }
    }

    private func shapeLineRuns(
        line: LayoutLine,
        fontSize: Double,
        options: ViewOptions
    ) -> [ShapedRun] {
        let ctLine: CTLine
        let singlePieceIndex: Int?

        if line.pieces.count == 1 {
            let piece = line.pieces[0]
            guard !piece.text.isEmpty else { return [] }
            let (_, fontAttrs) = TreeSheetsLayout.ctFontAndAttributes(
                options: options,
                fontSize: fontSize,
                style: piece.style
            )
            let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, fontAttrs)!
            ctLine = CTLineCreateWithAttributedString(attrStr)
            singlePieceIndex = 0
        } else {
            let mutableAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
            for (pieceIdx, piece) in line.pieces.enumerated() where !piece.text.isEmpty {
                let font = TreeSheetsLayout.ctFont(options: options, fontSize: fontSize, style: piece.style)
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    Self.pieceIndexAttributeKey: pieceIdx as NSNumber
                ]
                let seg = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
                let currentLen = CFAttributedStringGetLength(mutableAttr)
                CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: currentLen, length: 0), seg)
            }
            guard CFAttributedStringGetLength(mutableAttr) > 0 else { return [] }
            ctLine = CTLineCreateWithAttributedString(mutableAttr)
            singlePieceIndex = nil
        }

        let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        guard !runs.isEmpty else { return [] }

        var shaped: [ShapedRun] = []
        shaped.reserveCapacity(runs.count)
        for run in runs {
            let glyphCount = CTRunGetGlyphCount(run)
            guard glyphCount > 0 else { continue }

            let attrs = CTRunGetAttributes(run) as NSDictionary
            let runFont: CTFont
            if let f = attrs[kCTFontAttributeName as String] {
                runFont = f as! CTFont
            } else {
                runFont = TreeSheetsLayout.ctFont(options: options, fontSize: fontSize, style: 0)
            }

            let pieceIdx: Int
            if let fixedIdx = singlePieceIndex {
                pieceIdx = fixedIdx
            } else {
                pieceIdx = (attrs[Self.pieceIndexAttributeKey as String] as? NSNumber)?.intValue ?? 0
            }

            var glyphs = Array<CGGlyph>(repeating: 0, count: glyphCount)
            var positions = Array<CGPoint>(repeating: .zero, count: glyphCount)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)

            let traits = CTFontGetSymbolicTraits(runFont)
            let isColorFont = traits.contains(.traitColorGlyphs)
            let psName = CTFontCopyPostScriptName(runFont) as String
            let matrix = CTFontGetMatrix(runFont)
            let slantMillirad = Int((Double(matrix.c) * 1000.0).rounded())

            let piece = (pieceIdx >= 0 && pieceIdx < line.pieces.count) ? line.pieces[pieceIdx] : line.pieces[0]
            let styleFlags = TextStyleFlags(rawValue: piece.style)
            let typographicWidth: Double
            if styleFlags.contains(.underline) || styleFlags.contains(.strikethrough) {
                typographicWidth = Double(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
            } else {
                typographicWidth = 0.0
            }

            shaped.append(
                ShapedRun(
                    font: runFont,
                    postScriptName: psName,
                    matrix: matrix,
                    slantMillirad: slantMillirad,
                    isColorFont: isColorFont,
                    pieceIndex: pieceIdx,
                    glyphs: glyphs,
                    positions: positions,
                    typographicWidth: typographicWidth
                )
            )
        }
        return shaped
    }

    /// Shapes a simple standalone text label (such as zoomed-in breadcrumbs).
    public func layoutPlainTextQuads(
        text: String,
        originX: Double,
        baselineY: Double,
        fontSize: Double,
        color: UInt32,
        options: ViewOptions,
        effectivePixelScale: Double,
        snapBaselineToPixelGrid: Bool = false,
        intoQuads quads: inout [PositionedGlyphQuad]
    ) throws {
        guard !text.isEmpty else { return }
        let piece = LayoutPiece(text: text, style: 0, color: color)
        let line = LayoutLine(pieces: [piece], start: 0, text: text, width: 0)
        var unusedDecorations: [TextDecorationSegment] = []
        try layoutLineQuads(
            line: line,
            originX: originX,
            baselineY: baselineY,
            fontSize: fontSize,
            ascent: fontSize,
            options: options,
            found: false,
            filtered: false,
            effectivePixelScale: effectivePixelScale,
            snapBaselineToPixelGrid: snapBaselineToPixelGrid,
            intoQuads: &quads,
            intoDecorations: &unusedDecorations
        )
    }

    // MARK: - CoreText Glyph Rasterizer

    private func rasterizeGlyph(glyph: CGGlyph, font: CTFont, isColor: Bool) throws -> GlyphEntry {
        var g = glyph
        var bounds = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(font, .default, &g, &bounds, 1)

        // Color SBIX emoji bitmaps occasionally extend slightly outside typographic metrics.
        let extraPad = isColor ? 4 : Self.padding
        if bounds.isNull || bounds.isInfinite || (bounds.width <= 0.01 && bounds.height <= 0.01 && !isColor) {
            return GlyphEntry(
                isEmpty: true,
                isColor: isColor,
                pageIndex: 0,
                uvRect: .zero,
                minX: 0,
                maxY: 0,
                bitmapWidth: 0,
                bitmapHeight: 0
            )
        }

        if isColor && (bounds.width <= 0.5 || bounds.height <= 0.5) {
            let ascent = CTFontGetAscent(font)
            let descent = CTFontGetDescent(font)
            let advance = CTFontGetAdvancesForGlyphs(font, .default, &g, nil, 1)
            bounds = CGRect(x: 0, y: -descent, width: max(advance, ascent + descent), height: ascent + descent)
        }

        let minX = Int(floor(bounds.minX)) - extraPad
        let minY = Int(floor(bounds.minY)) - extraPad
        let maxX = Int(ceil(bounds.maxX)) + extraPad
        let maxY = Int(ceil(bounds.maxY)) + extraPad
        let width = maxX - minX
        let height = maxY - minY

        guard width > 0, height > 0, width <= Self.pageSize - 8, height <= Self.pageSize - 8 else {
            return GlyphEntry(
                isEmpty: true,
                isColor: isColor,
                pageIndex: 0,
                uvRect: .zero,
                minX: 0,
                maxY: 0,
                bitmapWidth: 0,
                bitmapHeight: 0
            )
        }

        var drawPoint = CGPoint(x: -CGFloat(minX), y: -CGFloat(minY))

        if isColor {
            let stride = width * 4
            var pixels = Array<UInt8>(repeating: 0, count: stride * height)
            let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: stride,
                          space: srgbColorSpace,
                          bitmapInfo: bitmapInfo
                      ) else {
                    return false
                }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.textMatrix = .identity
                CTFontDrawGlyphs(font, &g, &drawPoint, 1, ctx)
                return true
            }
            guard rendered, Self.hasAnyNonZeroByte(pixels) else {
                return GlyphEntry(
                    isEmpty: true,
                    isColor: true,
                    pageIndex: 0,
                    uvRect: .zero,
                    minX: 0,
                    maxY: 0,
                    bitmapWidth: 0,
                    bitmapHeight: 0
                )
            }

            let (pageIdx, slot) = try allocateColorSlot(width: width, height: height)
            colorPages[pageIdx].texture.replace(
                region: MTLRegionMake2D(slot.x, slot.y, width, height),
                mipmapLevel: 0,
                withBytes: pixels,
                bytesPerRow: stride
            )
            let inv = 1.0 / Float(Self.pageSize)
            let uv = SIMD4<Float>(
                Float(slot.x) * inv,
                Float(slot.y) * inv,
                Float(slot.x + width) * inv,
                Float(slot.y + height) * inv
            )
            return GlyphEntry(
                isEmpty: false,
                isColor: true,
                pageIndex: pageIdx,
                uvRect: uv,
                minX: minX,
                maxY: maxY,
                bitmapWidth: width,
                bitmapHeight: height
            )
        } else {
            let stride = (width + 15) & ~15
            var pixels = Array<UInt8>(repeating: 0, count: stride * height)
            let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: width,
                          height: height,
                          bitsPerComponent: 8,
                          bytesPerRow: stride,
                          space: grayColorSpace,
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else {
                    return false
                }
                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.setAllowsFontSmoothing(false)
                ctx.setShouldSmoothFonts(false)
                ctx.setAllowsFontSubpixelPositioning(true)
                ctx.setShouldSubpixelPositionFonts(true)
                ctx.setFillColor(gray: 1.0, alpha: 1.0)
                ctx.textMatrix = .identity
                CTFontDrawGlyphs(font, &g, &drawPoint, 1, ctx)
                return true
            }
            guard rendered, Self.hasAnyNonZeroByte(pixels) else {
                return GlyphEntry(
                    isEmpty: true,
                    isColor: false,
                    pageIndex: 0,
                    uvRect: .zero,
                    minX: 0,
                    maxY: 0,
                    bitmapWidth: 0,
                    bitmapHeight: 0
                )
            }

            let (pageIdx, slot) = try allocateMonoSlot(width: width, height: height)
            monoPages[pageIdx].texture.replace(
                region: MTLRegionMake2D(slot.x, slot.y, width, height),
                mipmapLevel: 0,
                withBytes: pixels,
                bytesPerRow: stride
            )
            let inv = 1.0 / Float(Self.pageSize)
            let uv = SIMD4<Float>(
                Float(slot.x) * inv,
                Float(slot.y) * inv,
                Float(slot.x + width) * inv,
                Float(slot.y + height) * inv
            )
            return GlyphEntry(
                isEmpty: false,
                isColor: false,
                pageIndex: pageIdx,
                uvRect: uv,
                minX: minX,
                maxY: maxY,
                bitmapWidth: width,
                bitmapHeight: height
            )
        }
    }

    private static func hasAnyNonZeroByte(_ bytes: [UInt8]) -> Bool {
        bytes.withUnsafeBytes { raw in
            let count = raw.count
            guard let base = raw.baseAddress else { return false }
            let wordCount = count / 8
            if wordCount > 0 {
                let words = base.assumingMemoryBound(to: UInt64.self)
                for i in 0..<wordCount where words[i] != 0 {
                    return true
                }
            }
            let tailStart = wordCount * 8
            for i in tailStart..<count where raw[i] != 0 {
                return true
            }
            return false
        }
    }

    private func allocateMonoSlot(width: Int, height: Int) throws -> (pageIndex: Int, slot: (x: Int, y: Int)) {
        for pageIdx in monoPages.indices.reversed() {
            if let slot = monoPages[pageIdx].allocate(width: width, height: height) {
                return (pageIdx, slot)
            }
        }
        let nextIdx = monoPages.count
        let newPage = try ShelfPage(
            device: device,
            pixelFormat: .r8Unorm,
            label: "TreeSheets.MonoGlyphAtlas.\(nextIdx)"
        )
        monoPages.append(newPage)
        guard let slot = newPage.allocate(width: width, height: height) else {
            throw TreeSheetsMetalError.textureCreationFailed
        }
        return (nextIdx, slot)
    }

    private func allocateColorSlot(width: Int, height: Int) throws -> (pageIndex: Int, slot: (x: Int, y: Int)) {
        for pageIdx in colorPages.indices.reversed() {
            if let slot = colorPages[pageIdx].allocate(width: width, height: height) {
                return (pageIdx, slot)
            }
        }
        let nextIdx = colorPages.count
        let newPage = try ShelfPage(
            device: device,
            pixelFormat: .bgra8Unorm,
            label: "TreeSheets.ColorGlyphAtlas.\(nextIdx)"
        )
        colorPages.append(newPage)
        guard let slot = newPage.allocate(width: width, height: height) else {
            throw TreeSheetsMetalError.textureCreationFailed
        }
        return (nextIdx, slot)
    }
}
