import XCTest
import CoreGraphics
import ImageIO
import Metal
@testable import TreeSheetsCore
@testable import TreeSheetsMetal

final class MetalRenderTests: XCTestCase {

    // MARK: - Synthetic Image & Pixel Inspection Helpers

    private struct RGBA8: Equatable {
        let r: UInt8
        let g: UInt8
        let b: UInt8
        let a: UInt8
    }

    private struct PixelBuffer {
        let width: Int
        let height: Int
        let bytes: [UInt8] // RGBA8 non-flipped top-down

        init(cgImage: CGImage) {
            let w = cgImage.width
            let h = cgImage.height
            let stride = w * 4
            var buf = Array<UInt8>(repeating: 0, count: stride * h)
            let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            buf.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress,
                   let ctx = CGContext(
                       data: base,
                       width: w,
                       height: h,
                       bitsPerComponent: 8,
                       bytesPerRow: stride,
                       space: cs,
                       bitmapInfo: info
                   ) {
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
            self.width = w
            self.height = h
            self.bytes = buf
        }

        func pixel(x: Int, y: Int) -> RGBA8 {
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, y))
            let idx = (cy * width + cx) * 4
            return RGBA8(r: bytes[idx], g: bytes[idx + 1], b: bytes[idx + 2], a: bytes[idx + 3])
        }

        func pixels(inDocRect docRect: CGRect, scale: Double) -> [RGBA8] {
            let minX = max(0, Int(floor(Double(docRect.minX) * scale)))
            let maxX = min(width - 1, Int(ceil(Double(docRect.maxX) * scale)) - 1)
            let minY = max(0, Int(floor(Double(docRect.minY) * scale)))
            let maxY = min(height - 1, Int(ceil(Double(docRect.maxY) * scale)) - 1)
            guard minX <= maxX, minY <= maxY else { return [] }
            var out: [RGBA8] = []
            out.reserveCapacity((maxX - minX + 1) * (maxY - minY + 1))
            for y in minY...maxY {
                for x in minX...maxX {
                    out.append(pixel(x: x, y: y))
                }
            }
            return out
        }
    }

    private func makeTestImageData(
        width: Int,
        height: Int,
        format: PictureFormat,
        exifOrientation: Int? = nil,
        draw: (CGContext, Int, Int) -> Void
    ) throws -> Data {
        let stride = width * 4
        var raw = Array<UInt8>(repeating: 0, count: stride * height)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let cgImage: CGImage = try raw.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: stride,
                      space: cs,
                      bitmapInfo: info
                  ) else {
                throw TreeSheetsMetalError.imageEncodingFailed
            }
            // Flip so draw closure uses top-left (0,0) coordinates
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            draw(ctx, width, height)
            guard let img = ctx.makeImage() else {
                throw TreeSheetsMetalError.imageEncodingFailed
            }
            return img
        }

        let mutable = CFDataCreateMutable(kCFAllocatorDefault, 0)!
        let uti: CFString = (format == .png) ? ("public.png" as CFString) : ("public.jpeg" as CFString)
        guard let dest = CGImageDestinationCreateWithData(mutable, uti, 1, nil) else {
            throw TreeSheetsMetalError.imageEncodingFailed
        }
        var props: [CFString: Any] = [:]
        if format == .jpeg {
            props[kCGImageDestinationLossyCompressionQuality] = 0.98
        }
        if let exifOrientation {
            props[kCGImagePropertyOrientation] = exifOrientation
        }
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return mutable as Data
    }

    // MARK: - 1. Layout Hierarchy, Photo-Widened Caption Reflow, Formulas (R078), Folded Zoom (R080) & RTL (R074)

    func testCoreTextLayoutPhotoCaptionReflowFormulaIsolationFoldZoomAndRTL() throws {
        let widePNG = try makeTestImageData(width: 220, height: 80, format: .png) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.7, blue: 0.3, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        let pic = Picture(format: .png, scale: 1.0, bytes: widePNG)

        // Build a 2x2 root grid with narrow 14-char column width; column 0 gets a 220px photo in row 0 and a long caption in row 1
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 14)
        let picIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: pic)

        let caption = "This multi word photo caption reflows across the wider photo column cleanly"
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = caption
        }

        // First measure WITHOUT photo in [0]: narrow 14-char column forces many wrapped lines
        let layoutWithoutPhoto = TreeSheetsLayout.layout(sheet: sheet)
        let narrowCaptionBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layoutWithoutPhoto))
        XCTAssertGreaterThanOrEqual(narrowCaptionBox.lines.count, 5)
        XCTAssertNil(narrowCaptionBox.textWidth)

        // Now attach the 220px photo to [0] in the same column: caption in [2] must reflow into the wider column!
        sheet.root.modifyCell(at: [0]) { cell in
            cell.image = picIdx
        }

        // Cell [1]: Formula cell with source runs/links on `=SUM(A1:A3)` -> R078 evaluated result must NOT inherit source runs/links
        sheet.root.modifyCell(at: [1]) { cell in
            cell.text = "=SUM(A1:A3)"
            cell.type = CellType.formula.rawValue
            cell.runs = [TextRun(start: 0, length: 4, style: TextStyleFlags.bold.rawValue, color: 0x0000ff)]
            cell.links = [TextLink(start: 1, length: 3, internalLink: false, target: "https://invalid.example")]
        }

        // Cell [3]: Arabic RTL text (R074) + Tag color pill + Folded nested sub-grid with its own photo (R080)
        var nestedGrid = try Grid(cols: 1, rows: 1, defaultWidth: 30)
        nestedGrid.folded = true
        nestedGrid[0, 0].text = "Nested Child Inside Folded Cell"
        sheet.setTag("مرحبا بالعالم", background: 0xffe8cc, foreground: 0x662200)
        sheet.root.modifyCell(at: [3]) { cell in
            cell.text = "مرحبا بالعالم"
            cell.image = picIdx
            cell.grid = nestedGrid
        }

        let options = ViewOptions()
        let layoutWithPhoto = TreeSheetsLayout.layout(
            sheet: sheet,
            options: options,
            formulaResults: [[1]: "Total: 42.5"]
        )

        let widenedCaptionBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layoutWithPhoto))
        XCTAssertNotNil(widenedCaptionBox.textWidth)
        XCTAssertLessThan(widenedCaptionBox.lines.count, narrowCaptionBox.lines.count)
        XCTAssertTrue(layoutWithPhoto.frame.contains(widenedCaptionBox.frame))

        // Verify R078 formula isolation
        let formulaBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layoutWithPhoto))
        XCTAssertEqual(formulaBox.lines.first?.text, "Total: 42.5")
        XCTAssertEqual(formulaBox.lines.first?.pieces.count, 1)
        XCTAssertNil(formulaBox.lines.first?.pieces.first?.link)
        XCTAssertEqual(formulaBox.lines.first?.pieces.first?.style, 0)

        // Verify R074 RTL alignment + Tag background + Folded badge when viewed from root
        let rtlFoldedBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: layoutWithPhoto))
        XCTAssertEqual(rtlFoldedBox.align, 3, "Arabic cell must auto-detect RTL right alignment (3)")
        XCTAssertEqual(rtlFoldedBox.bg, 0xffe8cc)
        XCTAssertEqual(rtlFoldedBox.lines.first?.pieces.first?.color, 0x662200)
        XCTAssertTrue(rtlFoldedBox.children.isEmpty, "Folded grid must hide children when not zoomed in")
        XCTAssertEqual(rtlFoldedBox.image?.imageIndex, TreeSheetsLayout.foldedGridImageIndex)

        // Verify R080: Zooming sheet.view into folded cell [3] unfolds its grid AND displays its actual photo!
        var zoomedSheet = sheet
        zoomedSheet.view = [3]
        let zoomedLayout = TreeSheetsLayout.layout(sheet: zoomedSheet, options: options)
        XCTAssertEqual(zoomedLayout.path, [3])
        XCTAssertEqual(zoomedLayout.children.count, 1, "Zoomed-in folded cell must display its child grid")
        XCTAssertEqual(zoomedLayout.image?.imageIndex, picIdx, "Zoomed-in folded cell must display its own photo")
    }

    // MARK: - 2. Hit-Testing, Column Divider, Picture Handles & Unicode Scalar Caret / Emoji Selection Queries

    func testHitTestingColumnDividersPictureHandlesAndUnicodeCaretGeometry() throws {
        let photoBytes = try makeTestImageData(width: 96, height: 64, format: .png) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.9, green: 0.2, blue: 0.1, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }
        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 42)
        let imgIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: photoBytes))

        // Cell [0]: English + Emoji + Chinese + Hyperlink
        let mixedText = "Hi 🚀📊 层级 OpenDocs"
        // Scalar offsets: "Hi " (3), "🚀📊" (2 -> 5), " " (1 -> 6), "层级" (2 -> 8), " " (1 -> 9), "OpenDocs" (8 -> 17)
        sheet.root.modifyCell(at: [0]) { cell in
            cell.text = mixedText
            cell.links = [TextLink(start: 9, length: 8, internalLink: false, target: "https://treesheets.example/docs")]
        }
        // Cell [1]: Photo cell
        sheet.root.modifyCell(at: [1]) { cell in
            cell.image = imgIdx
            cell.text = "Diagram"
        }
        // Cell [2]: Nested 2x1 sub-grid
        var subGrid = try Grid(cols: 2, rows: 1, defaultWidth: 24)
        subGrid[0, 0].text = "SubLeft"
        subGrid[1, 0].text = "SubRight"
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = "Parent"
            cell.grid = subGrid
        }

        let opts = ViewOptions()
        let root = TreeSheetsLayout.layout(sheet: sheet, options: opts)

        // 1. hitTestCell on top-level and nested sub-grid cells
        let subRightBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2, 1], in: root))
        let hitNested = TreeSheetsLayout.hitTestCell(
            in: root,
            at: CGPoint(x: subRightBox.frame.midX, y: subRightBox.frame.midY)
        )
        XCTAssertEqual(hitNested?.path, [2, 1])

        // 2. hitTestThinSelection on top edge and left edge of cell [0]
        let cell0Box = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: root))
        let thinTop = TreeSheetsLayout.hitTestThinSelection(
            in: root,
            sheet: sheet,
            at: CGPoint(x: cell0Box.frame.midX, y: cell0Box.frame.minY + 0.5),
            tolerance: 2.5
        )
        XCTAssertEqual(thinTop, GridSelection(grid: [], x: 0, y: 0, w: 1, h: 0))

        let thinLeft = TreeSheetsLayout.hitTestThinSelection(
            in: root,
            sheet: sheet,
            at: CGPoint(x: cell0Box.frame.minX + 0.5, y: cell0Box.frame.midY),
            tolerance: 2.5
        )
        XCTAssertEqual(thinLeft, GridSelection(grid: [], x: 0, y: 0, w: 0, h: 1))

        // 3. hitTestColumnDivider between col 0 and col 1 of root grid
        let cell1Box = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: root))
        let dividerX = (cell0Box.frame.maxX + cell1Box.frame.minX) * 0.5
        let hitDivider = try XCTUnwrap(
            TreeSheetsLayout.hitTestColumnDivider(
                in: root,
                sheet: sheet,
                at: CGPoint(x: dividerX, y: cell0Box.frame.midY),
                tolerance: 4.0
            )
        )
        XCTAssertEqual(hitDivider.gridPath, [])
        XCTAssertEqual(hitDivider.col, 0)
        XCTAssertEqual(hitDivider.currentWidth, 42)

        // 4. hitTestPictureHandle across all 8 handles on cell [1]
        let picRect = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: cell1Box))
        XCTAssertEqual(picRect.width, 96.0, accuracy: 0.01)
        XCTAssertEqual(picRect.height, 64.0, accuracy: 0.01)
        for handle in PictureResizeHandle.allCases {
            let pos = handle.position(in: picRect)
            let hitHandle = TreeSheetsLayout.hitTestPictureHandle(in: cell1Box, at: pos, handleRadius: 6.0)
            XCTAssertEqual(hitHandle, handle, "Expected handle \(handle) at \(pos)")
        }

        // 5. Caret round-trip & Emoji surrogate-pair safety + Link hit-testing
        let scalarCount = mixedText.unicodeScalars.count
        XCTAssertEqual(scalarCount, 17)
        var prevCaretX = -Double.infinity
        for idx in 0...scalarCount {
            let cRect = TreeSheetsLayout.caretRect(in: cell0Box, scalarIndex: idx, options: opts)
            XCTAssertGreaterThanOrEqual(Double(cRect.minX), prevCaretX - 0.01)
            prevCaretX = Double(cRect.minX)

            if idx < scalarCount {
                let nextRect = TreeSheetsLayout.caretRect(in: cell0Box, scalarIndex: idx + 1, options: opts)
                let midPoint = CGPoint(x: (cRect.minX + nextRect.minX) * 0.5, y: cRect.midY)
                // Clicking slightly left of character center maps to idx
                let leftSample = CGPoint(x: cRect.minX + (nextRect.minX - cRect.minX) * 0.2, y: cRect.midY)
                let resolvedIdx = TreeSheetsLayout.characterScalarIndex(in: cell0Box, at: leftSample, options: opts)
                XCTAssertEqual(resolvedIdx, idx)

                // Link span is scalar indices 9..<17 ("OpenDocs")
                if idx == 12 {
                    let linkHit = TreeSheetsLayout.hitTestLink(in: cell0Box, at: midPoint, options: opts)
                    XCTAssertEqual(linkHit?.target, "https://treesheets.example/docs")
                    XCTAssertEqual(linkHit?.internalLink, false)
                }
            }
        }

        let hiRects = TreeSheetsLayout.selectionHighlightRects(
            in: cell0Box,
            scalarStart: 3,
            scalarEnd: 8,
            options: opts
        )
        XCTAssertEqual(hiRects.count, 1)
        XCTAssertGreaterThan(hiRects[0].width, 20.0)
    }

    // MARK: - 3. Real Apple M5 Metal GPU Retina Pixel Verification & PNG Round-Trip

    func testMetalRendererRetinaOffscreenPixelsCJKColorEmojiImagesAndOverlays() throws {
        let renderer = try TreeSheetsMetalRenderer()
        XCTAssertFalse(renderer.device.name.isEmpty)

        // Generate an asymmetric 2-quadrant PNG (top half pure bright green, bottom half pure bright blue)
        // to verify BOTH color fidelity and upright Y-orientation in the Metal texture pipeline!
        let splitPNG = try makeTestImageData(width: 64, height: 64, format: .png) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.0, green: 0.85, blue: 0.15, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
            ctx.setFillColor(CGColor(srgbRed: 0.05, green: 0.20, blue: 0.92, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: h / 2, width: w, height: h / 2))
        }

        // Also generate an EXIF-rotated JPEG (orientation 6 = 90° CW: raw 40x80 with red on raw-left -> upright 80x40 with red on bottom or top)
        let exifJPEG = try makeTestImageData(width: 40, height: 80, format: .jpeg, exifOrientation: 6) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.45, blue: 0.05, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 3, defaultWidth: 36)
        sheet.root.background = TreeSheetsColor.make(r: 210, g: 225, b: 235)
        sheet.root.grid?.border = TreeSheetsColor.make(r: 50, g: 60, b: 80)
        sheet.root.grid?.spacing = 4 // 3pt rounded outer border

        let pngIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: splitPNG))
        let jpgIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .jpeg, scale: 1.0, bytes: exifJPEG))

        // [0] (col 0, row 0): Rich English + Bold/Italic/Code + Colored run + Link, yellow fill
        let yellowFill = TreeSheetsColor.make(r: 255, g: 244, b: 180)
        sheet.root.modifyCell(at: [0]) { cell in
            cell.background = yellowFill
            cell.text = "Swift Metal Engine"
            cell.color = TreeSheetsColor.make(r: 15, g: 20, b: 30)
            cell.runs = [
                TextRun(start: 0, length: 5, style: TextStyleFlags.bold.rawValue, color: TreeSheetsColor.make(r: 180, g: 20, b: 30)),
                TextRun(start: 6, length: 5, style: TextStyleFlags.italic.rawValue | TextStyleFlags.fixed.rawValue, color: TreeSheetsColor.make(r: 10, g: 80, b: 170))
            ]
            cell.links = [
                TextLink(start: 12, length: 6, internalLink: false, target: "https://apple.com/metal")
            ]
            cell.note = "GPU verified cell"
        }

        // [1] (col 1, row 0): Chinese CJK text ("层级表格与高清渲染") on white background
        sheet.root.modifyCell(at: [1]) { cell in
            cell.background = 0xffffff
            cell.color = 0x000000
            cell.text = "层级表格与高清渲染"
        }

        // [2] (col 0, row 1): Apple Color Emoji ("🚀📊") on white background
        sheet.root.modifyCell(at: [2]) { cell in
            cell.background = 0xffffff
            cell.text = "🚀📊"
        }

        // [3] (col 1, row 1): Embedded split PNG photo (selected so 8 resize handles render!)
        sheet.root.modifyCell(at: [3]) { cell in
            cell.background = 0xffffff
            cell.image = pngIdx
        }
        sheet.selection = GridSelection(grid: [], x: 1, y: 1, w: 1, h: 1)

        // [4] (col 0, row 2): Inline-edited cell with selection highlight, IME marked underline, and #00bc00 green caret
        sheet.root.modifyCell(at: [4]) { cell in
            cell.background = 0xffffff
            cell.text = "Inline Edit IME"
        }

        // [5] (col 1, row 2): EXIF-oriented JPEG + checked checkbox
        var subGrid = try Grid(cols: 1, rows: 2, defaultWidth: 24)
        subGrid[0, 0].text = "☑ Verified GPU"
        subGrid[0, 1].image = jpgIdx
        sheet.root.modifyCell(at: [5]) { cell in
            cell.grid = subGrid
        }

        let options = ViewOptions(roundness: 4.0, hoverShadow: true)
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: options)
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)
        let viewportSize = CGSize(width: ceil(docSize.width) + 40.0, height: ceil(docSize.height) + 40.0)

        let inlineEdit = InlineEditRenderState(
            cellPath: [4],
            scalarStart: 15,
            scalarEnd: 15,
            markedScalarRange: 7..<11,
            caretVisible: true
        )
        let thinExtra = GridSelection(grid: [], x: 0, y: 1, w: 1, h: 0)

        let scene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: options,
            viewportSize: viewportSize,
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.0),
            extraSelections: [thinExtra],
            hoveredPath: nil,
            inlineEdit: inlineEdit
        )

        let cgImage = try renderer.renderOffscreen(scene: scene)
        XCTAssertEqual(cgImage.width, Int(ceil(viewportSize.width * 2.0)))
        XCTAssertEqual(cgImage.height, Int(ceil(viewportSize.height * 2.0)))

        let buffer = PixelBuffer(cgImage: cgImage)

        // 1. Verify outer canvas background color (210, 225, 235)
        let bgSample = buffer.pixel(x: buffer.width - 8, y: buffer.height - 8)
        XCTAssertEqual(Int(bgSample.r), 210, accuracy: 4)
        XCTAssertEqual(Int(bgSample.g), 225, accuracy: 4)
        XCTAssertEqual(Int(bgSample.b), 235, accuracy: 4)

        // 2. Verify yellow cell fill in cell [0]'s bottom empty area & dark/colored glyph contrast inside text area
        let box0 = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: layoutRoot))
        let yellowCornerPx = buffer.pixel(
            x: Int((box0.x + 6.0) * 2.0),
            y: Int((box0.y + box0.h - 4.0) * 2.0)
        )
        XCTAssertGreaterThan(yellowCornerPx.r, 240)
        XCTAssertGreaterThan(yellowCornerPx.g, 230)
        XCTAssertLessThan(yellowCornerPx.b, 200)

        let text0Rect = CGRect(
            x: box0.x + 4.0,
            y: box0.y + box0.vshift + 2.0,
            width: box0.lines[0].width,
            height: box0.lineH
        )
        let text0Pixels = buffer.pixels(inDocRect: text0Rect, scale: 2.0)
        let nonBgGlyphPixels0 = text0Pixels.filter { px in
            abs(Int(px.r) - 255) > 35 || abs(Int(px.g) - 244) > 35 || abs(Int(px.b) - 180) > 35
        }
        XCTAssertGreaterThan(nonBgGlyphPixels0.count, 80, "Expected crisp rendered rich-text glyphs in cell [0]")

        // 3. Verify rounded outer grid border pixels (50, 60, 80) along top border of root grid
        let firstChild = layoutRoot.children[0]
        let borderProbeRect = CGRect(
            x: firstChild.x + 12.0,
            y: firstChild.y - layoutRoot.gridMargin - 4.0,
            width: 8.0,
            height: 4.0
        )
        let borderPixels = buffer.pixels(inDocRect: borderProbeRect, scale: 2.0)
        let matchedBorder = borderPixels.contains { px in
            abs(Int(px.r) - 50) <= 25 && abs(Int(px.g) - 60) <= 25 && abs(Int(px.b) - 80) <= 25
        }
        XCTAssertTrue(matchedBorder, "Expected outer rounded grid border stroke pixels")

        // 4. Verify Chinese CJK fallback glyphs ("层级表格与高清渲染") in cell [1]
        let box1 = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: layoutRoot))
        let cjkRect = CGRect(
            x: box1.x + 4.0,
            y: box1.y + box1.vshift + 2.0,
            width: box1.lines[0].width,
            height: box1.lineH
        )
        let cjkPixels = buffer.pixels(inDocRect: cjkRect, scale: 2.0)
        let darkCJKPixels = cjkPixels.filter { Int($0.r) < 150 && Int($0.g) < 150 && Int($0.b) < 150 }
        XCTAssertGreaterThan(darkCJKPixels.count, 120, "Expected PingFang SC Chinese glyphs rendered in cell [1]")

        // 5. Verify Apple Color Emoji ("🚀📊") renders colorful (non-grayscale!) pixels in cell [2]
        let box2 = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: layoutRoot))
        let emojiRect = CGRect(
            x: box2.x + 4.0,
            y: box2.y + box2.vshift + 2.0,
            width: max(24.0, box2.lines[0].width),
            height: box2.lineH
        )
        let emojiPixels = buffer.pixels(inDocRect: emojiRect, scale: 2.0)
        let colorfulEmojiPixels = emojiPixels.filter { px in
            let maxC = max(Int(px.r), max(Int(px.g), Int(px.b)))
            let minC = min(Int(px.r), min(Int(px.g), Int(px.b)))
            return (maxC - minC) > 40
        }
        XCTAssertGreaterThan(colorfulEmojiPixels.count, 30, "Expected saturated color pixels from Apple Color Emoji")

        // 6. Verify embedded PNG top-half green & bottom-half blue upright pixels + picture resize handle pixels in cell [3]
        let box3 = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: layoutRoot))
        let picFrame = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: box3))
        let topPhotoPx = buffer.pixel(
            x: Int(picFrame.midX * 2.0),
            y: Int((picFrame.minY + picFrame.height * 0.25) * 2.0)
        )
        let bottomPhotoPx = buffer.pixel(
            x: Int(picFrame.midX * 2.0),
            y: Int((picFrame.minY + picFrame.height * 0.75) * 2.0)
        )
        XCTAssertGreaterThan(topPhotoPx.g, 180, "Top half of PNG must be green (upright)")
        XCTAssertLessThan(topPhotoPx.b, 90)
        XCTAssertGreaterThan(bottomPhotoPx.b, 180, "Bottom half of PNG must be blue (upright)")
        XCTAssertLessThan(bottomPhotoPx.g, 100)

        // Verify EXIF-oriented JPEG (orientation 6 -> 80x40 wide!) dimensions & warm orange pixels
        let exifBox = try XCTUnwrap(TreeSheetsLayout.box(for: [5, 1], in: layoutRoot))
        let exifFrame = try XCTUnwrap(TreeSheetsLayout.pictureFrame(in: exifBox))
        XCTAssertGreaterThan(exifFrame.width, exifFrame.height, "EXIF orientation 6 must swap 40x80 into 80x40 landscape")
        let exifPx = buffer.pixel(x: Int(exifFrame.midX * 2.0), y: Int(exifFrame.midY * 2.0))
        XCTAssertGreaterThan(exifPx.r, 180)
        XCTAssertLessThan(exifPx.b, 80)

        // 7. Verify inline caret (#00bc00 green) & IME marked-text orange underline in cell [4]
        let box4 = try XCTUnwrap(TreeSheetsLayout.box(for: [4], in: layoutRoot))
        let caretRect = TreeSheetsLayout.caretRect(in: box4, scalarIndex: 15, options: options)
        let caretPixels = buffer.pixels(inDocRect: caretRect.insetBy(dx: -1.0, dy: 0.0), scale: 2.0)
        let hasGreenCaret = caretPixels.contains { px in
            Int(px.g) > 140 && Int(px.r) < 80 && Int(px.b) < 80
        }
        XCTAssertTrue(hasGreenCaret, "Expected crisp #00bc00 green caret beam in inline-edited cell")

        let imeRects = TreeSheetsLayout.selectionHighlightRects(in: box4, scalarStart: 7, scalarEnd: 11, options: options)
        let imeProbe = CGRect(x: imeRects[0].minX, y: imeRects[0].maxY - 3.0, width: imeRects[0].width, height: 4.0)
        let imePixels = buffer.pixels(inDocRect: imeProbe, scale: 2.0)
        let hasOrangeIMEUnderline = imePixels.contains { px in
            Int(px.r) > 180 && Int(px.g) > 90 && Int(px.b) < 80
        }
        XCTAssertTrue(hasOrangeIMEUnderline, "Expected IME marked-text underline pixels")

        // 8. Verify Selection highlight black frame pixels & 8 picture resize handles around selected cell [3]
        var nonEditScene = scene
        nonEditScene.inlineEdit = nil
        nonEditScene.extraSelections = []
        let nonEditImage = try renderer.renderOffscreen(scene: nonEditScene)
        let nonEditBuf = PixelBuffer(cgImage: nonEditImage)
        let selRect = try XCTUnwrap(TreeSheetsLayout.selectionRect(for: sheet.selection!, in: layoutRoot, sheet: sheet))
        let topSelBarPixels = nonEditBuf.pixels(
            inDocRect: CGRect(x: selRect.midX - 4.0, y: selRect.minY - 2.0, width: 8.0, height: 3.0),
            scale: 2.0
        )
        let hasBlackSelectionFrame = topSelBarPixels.contains { px in
            Int(px.r) < 30 && Int(px.g) < 30 && Int(px.b) < 30
        }
        XCTAssertTrue(hasBlackSelectionFrame, "Expected crisp black selection border around selected cell")

        // Verify white-filled dark-stroked resize handles on all 8 positions of pictureFrame when selected
        for handle in PictureResizeHandle.allCases {
            let center = handle.position(in: picFrame)
            let handleCenterPx = nonEditBuf.pixel(
                x: Int(center.x * 2.0),
                y: Int(center.y * 2.0)
            )
            XCTAssertGreaterThan(handleCenterPx.r, 235, "Expected white fill at center of \(handle) handle")
            XCTAssertGreaterThan(handleCenterPx.g, 235)
            XCTAssertGreaterThan(handleCenterPx.b, 235)
        }

        // 9. Verify renderPNGData round-trip decoding & exact 2x Retina pixel dimensions
        let pngData = try renderer.renderPNGData(scene: scene)
        XCTAssertGreaterThan(pngData.count, 2048)
        let pngSource = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let decodedPNG = try XCTUnwrap(CGImageSourceCreateImageAtIndex(pngSource, 0, nil))
        XCTAssertEqual(decodedPNG.width, cgImage.width)
        XCTAssertEqual(decodedPNG.height, cgImage.height)
    }

    // MARK: - 4. VectorPDFRenderer MediaBox, PrintSettings, Embedded Photos & Links Verification

    func testVectorPDFRendererProducesValidVectorPDFWithExactMediaBoxAndPrintSettings() throws {
        let photo = try makeTestImageData(width: 48, height: 36, format: .png) { ctx, w, h in
            ctx.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }

        var sheet = Sheet.makeEmpty(cols: 2, rows: 2, defaultWidth: 32)
        let pIdx = TreeSheetsPictures.pictureIndex(in: &sheet, picture: Picture(format: .png, scale: 1.0, bytes: photo))

        sheet.root.modifyCell(at: [0]) { cell in
            cell.nodeId = "11111111-2222-3333-4444-555555555555"
            cell.text = "Vector PDF Title 层级 🚀"
            cell.draw = 1
            cell.background = 0xfff0d0
        }
        sheet.root.modifyCell(at: [1]) { cell in
            cell.text = "Visit Website"
            cell.links = [TextLink(start: 0, length: 13, internalLink: false, target: "https://example.com")]
        }
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = "Jump to Title"
            cell.links = [TextLink(start: 0, length: 13, internalLink: true, target: "#11111111-2222-3333-4444-555555555555")]
        }
        sheet.root.modifyCell(at: [3]) { cell in
            cell.image = pIdx
            cell.note = "Vector note corner"
        }

        // 1. Natural document-sized PDF (settings == nil)
        var pdfOpts = ViewOptions()
        pdfOpts.pdf = true
        let layoutRoot = TreeSheetsLayout.layout(sheet: sheet, options: pdfOpts)
        let expectedDocSize = TreeSheetsLayout.documentSize(for: layoutRoot)

        let naturalPDF = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: sheet,
            layoutRoot: layoutRoot,
            options: pdfOpts,
            settings: nil
        )
        XCTAssertGreaterThan(naturalPDF.count, 1500)
        let headerPrefix = String(decoding: naturalPDF.prefix(5), as: UTF8.self)
        XCTAssertEqual(headerPrefix, "%PDF-")

        let naturalProvider = try XCTUnwrap(CGDataProvider(data: naturalPDF as CFData))
        let naturalDoc = try XCTUnwrap(CGPDFDocument(naturalProvider))
        XCTAssertEqual(naturalDoc.numberOfPages, 1)
        let naturalPage = try XCTUnwrap(naturalDoc.page(at: 1))
        let naturalMediaBox = naturalPage.getBoxRect(.mediaBox)
        XCTAssertEqual(naturalMediaBox.width, expectedDocSize.width, accuracy: 0.05)
        XCTAssertEqual(naturalMediaBox.height, expectedDocSize.height, accuracy: 0.05)

        // 2. PrintSettings A4 Landscape with 10mm margin
        let a4Landscape = PrintSettings(paper: .a4, landscape: true, marginMM: 10.0, scaleWidthPixels: 0.0)
        let a4PDF = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: sheet,
            options: ViewOptions(),
            settings: a4Landscape
        )
        XCTAssertGreaterThan(a4PDF.count, 1500)
        let a4Provider = try XCTUnwrap(CGDataProvider(data: a4PDF as CFData))
        let a4Doc = try XCTUnwrap(CGPDFDocument(a4Provider))
        XCTAssertEqual(a4Doc.numberOfPages, 1)
        let a4Page = try XCTUnwrap(a4Doc.page(at: 1))
        let a4Box = a4Page.getBoxRect(.mediaBox)
        XCTAssertEqual(Double(a4Box.width), 841.89, accuracy: 0.05)
        XCTAssertEqual(Double(a4Box.height), 595.28, accuracy: 0.05)

        // Verify excessive margin throws clean invalidDimensions error matching printing.ts
        let invalidMarginSettings = PrintSettings(paper: .a5, landscape: false, marginMM: 200.0, scaleWidthPixels: 0.0)
        XCTAssertThrowsError(
            try TreeSheetsVectorPDFRenderer.renderPDF(sheet: sheet, settings: invalidMarginSettings)
        )
    }

    // MARK: - 5. Camera Zoom, Search Darken, Tiny Micro-Bars, Fold Badge, Drag Indicator & Frustum Culling

    func testCameraZoomSearchDarkenTinyMicroBarsFoldBadgeAndFrustumCulling() throws {
        let renderer = try TreeSheetsMetalRenderer()

        // Verify CanvasCamera bidirectional transforms
        let cam = CanvasCamera(panX: 35.0, panY: -20.0, zoom: 2.5)
        let docPt = CGPoint(x: 44.0, y: 88.0)
        let screenPt = cam.documentToScreen(docPt)
        let roundTripPt = cam.screenToDocument(screenPt)
        XCTAssertEqual(roundTripPt.x, docPt.x, accuracy: 1e-6)
        XCTAssertEqual(roundTripPt.y, docPt.y, accuracy: 1e-6)

        // Build a large 40x50 (2,000-cell) grid to exercise frustum culling + folded badge + tiny micro-cell + search darken
        var sheet = Sheet.makeEmpty(cols: 40, rows: 50, defaultWidth: 24)
        sheet.root.modifyCell(at: [0]) { cell in
            cell.text = "NeedleTarget"
            cell.background = 0xffffff
        }
        sheet.root.modifyCell(at: [1]) { cell in
            cell.text = "UnmatchedCell"
            cell.background = 0xffffff
        }
        sheet.root.modifyCell(at: [2]) { cell in
            cell.text = "TinyMicroBarText"
            cell.size = 8 // pt = baseSize(12) - shrink(1) - size(8) -> clamps to baseSize - 8 => tiny = true!
        }
        var foldedChildGrid = try Grid(cols: 2, rows: 2, defaultWidth: 16)
        foldedChildGrid.folded = true
        foldedChildGrid[0, 0].text = "Hidden"
        sheet.root.modifyCell(at: [3]) { cell in
            cell.text = "FoldedSection"
            cell.grid = foldedChildGrid
        }

        let opts = ViewOptions(
            shrink: true,
            fast: false,
            darken: true,
            caseSensitive: false,
            search: "needle",
            hoverShadow: true
        )
        let root = TreeSheetsLayout.layout(sheet: sheet, options: opts)

        let matchedBox = try XCTUnwrap(TreeSheetsLayout.box(for: [0], in: root))
        let unmatchedBox = try XCTUnwrap(TreeSheetsLayout.box(for: [1], in: root))
        let tinyBox = try XCTUnwrap(TreeSheetsLayout.box(for: [2], in: root))
        let foldedBox = try XCTUnwrap(TreeSheetsLayout.box(for: [3], in: root))

        XCTAssertTrue(matchedBox.found)
        XCTAssertEqual(matchedBox.bg, 0xffffff, "Matched cell should not be darkened")
        XCTAssertFalse(unmatchedBox.found)
        XCTAssertEqual(unmatchedBox.bg, TreeSheetsColor.dimmed(0xffffff, factor: 0.8), "Unmatched cell must be dimmed 0.8x when darken is enabled")
        XCTAssertTrue(tinyBox.tiny, "Cell reaching baseSize - 8 must enter tiny micro-bar mode")
        XCTAssertEqual(foldedBox.image?.imageIndex, TreeSheetsLayout.foldedGridImageIndex)

        // Render zoomed-in top-left viewport (frustum-culling the remaining ~1,980 off-screen cells)
        let zoomedScene = CanvasRenderScene(
            sheet: sheet,
            layoutRoot: root,
            options: opts,
            viewportSize: CGSize(width: 420.0, height: 220.0),
            contentsScale: 2.0,
            camera: CanvasCamera(panX: 0.0, panY: 0.0, zoom: 1.5),
            hoveredPath: [1],
            dragIndicator: DragDropIndicator(rect: foldedBox.frame, isCopy: true)
        )
        let img = try renderer.renderOffscreen(scene: zoomedScene)
        let buf = PixelBuffer(cgImage: img)

        // Matched search cell [0] renders bright red (#ff0000 -> native 0x0000ff) glyphs
        let matchTextRect = CGRect(
            x: matchedBox.x + 4.0,
            y: matchedBox.y + matchedBox.vshift + 2.0,
            width: matchedBox.lines[0].width,
            height: matchedBox.lineH
        )
        let matchScreenRect = zoomedScene.camera.documentToScreen(matchTextRect)
        let matchPixels = buf.pixels(inDocRect: matchScreenRect, scale: 2.0)
        let hasRedSearchGlyphs = matchPixels.contains { px in
            Int(px.r) > 200 && Int(px.g) < 60 && Int(px.b) < 60
        }
        XCTAssertTrue(hasRedSearchGlyphs, "Search match text must render in bright red")
    }

    func testWave16MultiPageVectorPDFTilingAndPerSideMargins() throws {
        // Build a tall 2x40 sheet so `scaleWidthPixels` overflows vertically across multiple pages (`upstream/src/document.h:1768-1786`)
        var tallSheet = Sheet.makeEmpty(cols: 2, rows: 40, defaultWidth: 28)
        for r in 0..<40 {
            tallSheet.root.grid![0, r].text = "Row \(r + 1) Primary Column"
            tallSheet.root.grid![1, r].text = "Row \(r + 1) Details"
        }
        tallSheet.root.grid![0, 0].links = [TextLink(start: 0, length: 5, internalLink: false, target: "https://example.org/top")]
        tallSheet.root.grid![0, 39].links = [TextLink(start: 0, length: 6, internalLink: false, target: "https://example.org/bottom")]

        var pdfOpts = ViewOptions()
        pdfOpts.pdf = true
        let layoutRoot = TreeSheetsLayout.layout(sheet: tallSheet, options: pdfOpts)
        let docSize = TreeSheetsLayout.documentSize(for: layoutRoot)

        // 1. Per-side margins validation & printable rect computation
        let perSide = PrintSettings(
            paper: .a4,
            landscape: false,
            marginMM: 5.0,
            marginTopMM: 20.0,
            marginBottomMM: 10.0,
            marginLeftMM: 15.0,
            marginRightMM: 25.0,
            scaleWidthPixels: 0.0
        )
        let perSidePlan = try TreeSheetsVectorPDFRenderer.computeTilingPlan(documentSize: docSize, settings: perSide)
        XCTAssertEqual(perSidePlan.totalPages, 1)
        XCTAssertEqual(Double(perSidePlan.printableRect.minX), 15.0 * 72.0 / 25.4, accuracy: 0.05)
        XCTAssertEqual(Double(perSidePlan.printableRect.minY), 20.0 * 72.0 / 25.4, accuracy: 0.05)
        XCTAssertEqual(Double(perSidePlan.printableRect.width), 595.28 - (15.0 + 25.0) * 72.0 / 25.4, accuracy: 0.05)
        XCTAssertEqual(Double(perSidePlan.printableRect.height), 841.89 - (20.0 + 10.0) * 72.0 / 25.4, accuracy: 0.05)

        // Invalid asymmetric margins exceeding page width throw cleanly
        let badPerSide = PrintSettings(paper: .a5, landscape: false, marginLeftMM: 100.0, marginRightMM: 100.0)
        XCTAssertThrowsError(try TreeSheetsVectorPDFRenderer.computeTilingPlan(documentSize: docSize, settings: badPerSide))

        // 2. `scaleWidthPixels` automatic multi-page tiling emits multiple vector PDF pages
        let tiledScaleSettings = PrintSettings(
            paper: .a4,
            landscape: false,
            marginMM: 10.0,
            scaleWidthPixels: max(120.0, Double(docSize.width) * 0.9)
        )
        let scalePlan = try TreeSheetsVectorPDFRenderer.computeTilingPlan(documentSize: docSize, settings: tiledScaleSettings)
        XCTAssertGreaterThan(scalePlan.verticalPages, 1, "Tall document with fixed scaleWidthPixels must tile across multiple vertical pages")
        let scaledPDF = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: tallSheet,
            layoutRoot: layoutRoot,
            options: pdfOpts,
            settings: tiledScaleSettings
        )
        let scaledProvider = try XCTUnwrap(CGDataProvider(data: scaledPDF as CFData))
        let scaledDoc = try XCTUnwrap(CGPDFDocument(scaledProvider))
        XCTAssertEqual(scaledDoc.numberOfPages, scalePlan.totalPages)
        for p in 1...scaledDoc.numberOfPages {
            let page = try XCTUnwrap(scaledDoc.page(at: p))
            let box = page.getBoxRect(.mediaBox)
            XCTAssertEqual(Double(box.width), 595.28, accuracy: 0.05)
            XCTAssertEqual(Double(box.height), 841.89, accuracy: 0.05)
        }

        // 3. Explicit 2×2 poster tiling (`printHorizontalPages: 2, printVerticalPages: 2`) emits 4 pages
        let posterSettings = PrintSettings(
            paper: .letter,
            landscape: true,
            marginMM: 8.0,
            scaleWidthPixels: 0.0,
            printHorizontalPages: 2,
            printVerticalPages: 2
        )
        let posterPlan = try TreeSheetsVectorPDFRenderer.computeTilingPlan(documentSize: docSize, settings: posterSettings)
        XCTAssertEqual(posterPlan.horizontalPages, 2)
        XCTAssertEqual(posterPlan.verticalPages, 2)
        XCTAssertEqual(posterPlan.totalPages, 4)
        let posterPDF = try TreeSheetsVectorPDFRenderer.renderPDF(
            sheet: tallSheet,
            layoutRoot: layoutRoot,
            options: pdfOpts,
            settings: posterSettings
        )
        let posterProvider = try XCTUnwrap(CGDataProvider(data: posterPDF as CFData))
        let posterDoc = try XCTUnwrap(CGPDFDocument(posterProvider))
        XCTAssertEqual(posterDoc.numberOfPages, 4)

        // 4. Legacy PrintSettings JSON decodes cleanly with defaults (`printHorizontalPages = 1`, `printVerticalPages = 1`, per-side margins nil)
        let legacyJSON = Data("{\"paper\":\"A4\",\"landscape\":true,\"marginMM\":12,\"scaleWidthPixels\":500}".utf8)
        let decodedLegacy = try JSONDecoder().decode(PrintSettings.self, from: legacyJSON)
        XCTAssertEqual(decodedLegacy.paper, .a4)
        XCTAssertEqual(decodedLegacy.landscape, true)
        XCTAssertEqual(decodedLegacy.marginMM, 12.0)
        XCTAssertEqual(decodedLegacy.effectiveMarginTopMM, 12.0)
        XCTAssertEqual(decodedLegacy.effectiveHorizontalPages, 1)
        XCTAssertEqual(decodedLegacy.effectiveVerticalPages, 1)
    }
}
