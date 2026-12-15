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
    private static let maxTotalPagesBeforeReset: Int = 24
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

    private let device: MTLDevice
    private var monoPages: [ShelfPage] = []
    private var colorPages: [ShelfPage] = []
    private var entries: [GlyphKey: GlyphEntry] = [:]

    private let grayColorSpace = CGColorSpaceCreateDeviceGray()
    private let srgbColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    public init(device: MTLDevice) throws {
        self.device = device
        self.monoPages.append(try ShelfPage(device: device, pixelFormat: .r8Unorm, label: "TreeSheets.MonoGlyphAtlas.0"))
        self.colorPages.append(try ShelfPage(device: device, pixelFormat: .bgra8Unorm, label: "TreeSheets.ColorGlyphAtlas.0"))
    }

    /// Resets atlas pages cleanly between frames only if multi-zoom exploration allocated many pages.
    public func beginFrame() throws {
        if monoPages.count + colorPages.count > Self.maxTotalPagesBeforeReset {
            entries.removeAll(keepingCapacity: true)
            monoPages.removeAll()
            colorPages.removeAll()
            monoPages.append(try ShelfPage(device: device, pixelFormat: .r8Unorm, label: "TreeSheets.MonoGlyphAtlas.0"))
            colorPages.append(try ShelfPage(device: device, pixelFormat: .bgra8Unorm, label: "TreeSheets.ColorGlyphAtlas.0"))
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
        intoQuads quads: inout [PositionedGlyphQuad],
        intoDecorations decorations: inout [TextDecorationSegment]
    ) throws {
        guard !line.pieces.isEmpty, fontSize > 0 else { return }

        let mutableAttr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        for (pieceIdx, piece) in line.pieces.enumerated() where !piece.text.isEmpty {
            let font = TreeSheetsLayout.ctFont(options: options, fontSize: fontSize, style: piece.style)
            let num = pieceIdx as NSNumber
            let attrs: [CFString: Any] = [
                kCTFontAttributeName: font,
                Self.pieceIndexAttributeKey: num
            ]
            let seg = CFAttributedStringCreate(kCFAllocatorDefault, piece.text as CFString, attrs as CFDictionary)!
            let currentLen = CFAttributedStringGetLength(mutableAttr)
            CFAttributedStringReplaceAttributedString(mutableAttr, CFRange(location: currentLen, length: 0), seg)
        }

        let totalLen = CFAttributedStringGetLength(mutableAttr)
        guard totalLen > 0 else { return }

        let ctLine = CTLineCreateWithAttributedString(mutableAttr)
        let runs = CTLineGetGlyphRuns(ctLine) as? [CTRun] ?? []
        guard !runs.isEmpty else { return }

        let clampedScale = max(0.25, effectivePixelScale)
        let rawRasterFontSize = min(Self.maxRasterFontSize, max(4.0, fontSize * clampedScale))
        let quantizedQuarter = max(16, Int((rawRasterFontSize * 4.0).rounded()))
        let rasterFontSize = Double(quantizedQuarter) / 4.0
        let scaleRatio = rasterFontSize / fontSize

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

            let pieceIdx = (attrs[Self.pieceIndexAttributeKey as String] as? NSNumber)?.intValue ?? 0
            let piece = (pieceIdx >= 0 && pieceIdx < line.pieces.count) ? line.pieces[pieceIdx] : line.pieces[0]

            let resolvedColor: UInt32
            if found {
                resolvedColor = 0x0000ff // Bright red in TreeSheets RGB byte order
            } else if filtered {
                resolvedColor = 0xc0c0c0
            } else {
                resolvedColor = piece.color
            }

            let (cr, cg, cb) = TreeSheetsColor.normalizedComponents(resolvedColor)
            let opacity: Float = filtered ? 0.65 : 1.0
            let monoTint = SIMD4<Float>(cr, cg, cb, 1.0)
            let emojiTint = SIMD4<Float>(1.0, 1.0, 1.0, opacity)

            var glyphs = Array<CGGlyph>(repeating: 0, count: glyphCount)
            var positions = Array<CGPoint>(repeating: .zero, count: glyphCount)
            CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
            CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)

            let traits = CTFontGetSymbolicTraits(runFont)
            let isColorFont = traits.contains(.traitColorGlyphs)
            let psName = CTFontCopyPostScriptName(runFont) as String
            var matrix = CTFontGetMatrix(runFont)
            let slantMillirad = Int((Double(matrix.c) * 1000.0).rounded())

            var scaledFontCache: CTFont? = nil

            for i in 0..<glyphCount {
                let g = glyphs[i]
                let key = GlyphKey(
                    postScriptName: psName,
                    slantMillirad: slantMillirad,
                    glyph: g,
                    quantizedSizeQuarterPx: quantizedQuarter,
                    isColor: isColorFont
                )

                let entry: GlyphEntry
                if let cached = entries[key] {
                    entry = cached
                } else {
                    let rasterFont: CTFont
                    if let sf = scaledFontCache {
                        rasterFont = sf
                    } else {
                        let created = CTFontCreateCopyWithAttributes(runFont, CGFloat(rasterFontSize), &matrix, nil)
                        scaledFontCache = created
                        rasterFont = created
                    }
                    let rasterized = try rasterizeGlyph(glyph: g, font: rasterFont, isColor: isColorFont)
                    entries[key] = rasterized
                    entry = rasterized
                }

                if entry.isEmpty { continue }

                let glyphOriginDocX = originX + Double(positions[i].x)
                let glyphBaselineDocY = baselineY - Double(positions[i].y)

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
                let runWidth = Double(CTRunGetTypographicBounds(run, CFRange(location: 0, length: 0), nil, nil, nil))
                if runWidth > 0.25 {
                    let segX = originX + Double(positions[0].x)
                    let thickness = max(1.0, fontSize * 0.08)
                    if styleFlags.contains(.underline) {
                        decorations.append(
                            TextDecorationSegment(
                                rect: CGRect(x: segX, y: baselineY + max(1.0, fontSize * 0.11), width: runWidth, height: thickness),
                                color: resolvedColor
                            )
                        )
                    }
                    if styleFlags.contains(.strikethrough) {
                        decorations.append(
                            TextDecorationSegment(
                                rect: CGRect(x: segX, y: baselineY - ascent * 0.34, width: runWidth, height: thickness),
                                color: resolvedColor
                            )
                        )
                    }
                }
            }
        }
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
            guard rendered, pixels.contains(where: { $0 != 0 }) else {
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
            guard rendered, pixels.contains(where: { $0 != 0 }) else {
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

    private func allocateMonoSlot(width: Int, height: Int) throws -> (pageIndex: Int, slot: (x: Int, y: Int)) {
        if let lastIdx = monoPages.indices.last,
           let slot = monoPages[lastIdx].allocate(width: width, height: height) {
            return (lastIdx, slot)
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
        if let lastIdx = colorPages.indices.last,
           let slot = colorPages[lastIdx].allocate(width: width, height: height) {
            return (lastIdx, slot)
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
